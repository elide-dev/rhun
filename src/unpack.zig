const std = @import("std");
const mem = std.mem;
const zip = @import("zip.zig");
const tar = @import("tar.zig");
const archivePath = @import("path.zig").archivePath;
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const Str = [*c]const u8;
const Atomic = std.atomic.Value(usize);

extern fn archive_lock() void;
extern fn archive_unlock() void;
extern fn archive_makedirs(Str) bool;
const Codec = tar.Codec;
extern fn archive_open([*]const u8, u32, Codec) ?*anyopaque;
extern fn archive_read(*anyopaque, [*]u8, *u32, *u32) c_int;
extern fn archive_close(*anyopaque) void;
extern fn libdeflate_crc32(u32, [*]const u8, usize) u32;
extern fn libdeflate_alloc_decompressor() ?*anyopaque;
extern fn libdeflate_free_decompressor(*anyopaque) void;
extern fn libdeflate_deflate_decompress_ex(*anyopaque, [*]const u8, usize, [*]u8, usize, *usize, *usize) c_int;
extern fn zip_decoder_name() Str;
extern fn zip_crc_name() Str;

pub fn traceZip() void {
    _ = c.fprintf(c.stderr(), "ZIP block DEFLATE %s | streaming zlib | CRC-32 %s\n", zip_decoder_name(), zip_crc_name());
}

const Entry = struct {
    path: [1024]u8,
    member: zip.Member,

    fn init(e: *Entry, root: []const u8, m: zip.Member) bool {
        if (root.len + 2 + m.name.len > e.path.len) return false;
        @memcpy(e.path[0..root.len], root);
        e.path[root.len] = '/';
        const name = e.path[root.len + 1 ..][0..m.name.len];
        @memcpy(name, m.name);
        e.member = m;
        e.member.name = name;
        return true;
    }

    fn dirs(e: *Entry) bool {
        const slash = mem.findScalarLast(u8, c.span(&e.path), '/').?;
        if (e.member.kind != .dir) e.path[slash] = 0;
        defer e.path[slash] = '/';
        return c.interrupted() == 0 and archive_makedirs(&e.path);
    }
};
var entries: []Entry = &.{};
var cursor = Atomic.init(0);
var schedule: []u16 = &.{};
var completed = Atomic.init(0);
var failed = Atomic.init(0);

var extracting: *const a.Asset = undefined;
var extracted = Atomic.init(0);

fn writeChunk(fd: c_int, bytes: []const u8) bool {
    var left = bytes;
    while (left.len != 0 and c.interrupted() == 0) {
        const n = c.write(fd, left.ptr, left.len);
        if (n < 0 and os.os_errno() == os.EINTR) continue;
        if (n <= 0) return false;
        if (!@import("options").host and @import("events.zig").enabled()) {
            const size: usize = @intCast(n);
            const done = extracted.fetchAdd(size, .monotonic) + size;
            @import("events.zig").progress(.extract, extracting, done);
        }
        left = left[@intCast(n)..];
    }
    return left.len == 0;
}
// Bound the total live output buffers across the pool. Fewer workers
// can decode larger members without exceeding the overall budget.
const budget = 256 << 20;
const max_block = 128 << 20;

const BlockDecoder = struct {
    decoder: ?*anyopaque = null,
    bytes: []u8 = &.{},

    fn deinit(self: *BlockDecoder) void {
        if (self.decoder) |z| libdeflate_free_decompressor(z);
        if (self.bytes.len != 0) c.free(self.bytes.ptr);
    }

    fn decode(self: *BlockDecoder, fd: c_int, m: zip.Member) ?bool {
        const limit = @min(max_block, budget / @as(usize, @intCast(@max(a.jobs, 1))));
        if (m.size > limit or m.data.len > limit + (1 << 20)) return null;
        if (self.decoder == null) self.decoder = libdeflate_alloc_decompressor() orelse return null;
        if (self.bytes.len == 0 or self.bytes.len < m.size) {
            if (self.bytes.len != 0) c.free(self.bytes.ptr);
            self.bytes = &.{};
            const capacity = @min(limit, std.math.ceilPowerOfTwoAssert(usize, @max(65536, m.size)));
            const ptr: [*]u8 = @ptrCast(c.malloc(capacity) orelse return null);
            self.bytes = ptr[0..capacity];
        }
        return self.block(fd, m, self.bytes);
    }

    fn block(self: *BlockDecoder, fd: c_int, m: zip.Member, output: []u8) bool {
        var consumed: usize = undefined;
        var produced: usize = undefined;
        if (libdeflate_deflate_decompress_ex(self.decoder.?, m.data.ptr, m.data.len, output.ptr, m.size, &consumed, &produced) != 0 or
            consumed != m.data.len or produced != m.size) return false;
        var crc: u32 = 0;
        var pos: usize = 0;
        while (pos < produced) {
            const end = @min(pos + (1 << 20), produced);
            const chunk = output[pos..end];
            crc = libdeflate_crc32(crc, chunk.ptr, chunk.len);
            if (!writeChunk(fd, chunk)) return false;
            pos = end;
        }
        return crc == m.crc;
    }
};

