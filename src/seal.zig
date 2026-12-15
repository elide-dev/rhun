// The stage hash covers both APE architectures, including each patched key
// slot. The descriptor and its signature are ordinary stored ZIP entries.
const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");
const c = @import("libc.zig");
const options = @import("options");
const Bytes = []const u8;
const prefix = "# rhun-v1 stage-sha256=";
const header_len = prefix.len + 64 + 1;
// Reserve the personalized stage header and the parser's terminating NUL.
pub const max_descriptor = a.SLOT - header_len - 1;
pub const descriptor_limit = std.fmt.comptimePrint("release descriptor exceeds {d} bytes before the stage header", .{max_descriptor});

extern fn mbedtls_sha256([*]const u8, usize, [*]u8, c_int) c_int;

fn check(ok: bool) void {
    if (!ok) a.die("installer integrity check failed");
}

fn stageBytes(stage: [*c]const u8, cfg: *const a.Config) Bytes {
    check(stage != null and cfg.length >= 22 and cfg.length < a.MAX_IMAGE);
    return stage[0..cfg.length];
}

fn header(stage: Bytes) [header_len]u8 {
    var hash: [32]u8 = undefined;
    check(mbedtls_sha256(stage.ptr, stage.len, &hash, 0) == 0);
    return prefix.* ++ std.fmt.bytesToHex(hash, .lower) ++ "\n".*;
}

export fn prepare(stage: [*c]const u8, cfg: [*c]const a.Config, envelope: [*c]a.Envelope, raw: [*c]const u8, n: usize) void {
    const e: *a.Envelope = envelope;
    if (n > max_descriptor) a.die(descriptor_limit);
    check(raw != null and n != 0);
    e.run[0..header_len].* = header(stageBytes(stage, cfg));
    @memcpy(e.run[header_len..][0..n], raw[0..n]);
    e.n = header_len + n;
}

export fn parse_checked(text: [*c]u8, release: [*c]a.Release) void {
    const r: *a.Release = release;
    @import("release.zig").parseChecked(text, r);
    if (r.release_bundle != null) {
        @import("immutable.zig").embedded(r) catch {
            if (!options.host and !options.builder) @import("events.zig").release(.rejected);
            a.die("invalid GitHub release attestation");
        };
        r.release_bundle = null;
    }
    if (r.proof != null) {
        var bad_row: ?usize = null;
        if (!@import("provenance.zig").verify(r, &bad_row)) {
            const reason = "invalid build signature or GitHub provenance";
            if (bad_row) |index| {
                var buf: [128]u8 = undefined;
                const message = std.fmt.bufPrintZ(&buf, reason ++ " at distribution row {d}", .{index + 1}) catch a.die(reason);
                a.die(message.ptr);
            }
            a.die(reason);
        }
        r.proof = null;
        r.attested = true;
    }
}

export fn validate(stage: [*c]const u8, cfg: [*c]const a.Config, envelope: [*c]const a.Envelope, release: [*c]a.Release) void {
    const e: *const a.Envelope = envelope;
    const r: *a.Release = release;
    const expected = header(stageBytes(stage, cfg));
    check(e.n > header_len and e.n < a.SLOT and mem.eql(u8, e.run[0..header_len], &expected) and
        mem.findScalar(u8, e.run[0..e.n], 0) == null);
    const config: *const a.Config = cfg;
    const signed = options.signed_stage or (options.builder and config.key[0] != 0);
    if (options.signed_stage or options.builder) {
        if (signed) a.check_signature(cfg, e);
    }
    const n = e.n - header_len;
    const text: [*]u8 = @ptrCast(c.malloc(n + 1) orelse a.die("out of memory"));
    defer c.free(text);
    @memcpy(text[0..n], e.run[header_len..e.n]);
    text[n] = 0;
    parse_checked(text, r);
    // This is compile-time policy in the unsigned stage. Altering the key
    // slot alone must never enable a native handoff.
    if (!signed) {
        for (r.assets[0..r.count]) |*asset| {
            if (a.native_asset(asset)) a.die("native installers require a signed descriptor");
        }
    }
}

fn read16(bytes: Bytes, off: usize) usize {
    return mem.readInt(u16, bytes[off..][0..2], .little);
}

fn read32(bytes: Bytes, off: usize) usize {
    return mem.readInt(u32, bytes[off..][0..4], .little);
}

fn put16(bytes: []u8, off: usize, value: usize) void {
    mem.writeInt(u16, bytes[off..][0..2], @intCast(value), .little);
}

fn put32(bytes: []u8, off: usize, value: usize) void {
    mem.writeInt(u32, bytes[off..][0..4], @intCast(value), .little);
}

const names = [_]Bytes{ "elide.run", "elide.run.sig" };