fn stream(fd: c_int, m: zip.Member, block: *BlockDecoder) bool {
    if (!m.deflate) {
        return writeChunk(fd, m.data) and libdeflate_crc32(0, m.data.ptr, m.size) == m.crc;
    }
    if (block.decode(fd, m)) |ok| return ok;
    const z = archive_open(m.data.ptr, @intCast(m.data.len), .deflate) orelse return false;
    defer archive_close(z);
    var buf: [65536]u8 = undefined;
    var total: u32 = 0;
    var crc: u32 = 0;
    while (c.interrupted() == 0) {
        var len: u32 = buf.len;
        var remaining: u32 = undefined;
        const status = archive_read(z, &buf, &len, &remaining);
        if ((status != 0 and status != 1) or len > m.size - total or !writeChunk(fd, buf[0..len])) return false;
        crc = libdeflate_crc32(crc, &buf, len);
        total += len;
        if (status == 1) return total == m.size and crc == m.crc and remaining == 0;
    }
    return false;
}
fn extract(entry: *const Entry, block: *BlockDecoder) bool {
    // Serialize descriptor reuse on XNU. Decode and write in parallel.
    archive_lock();
    const fd = os.os_create_exclusive(&entry.path, if (entry.member.executable) 0o755 else 0o644);
    archive_unlock();
    if (fd < 0) return false;
    const ok = stream(fd, entry.member, block);
    archive_lock();
    defer archive_unlock();
    return c.close(fd) == 0 and ok;
}
fn worker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var block = BlockDecoder{};
    defer block.deinit();
    while (failed.load(.monotonic) == 0 and c.interrupted() == 0) {
        const i = cursor.fetchAdd(1, .monotonic);
        if (i >= entries.len) break;
        const index = if (schedule.len == 0) i else schedule[i];
        const entry = &entries[index];
        if (entry.member.kind == .file and !extract(entry, &block)) {
            failed.store(index + 1, .monotonic);
            break;
        }
        a.ui_update(completed.fetchAdd(1, .monotonic) + 1);
    }
    return null;
}

// Resolve a relative link entirely inside the validated inventory. Validate
// all names and targets before creating the first symlink.
fn linkEntry(entry: *const Entry, root: []const u8, create: bool) bool {
    const m = entry.member;
    const data = m.data;
    if (c.isWindows() or m.deflate or data.len == 0 or data.len >= 512 or mem.findScalar(u8, data, 0) != null) return false;
    if (create) {
        var target: [512]u8 = undefined;
        @memcpy(target[0..data.len], data);
        target[data.len] = 0;
        return c.symlink(&target, &entry.path) == 0;
    }
    const name = c.span(&entry.path);
    var parent = name[0..mem.findScalarLast(u8, name, '/').?];
    var tail = data;
    while (mem.startsWith(u8, tail, "../")) {
        if (parent.len <= root.len) return false;
        parent = parent[0 .. mem.findScalarLast(u8, parent, '/') orelse return false];
        tail = tail[3..];
    }
    if (!archivePath(tail) or parent.len + tail.len + 2 > entry.path.len) return false;
    for (entries) |*candidate| {
        const path = c.span(&candidate.path);
        if (path.len == parent.len + 1 + tail.len and path[parent.len] == '/' and mem.startsWith(u8, path, parent) and mem.endsWith(u8, path, tail)) return true;
    }
    return false;
}
fn inspectZip(bytes: []const u8, root: []const u8, asset: *const a.Asset) bool {
    var d = zip.Directory.open(bytes) orelse return false;
    if (asset.entries != 0 and asset.entries != d.remaining) return false;
    const ptr: [*]Entry = @ptrCast(@alignCast(c.calloc(d.remaining, @sizeOf(Entry)) orelse return false));
    entries = ptr[0..d.remaining];
    const store = c.eq(&asset.format, "store");
    for (entries) |*e| {
        if (c.interrupted() != 0) return false;
        const m = d.next(store) orelse return false;
        if (m.kind == .link and (m.deflate or libdeflate_crc32(0, m.data.ptr, m.size) != m.crc)) return false;
        if (!e.init(root, m)) return false;
    }
    return d.headers.len == 0 and inventory(root, asset, d.total);
}

// Sort an index, preserving --list-files order. A path sorts immediately
// before its children, including when names also contain punctuation.
fn before(_: void, a_index: u16, b_index: u16) bool {
    const lhs = entries[a_index].member.name;
    const rhs = entries[b_index].member.name;
    for (0..@min(lhs.len, rhs.len)) |i| {
        if (lhs[i] == rhs[i]) continue;
        return lhs[i] == '/' or (rhs[i] != '/' and lhs[i] < rhs[i]);
    }
    return lhs.len < rhs.len;
}

fn uniquePaths() bool {
    const ptr: [*]u16 = @ptrCast(@alignCast(c.malloc(entries.len * @sizeOf(u16)) orelse return false));
    defer c.free(ptr);
    const order = ptr[0..entries.len];
    for (order, 0..) |*index, i| index.* = @intCast(i);
    std.sort.heap(u16, order, {}, before);
    for (order[1..], 0..) |index, i| {
        const prev = entries[order[i]].member;
        const name = entries[index].member.name;
        if (!mem.startsWith(u8, name, prev.name)) continue;
        if (name.len == prev.name.len or (name[prev.name.len] == '/' and prev.kind != .dir)) return false;
    }
    return true;
}

fn inventory(root: []const u8, asset: *const a.Asset, total: u64) bool {
    if (entries.len == 0 or (asset.entries != 0 and (asset.entries != entries.len or total != asset.expanded))) return false;
    if (!uniquePaths()) return false;
    const names = c.span(&asset.roots);
    var seen: [512]bool = @splat(false);
    for (entries) |*e| {
        const m = e.member;
        if (asset.entries != 0) {
            const top = mem.sliceTo(m.name, '/');
            var parts = mem.tokenizeScalar(u8, names, ',');
            while (parts.next()) |part| {
                if (mem.eql(u8, part, top)) {
                    seen[@intFromPtr(part.ptr) - @intFromPtr(names.ptr)] = true;
                    break;
                }
            } else return false;
        }
    }
    var parts = mem.tokenizeScalar(u8, names, ',');
    while (parts.next()) |part| if (!seen[@intFromPtr(part.ptr) - @intFromPtr(names.ptr)]) return false;
    for (entries) |*e| if (e.member.kind == .link and !linkEntry(e, root, false)) return false;
    return true;
}
// A tar stream has no central directory. Keep only the inventory in memory,
// stream regular files into a private empty tree and defer all links until
// the final checksums, declared contents and link targets have been checked.
fn readTar(bytes: []const u8, root: []const u8, asset: *const a.Asset, codec: Codec, next: ?tar.Continuation) bool {
    var stream_reader = tar.Stream.open(bytes, codec) catch return false;
    defer stream_reader.close();
    stream_reader.continuation = next;
    const capacity = if (asset.entries != 0) asset.entries else 30000;
    const ptr: [*]Entry = @ptrCast(@alignCast(c.calloc(capacity, @sizeOf(Entry)) orelse return false));
    entries = ptr[0..0];
    defer if (entries.len == 0) c.free(ptr);
    var total: u64 = 0;
    const bytes_progress = root.len > 0 and asset.expanded != 0;
    if (root.len > 0) a.ui_phase(a.EXTRACT, if (bytes_progress) asset.expanded else 0);
    while (stream_reader.next() catch return false) |m| {
        total += m.size;
        if (entries.len >= capacity or total > 8 << 30 or (asset.entries != 0 and total > asset.expanded)) return false;
        const e = &ptr[entries.len];
        if (!e.init(root, m)) return false;
        if (m.kind == .link) {
            const target: [*]u8 = @ptrCast(c.malloc(m.data.len) orelse return false);
            @memcpy(target[0..m.data.len], m.data);
            e.member.data = target[0..m.data.len];
        }
        entries.len += 1;
        var fd: c_int = -1;
        if (root.len > 0) {
            if (!e.dirs()) return false;
            if (m.kind == .file) {
                fd = os.os_create_exclusive(&e.path, if (m.executable) 0o755 else 0o644);
                if (fd < 0) return false;
            }
        }
        if (m.kind == .file) {
            stream_reader.consume(m.size, fd, if (bytes_progress) total - m.size else null, writeChunk) catch {
                if (fd >= 0) _ = c.close(fd);
                return false;
            };
            if (fd >= 0 and c.close(fd) != 0) return false;
        }
        if (root.len > 0) a.ui_update(if (bytes_progress) total else entries.len);
    }
    return inventory(root, asset, total);
}