// Use the same encoder for building and inspecting. During inspection compare
// each span in place, avoiding another allocation the size of the installer.
const Sink = struct {
    target: union(enum) { write: []u8, verify: Bytes },
    pos: usize,

    fn put(self: *Sink, data: Bytes) void {
        const end = self.pos + data.len;
        switch (self.target) {
            .write => |image| @memcpy(image[self.pos..end], data),
            .verify => |image| check(mem.eql(u8, image[self.pos..end], data)),
        }
        self.pos = end;
    }
};

const Archive = struct {
    records: usize,
    directory: Bytes,
    data: [2]Bytes,
    count: usize,
    len: usize,

    fn init(stage: Bytes, e: *const a.Envelope) Archive {
        const end = stage[stage.len - 22 ..];
        const old = read32(end, 12);
        const pos = read32(end, 16);
        const records = read16(end, 10);
        const count: usize = if (e.s == 0) 1 else 2;
        check(mem.eql(u8, end[0..4], "PK\x05\x06") and old + pos == stage.len - 22 and
            read32(end, 4) == 0 and read16(end, 8) == records and read16(end, 20) == 0 and
            records + count < std.math.maxInt(u16));
        check(e.n > 0 and e.n < a.SLOT and e.s <= a.MAX_SIG);
        var len = stage.len + old + 22 + e.n + e.s;
        for (names[0..count]) |name| len += 30 + 46 + 2 * name.len;
        check(len <= a.MAX_IMAGE);
        return .{
            .records = records + count,
            .directory = stage[pos..][0..old],
            .data = .{ e.run[0..e.n], e.sig[0..e.s] },
            .count = count,
            .len = len,
        };
    }

    fn append(self: *const Archive, sink: *Sink) void {
        var central = [2][46]u8{ @splat(0), @splat(0) };
        for (0..self.count) |i| {
            const name = names[i];
            const bytes = self.data[i];
            var local: [30]u8 = @splat(0);
            local[0..4].* = "PK\x03\x04".*;
            put16(&local, 4, 20);
            put16(&local, 12, 33);
            put32(&local, 14, std.hash.Crc32.hash(bytes));
            put32(&local, 18, bytes.len);
            put32(&local, 22, bytes.len);
            put16(&local, 26, name.len);
            central[i][0..4].* = "PK\x01\x02".*;
            put16(&central[i], 4, 20);
            @memcpy(central[i][6..32], local[4..]);
            put32(&central[i], 42, sink.pos);
            sink.put(&local);
            sink.put(name);
            sink.put(bytes);
        }
        const dir = sink.pos;
        sink.put(self.directory);
        for (0..self.count) |i| {
            sink.put(&central[i]);
            sink.put(names[i]);
        }
        var end: [22]u8 = @splat(0);
        end[0..4].* = "PK\x05\x06".*;
        put16(&end, 8, self.records);
        put16(&end, 10, self.records);
        put32(&end, 12, sink.pos - dir);
        put32(&end, 16, dir);
        sink.put(&end);
        check(sink.pos == self.len);
    }
};

export fn package(stage: [*c]const u8, cfg: [*c]const a.Config, envelope: [*c]const a.Envelope, size: [*c]usize) [*c]u8 {
    const bytes = stageBytes(stage, cfg);
    const archive = Archive.init(bytes, envelope);
    const image: [*]u8 = @ptrCast(c.malloc(archive.len) orelse a.die("installer integrity check failed"));
    @memcpy(image[0..bytes.len], bytes);
    var sink = Sink{ .target = .{ .write = image[0..archive.len] }, .pos = bytes.len };
    archive.append(&sink);
    size.* = archive.len;
    return image;
}

export fn inspect(image: [*c]const u8, len: usize, cfg: [*c]const a.Config, r: [*c]a.Release) void {
    const config: *const a.Config = cfg;
    check(config.length < len and len <= a.MAX_IMAGE);
    const stage = stageBytes(image, cfg);
    const bytes = image[0..len];
    const e: *a.Envelope = @ptrCast(@alignCast(c.malloc(@sizeOf(a.Envelope)) orelse a.die("out of memory")));
    defer c.free(e);
    e.s = 0;
    var off = stage.len;
    const count: usize = if (config.key[0] == 0) 1 else 2;
    for (0..count) |i| {
        const start = off + 30 + names[i].len;
        check(start <= len);
        const n = read32(bytes, off + 18);
        const dst: []u8 = if (i == 0) e.run[0 .. a.SLOT - 1] else &e.sig;
        check(n != 0 and n <= dst.len and n <= len - start);
        @memcpy(dst[0..n], bytes[start..][0..n]);
        if (i == 0) e.n = n else e.s = n;
        off = start + n;
    }
    validate(image, cfg, e, r);
    // Reject alternate names, extra directories, and trailing data.
    const archive = Archive.init(stage, e);
    check(archive.len == len);
    var sink = Sink{ .target = .{ .verify = bytes }, .pos = stage.len };
    archive.append(&sink);
}