export fn unpack(data: [*c]u8, len: usize, destination: Str, asset: *const a.Asset, list: bool) bool {
    return unpackParts(data[0..len], destination, asset, list, null);
}

pub fn unpackParts(data: []u8, destination: Str, asset: *const a.Asset, list: bool, next: ?tar.Continuation) bool {
    extracting = asset;
    extracted.store(0, .monotonic);
    const codec: Codec = if (c.eq(&asset.format, "tzst"))
        .zstd
    else if (c.eq(&asset.format, "txz"))
        .xz
    else if (c.eq(&asset.format, "tgz"))
        .gzip
    else
        .deflate;
    const compressed_tar = codec != .deflate;
    defer {
        if (compressed_tar) for (entries) |*e| {
            if (e.member.kind == .link) c.free(@constCast(e.member.data.ptr));
        };
        if (entries.len != 0) c.free(entries.ptr);
        entries = &.{};
    }
    const root = c.span(destination);
    if (compressed_tar) {
        if (!readTar(data, root, asset, codec, next)) return false;
    } else if (!inspectZip(data, root, asset)) return false;
    if (destination == null) {
        if (list) for (entries) |*e| {
            const kind: Str = switch (e.member.kind) {
                .dir => "dir",
                .link => "link",
                .file => "file",
            };
            _ = c.printf("%s\t%u\t%s\n", kind, e.member.size, e.path[1..].ptr);
        };
        return true;
    }
    if (!compressed_tar and !extractZip()) return false;
    for (entries) |*e| if (e.member.kind == .link and !linkEntry(e, root, true)) return false;
    return true;
}

fn largestFirst(_: void, left: u16, right: u16) bool {
    if (entries[left].member.size == entries[right].member.size) return left < right;
    return entries[left].member.size > entries[right].member.size;
}

fn extractZip() bool {
    // Do not move the entries themselves: their names point into their paths.
    if (a.jobs > 1) {
        if (c.malloc(entries.len * @sizeOf(u16))) |ptr| {
            const order: [*]u16 = @ptrCast(@alignCast(ptr));
            schedule = order[0..entries.len];
            for (schedule, 0..) |*index, i| index.* = @intCast(i);
            std.sort.heap(u16, schedule, {}, largestFirst);
        }
    }
    defer if (schedule.len != 0) {
        c.free(schedule.ptr);
        schedule = &.{};
    };
    a.ui_phase(a.EXTRACT, entries.len);
    for (entries) |*e| if (!e.dirs()) return false;
    cursor.store(0, .monotonic);
    completed.store(0, .monotonic);
    failed.store(0, .monotonic);
    if (!a.parallel(worker, a.jobs) or c.interrupted() != 0) return false;
    const error_index = failed.load(.monotonic);
    if (error_index != 0) {
        a.ui_finish(false);
        _ = c.fprintf(c.stderr(), "Failed to extract %s\n", &entries[error_index - 1].path);
        return false;
    }
    return true;
}
