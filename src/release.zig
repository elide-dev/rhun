// Parsing policy for the public, signed descriptor. Fields are delimited
// before conversion. A value too long for the ABI may never become two fields.
const std = @import("std");
const a = @import("abi.zig");
const mem = std.mem;
const Bytes = []const u8;

fn eq(lhs: Bytes, rhs: Bytes) bool {
    return mem.eql(u8, lhs, rhs);
}

fn oneOf(value: Bytes, choices: []const Bytes) bool {
    for (choices) |choice| if (eq(value, choice)) return true;
    return false;
}

fn copy(dst: []u8, src: Bytes) bool {
    if (src.len >= dst.len) return false;
    @memcpy(dst[0..src.len], src);
    dst[src.len] = 0;
    return true;
}

fn tokenByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
}

fn identifier(s: Bytes) bool {
    for (s) |c| if (!tokenByte(c)) return false;
    return s.len != 0;
}

export fn token(s: [*c]const u8) bool {
    return s != null and identifier(mem.span(s));
}

fn skin(s: Bytes) bool {
    return oneOf(s, &.{ "aurora", "ember", "tide" });
}

export fn valid_skin(s: [*c]const u8) bool {
    return s != null and skin(mem.span(s));
}

fn decimal(comptime T: type, s: Bytes) ?T {
    // parseUnsigned also accepts separators, which the descriptor does not.
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseUnsigned(T, s, 10) catch null;
}

fn digest(s: Bytes) bool {
    return s.len == 64 and mem.findNone(u8, s, "0123456789abcdef") == null;
}

// NAME VERSION INDEX [SKIN [#RRGGBB #RRGGBB #RRGGBB]]
fn branding(r: *a.Release, line: Bytes) bool {
    var fields = mem.tokenizeAny(u8, line, " \t");
    const name = fields.next() orelse return false;
    const version = fields.next() orelse return false;
    if (!identifier(name) or !identifier(version) or
        !copy(&r.name, name) or !copy(&r.version, version)) return false;
    r.color = decimal(u8, fields.next() orelse return false) orelse return false;
    const style = fields.next() orelse return true;
    if (!skin(style) or !copy(&r.skin, style)) return false;
    if (fields.peek() == null) return true;
    for (&r.rgb) |*rgb| {
        const hex = fields.next() orelse return false;
        if (hex.len != 7 or hex[0] != '#') return false;
        for (hex[1..]) |c| if (!std.ascii.isHex(c)) return false;
        rgb.* = std.fmt.parseUnsigned(u24, hex[1..], 16) catch return false;
    }
    r.palette = true;
    return fields.next() == null;
}

fn question(r: *a.Release, line: Bytes) bool {
    const ids = [a.QUESTION_COUNT]Bytes{ "method", "path", "cleanup", "confirm", "report" };
    const sep = mem.findScalar(u8, line, ' ') orelse return false;
    const label = line[sep + 1 ..];
    if (r.count != 0 or label.len == 0 or label[0] == ' ') return false;
    for (label) |c| if (!std.ascii.isPrint(c)) return false;
    for (ids, &r.questions) |id, *slot| {
        if (eq(line[0..sep], id)) return slot[0] == 0 and copy(slot, label);
    }
    return false;
}

fn native(asset: *const a.Asset) bool {
    const os = mem.sliceTo(&asset.os, 0);
    const format = mem.sliceTo(&asset.format, 0);
    return (eq(os, "windows") and oneOf(format, &.{ "msi", "exe" })) or
        (eq(os, "macos") and oneOf(format, &.{ "pkg", "dmg" }));
}

export fn native_asset(asset: [*c]const a.Asset) bool {
    return asset != null and native(asset);
}

// Bind exactly one publisher to the preceding native asset. Disk images also
// name the only top-level bundle or package eligible for handoff.
fn publisher(asset: *a.Asset, line: Bytes) bool {
    if (eq(mem.sliceTo(&asset.os, 0), "windows")) {
        const prefix = "publisher sha256 ";
        if (!mem.startsWith(u8, line, prefix)) return false;
        const pin = line[prefix.len..];
        return digest(pin) and copy(&asset.publisher, pin);
    }
    const prefix = "publisher team ";
    if (!mem.startsWith(u8, line, prefix)) return false;
    const team = line[prefix.len..];
    if (team.len < 10) return false;
    for (team[0..10]) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return false;
    if (!copy(&asset.publisher, team[0..10])) return false;
    if (eq(mem.sliceTo(&asset.format, 0), "pkg")) return team.len == 10;
    if (team.len < 12 or team[10] != ' ') return false;
    const name = team[11..];
    if (name.len <= 4 or !std.ascii.isAlphanumeric(name[0]) or
        !oneOf(name[name.len - 4 ..], &.{ ".app", ".pkg" })) return false;
    for (name) |c| if (!tokenByte(c) and c != ' ') return false;
    return copy(&asset.member, name);
}

fn contents(asset: *a.Asset, line: Bytes) bool {
    if (asset.entries != 0 or native(asset)) return false;
    var fields = mem.tokenizeAny(u8, line, " \t");
    asset.entries = decimal(u32, fields.next() orelse return false) orelse return false;
    asset.expanded = decimal(u64, fields.next() orelse return false) orelse return false;
    const roots = fields.next() orelse return false;
    if (asset.entries == 0 or asset.entries > 30000 or asset.expanded > 8 << 30 or
        !copy(&asset.roots, roots) or fields.next() != null) return false;
    var names = mem.splitScalar(u8, roots, ',');
    var start: usize = 0;
    while (names.next()) |name| {
        if (!identifier(name) or name[name.len - 1] == '.') return false;
        var prior = mem.tokenizeScalar(u8, roots[0..start], ',');
        while (prior.next()) |other| if (eq(other, name)) return false;
        start += name.len + 1;
    }
    return true;
}

// Only a public project token or unauthenticated collector can be embedded.
// No arbitrary headers, query, fragment or userinfo.
fn collector(endpoint: Bytes) bool {
    const prefix = "https://";
    if (!mem.startsWith(u8, endpoint, prefix)) return false;
    const rest = endpoint[prefix.len..];
    const slash = mem.findScalar(u8, rest, '/') orelse return false;
    const path = rest[slash..];
    const authority = rest[0..slash];
    const colon = mem.findScalar(u8, authority, ':') orelse authority.len;
    const host = authority[0..colon];
    if (host.len == 0 or host[0] == '.' or host[host.len - 1] == '.') return false;
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return false;
    if (colon < authority.len) {
        const port = authority[colon + 1 ..];
        if (port.len > 5 or (decimal(u16, port) orelse 0) == 0) return false;
    }
    if (!mem.endsWith(u8, path, "/v1/logs") or mem.find(u8, path, "//") != null or
        mem.find(u8, path, "/.") != null) return false;
    for (path) |c| if (!tokenByte(c) and c != '/') return false;
    return true;
}

fn reporting(r: *a.Release, line: Bytes) bool {
    var fields = mem.tokenizeAny(u8, line, " \t");
    const mode = fields.next() orelse return false;
    const endpoint = fields.next() orelse return false;
    if (!oneOf(mode, &.{ "opt-in", "opt-out" }) or !collector(endpoint) or
        !copy(&r.endpoint, endpoint)) return false;
    r.opt_out = eq(mode, "opt-out");
    if (fields.next()) |project| {
        if (project.len <= 4 or !mem.startsWith(u8, project, "phc_") or
            !identifier(project) or !copy(&r.project, project)) return false;
    }
    return fields.next() == null;
}

fn filename(value: Bytes) bool {
    return identifier(value) and @import("path.zig").archivePath(value);
}

fn destination(r: *a.Release, line: Bytes) bool {
    if (r.count != 0 or r.directory[0] != 0) return false;
    var fields = mem.tokenizeScalar(u8, line, ' ');
    const name = fields.next() orelse return false;
    if (!filename(name) or !copy(&r.directory, name)) return false;
    if (fields.next()) |env| {
        if (!mem.endsWith(u8, env, "_HOME") or env.len <= 5 or !std.ascii.isUpper(env[0])) return false;
        for (env) |ch| if (!std.ascii.isUpper(ch) and !std.ascii.isDigit(ch) and ch != '_') return false;
        if (!copy(&r.home_env, env)) return false;
    }
    return fields.next() == null;
}

fn distribution(r: *a.Release, line: Bytes) bool {
    const asset = &r.assets[r.count];
    var fields = mem.tokenizeAny(u8, line, " \t");
    if (mem.startsWith(u8, line, "component ")) {
        _ = fields.next();
        const name = fields.next() orelse return false;
        if (!identifier(name) or !std.ascii.isAlphanumeric(name[0]) or !copy(&asset.component, name)) return false;
    }
    const os = fields.next() orelse return false;
    const arch = fields.next() orelse return false;
    const cpu = fields.next() orelse return false;
    const flavor = fields.next() orelse return false;
    var format = fields.next() orelse return false;
    const mac = mem.startsWith(u8, format, "macos>=");
    const windows = mem.startsWith(u8, format, "windows>=");
    if (mac or windows or eq(format, "musl") or mem.startsWith(u8, format, "glibc>=")) {
        const platform = if (mac) "macos" else if (windows) "windows" else "linux";
        if (!eq(os, platform) or !copy(&asset.requirement, format)) return false;
        if (!eq(format, "musl") and @import("selection.zig").minimum(format) == null) return false;
        format = fields.next() orelse return false;
    }
    format = @import("selection.zig").archiveFormat(format) orelse format;
    const size = decimal(u32, fields.next() orelse return false) orelse return false;
    const pin = @import("digest.zig").parse(fields.next() orelse return false) orelse return false;
    const url = fields.next() orelse return false;
    if (fields.next() != null or !oneOf(os, &.{ "linux", "macos", "windows" }) or
        !oneOf(arch, &.{ "amd64", "arm64" }) or
        !(eq(cpu, "base") or (eq(cpu, "avx2") and eq(arch, "amd64"))) or
        !identifier(flavor) or mem.startsWith(u8, flavor, "with-") or @import("cli.zig").lookup(flavor) != null or size == 0 or size == std.math.maxInt(u32) or
        !mem.startsWith(u8, url, "https://") or url.len <= 8 or
        mem.findScalar(u8, "/?#:", url[8]) != null or mem.findAny(u8, url, "@\\") != null) return false;
    for (url) |c| if (c < 33 or c > 126) return false;
    if (!copy(&asset.os, os) or !copy(&asset.arch, arch) or !copy(&asset.cpu, cpu) or
        !copy(&asset.flavor, flavor) or !copy(&asset.format, format) or
        !copy(&asset.sha, pin.hex) or !copy(&asset.url, url)) return false;
    asset.size = size;
    asset.blake3 = pin.blake3;
    if (!oneOf(format, &.{ "zip", "store", "txz", "tgz", "tzst" }) and
        (!native(asset) or asset.component[0] != 0 or pin.blake3)) return false;

    // Bandwidth and CPU may select variants, never the installation method.
    for (r.assets[0..r.count]) |*other| {
        if (!eq(mem.sliceTo(&other.os, 0), os) or !eq(mem.sliceTo(&other.arch, 0), arch) or
            !eq(mem.sliceTo(&other.flavor, 0), flavor) or
            !eq(mem.sliceTo(&other.component, 0), mem.sliceTo(&asset.component, 0))) continue;
        // One version floor per variant. Linux may also supply a static musl row.
        if (other.requirement[0] != asset.requirement[0]) {
            if (other.requirement[0] == 0 or asset.requirement[0] == 0) return false;
            continue;
        }
        if (!eq(mem.sliceTo(&other.requirement, 0), mem.sliceTo(&asset.requirement, 0))) return false;
        if (eq(mem.sliceTo(&other.format, 0), format)) {
            if (eq(mem.sliceTo(&other.cpu, 0), cpu)) return false;
        } else if (native(asset) or native(other)) return false;
    }
    r.count += 1;
    return true;
}

const Lines = struct {
    rest: []u8,

    // Keep the proof borrowed from the descriptor and NUL-terminated for
    // provenance verification, including when followed by blank lines.
    fn next(self: *Lines) ?[]u8 {
        while (self.rest.len != 0) {
            const n = mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
            var line = self.rest[0..n];
            if (n < self.rest.len) self.rest[n] = 0;
            self.rest = self.rest[@min(n + 1, self.rest.len)..];
            if (n == 0) continue;
            if (line[n - 1] == '\r') {
                line[n - 1] = 0;
                line = line[0 .. n - 1];
            }
            return line;
        }
        return null;
    }
};

fn descriptor(data: []u8, r: *a.Release) error{TooManyDistributions}!bool {
    @memset(mem.asBytes(r), 0);
    // Preserve the original space for rows and allow embedded proofs to
    // use the additional 128 KiB. Count both signed lines in full.
    var row_bytes = data.len;
    var used: usize = 0;
    var lines = Lines{ .rest = data };
    if (!branding(r, lines.next() orelse return false)) return false;
    while (lines.next()) |line| {
        if (r.proof != null or (r.release_bundle != null and !mem.startsWith(u8, line, "@github-v1 "))) return false;
        if (mem.startsWith(u8, line, "requires ")) {
            if (!@import("components.zig").add(r, line["requires ".len..])) return false;
        } else if (mem.startsWith(u8, line, "destination xdg ")) {
            if (!destination(r, line["destination xdg ".len..])) return false;
        } else if (mem.startsWith(u8, line, "launcher ") or mem.startsWith(u8, line, "manifest ")) {
            const field = if (line[0] == 'l') &r.launcher else &r.manifest;
            const name = line["launcher ".len..];
            if (r.count != 0 or field[0] != 0 or !filename(name) or !copy(field, name)) return false;
            if (line[0] == 'l' and !std.ascii.isAlphanumeric(name[0])) return false;
            if (line[0] == 'm' and (name[0] != '.' or std.ascii.eqlIgnoreCase(name, ".install-receipt"))) return false;
        } else if (eq(line, "interactive on")) {
            if (r.interactive or r.count != 0) return false;
            r.interactive = true;
        } else if (mem.startsWith(u8, line, "telemetry ")) {
            if (r.count != 0 or r.endpoint[0] != 0 or !reporting(r, line["telemetry ".len..])) return false;
        } else if (mem.startsWith(u8, line, "question ")) {
            if (!question(r, line["question ".len..])) return false;
        } else if (mem.startsWith(u8, line, "github ")) {
            const url = line["github ".len..];
            if (r.count == 0 or @import("github.zig").kind(url) == null) return false;
            const asset = &r.assets[r.count - 1];
            if (asset.github[0] != 0 or !copy(&asset.github, url)) return false;
        } else if (mem.startsWith(u8, line, "chunks-sha256 ")) {
            if (r.count == 0) return false;
            const asset = &r.assets[r.count - 1];
            if (asset.chunk_start != 0 or !eq(mem.sliceTo(&asset.format, 0), "tzst")) return false;
            const count = (asset.size + a.chunk_size - 1) / a.chunk_size;
            if (count > r.chunks.len - used) return false;
            asset.chunk_start = @intCast(used + 1);
            var pins = mem.splitScalar(u8, line["chunks-sha256 ".len..], ' ');
            for (r.chunks[used..][0..count]) |*pin| {
                const hex = pins.next() orelse return false;
                if (!digest(hex)) return false;
                _ = std.fmt.hexToBytes(pin, hex) catch return false;
            }
            if (pins.next() != null) return false;
            used += count;
        } else if (mem.startsWith(u8, line, "contents ")) {
            if (r.count == 0 or !contents(&r.assets[r.count - 1], line["contents ".len..])) return false;
        } else if (mem.startsWith(u8, line, "@github-release-v1 ")) {
            if (r.count == 0) return false;
            row_bytes -= line.len;
            r.release_bundle = line["@github-release-v1 ".len..].ptr;
        } else if (mem.startsWith(u8, line, "@github-v1 ")) {
            for (r.assets[0..r.count]) |asset| if (asset.blake3) return false;
            row_bytes -= line.len;
            r.proof = line.ptr;
        } else {
            // The final row can still have contents, mirrors and proofs.
            if (r.count == r.assets.len) return error.TooManyDistributions;
            if (!distribution(r, line)) return false;
            const asset = &r.assets[r.count - 1];
            if (native(asset) and !publisher(asset, lines.next() orelse return false)) return false;
        }
    }
    if (row_bytes > 130983) return false;
    if (r.questions[a.REPORT][0] != 0 and r.endpoint[0] == 0) return false;
    if (r.interactive and r.questions[a.CONFIRM][0] == 0) return false;
    const assets = r.assets[0..r.count];
    for (assets) |*component| {
        if (component.component[0] == 0) continue;
        for (assets) |*base| {
            if (base.component[0] == 0 and !native(base) and
                mem.eql(u8, &component.os, &base.os) and mem.eql(u8, &component.arch, &base.arch) and
                mem.eql(u8, &component.flavor, &base.flavor) and mem.eql(u8, &component.requirement, &base.requirement)) break;
        } else return false;
    }
    return r.count != 0 and @import("components.zig").validate(r);
}

fn parseBounded(data: [*c]u8, r: [*c]a.Release) error{TooManyDistributions}!bool {
    if (data == null or r == null) return false;
    for (0..a.SLOT) |n| {
        if (data[n] == 0) return descriptor(data[0..n], r);
    }
    return false;
}

// The host parser remains a nonfatal boolean API. Production callers also
// need to distinguish a full distribution table from a malformed row.
export fn parse(data: [*c]u8, r: [*c]a.Release) bool {
    return parseBounded(data, r) catch false;
}

pub fn parseChecked(data: [*c]u8, r: *a.Release) void {
    const valid = parseBounded(data, r) catch
        a.die(std.fmt.comptimePrint("release exceeds {d} distribution rows", .{a.MAX_ASSETS}));
    if (!valid) a.die("invalid release descriptor");
}

const sample_sha = "a" ** 64;
const row = "linux amd64 base default zip 1 " ++ sample_sha ++ " https://example.org/tool.zip\n";

fn accepts(bytes: Bytes) bool {
    const allocator = std.testing.allocator;
    const r = allocator.create(a.Release) catch unreachable;
    defer allocator.destroy(r);
    const data = allocator.dupeZ(u8, bytes) catch unreachable;
    defer allocator.free(data);
    return parse(data.ptr, r);
}

test "large descriptors count distributions independently of metadata lines" {
    const storage = try std.testing.allocator.alloc(u8, a.SLOT);
    defer std.testing.allocator.free(storage);
    var out = std.Io.Writer.fixed(storage);
    try out.writeAll("App 1 39\n");
    for (0..128) |i| {
        try out.print("linux amd64 base variant{d} zip 1 {s} https://example.org/{s}/tool.zip\n", .{ i, sample_sha, "x" ** 450 });
        try out.writeAll("contents 1 1 bin\n");
    }
    try std.testing.expect(out.buffered().len > 64 << 10);
    try std.testing.expect(accepts(out.buffered()));
    try out.writeAll(row);
    try std.testing.expect(!accepts(out.buffered()));
    try out.writeByte(0);
    const r = try std.testing.allocator.create(a.Release);
    defer std.testing.allocator.destroy(r);
    try std.testing.expectError(error.TooManyDistributions, parseBounded(storage.ptr, r));
}

test "chunk pins must cover the exact compressed size of one Zstandard row" {
    const tzst = "App 1 1\nlinux amd64 base default tzst 4194305 " ++ sample_sha ++ " https://example.org/app.tzst\n";
    const valid = "chunks-sha256 " ++ sample_sha ++ " " ++ sample_sha ++ "\n";
    try std.testing.expect(accepts(tzst ++ valid));
    try std.testing.expect(!accepts(tzst ++ valid ++ valid));
    try std.testing.expect(!accepts(tzst ++ "chunks-sha256 " ++ sample_sha));
    try std.testing.expect(!accepts(tzst ++ "chunks-sha256 " ++ sample_sha ++ " bad"));
    try std.testing.expect(!accepts("App 1 1\n" ++ row ++ "chunks-sha256 " ++ sample_sha));
}

test "numbers are unsigned, delimited decimal and bounded before narrowing" {
    const expect = std.testing.expect;
    try expect(accepts("App 1 255\r\n" ++ row ++ "contents 30000 8589934592 bin,lib"));
    for ([_]Bytes{ "256", "4294967297", "+1", "-0", "3_9", "1tide" }) |bad| {
        var buf: [512]u8 = undefined;
        try expect(!accepts(try std.fmt.bufPrint(&buf, "App 1 {s}\n" ++ row, .{bad})));
    }
    try expect(!accepts("App 1 1\n" ++ row ++ "contents 4294967297 1 bin"));
    try expect(!accepts("App 1 1\n" ++ row ++ "contents 1 18446744073709551617 bin"));
    try expect(!accepts("App 1 1\nlinux amd64 base default zip 4294967295 " ++ sample_sha ++ " https://e/a"));
    try expect(!accepts("App 1 1\nlinux amd64 base default zip 1" ++ sample_sha ++ " https://e/a"));
    try expect(!accepts("x" ** a.SLOT));
}

test "policy cannot be changed by a variant, late directive or duplicate" {
    const expect = std.testing.expect;
    const app = "App 1 1 aurora #123abc #ABCDEF #000000\n";
    const pkg = "macos arm64 base default pkg 2 " ++ sample_sha ++ " https://e/a\npublisher team AB12CD34EF\n";
    try expect(accepts(app ++ pkg));
    try expect(!accepts(app ++ pkg ++ "macos arm64 base default zip 2 " ++ sample_sha ++ " https://e/b\n"));
    try expect(!accepts(app ++ row ++ row));
    try expect(!accepts(app ++ row ++ "contents 1 1 bin,bin\n"));
    try expect(!accepts(app ++ row ++ "@github-v1 abc\ncontents 1 1 bin\n"));
    try expect(!accepts(app ++ row ++ "telemetry opt-out https://e/v1/logs\n"));
    try expect(!accepts(app ++ "interactive on\n" ++ row));
    try expect(!accepts(app ++ "question confirm Install?\x1b[K\n" ++ row));
}

test "reporting destinations forbid credentials and malformed ports" {
    const expect = std.testing.expect;
    try expect(collector("https://telemetry.example:65535/app/v1/logs"));
    for ([_]Bytes{
        "https://user@example/v1/logs", "https://example:65536/v1/logs",
        "https://example:0/v1/logs",    "https://example:+5/v1/logs",
        "https://example/../v1/logs",   "https://example/v1/logs?token=x",
    }) |bad| try expect(!collector(bad));
}

test "interactive and reporting prompts preserve their exact signed policy" {
    const app = "App 1 39 tide\r\ninteractive on\r\n";
    const confirm = "question confirm Ready to install?\r\n";
    const report = "question report Send a failure report?\r\n";
    const endpoint = "https://example.org:443/collector/v1/logs";
    const telemetry = "telemetry opt-out " ++ endpoint ++ " phc_public\r\n";
    const data = app ++ confirm ++ report ++ telemetry ++ row ++ "@github-v1 fixture\r\n\n";
    var text = (data ++ "\x00").*;
    var r: a.Release = undefined;
    const expect = std.testing.expect;
    try expect(parse(&text, &r));
    try expect(r.interactive and r.opt_out and !r.attested);
    try expect(eq(mem.sliceTo(&r.questions[a.CONFIRM], 0), "Ready to install?"));
    try expect(eq(mem.sliceTo(&r.endpoint, 0), endpoint));
    try expect(eq(mem.span(r.proof), "@github-v1 fixture"));
    try expect(token(&r.project) and valid_skin(&r.skin));
    try expect(!native_asset(&r.assets[0]));
    try expect(!accepts(app ++ confirm ++ "question invalid Unknown?\n" ++ row));
    try expect(!accepts(app ++ confirm ++ report ++ row));
    try expect(!accepts(app ++ confirm ++ confirm ++ row));
    try expect(!accepts(app ++ confirm ++ telemetry ++ telemetry ++ row));
    try expect(!accepts(app ++ confirm ++ "telemetry opt-in " ++ endpoint ++ " secret\n" ++ row));
}

test "native assets require a matching publisher and unambiguous top-level member" {
    const app = "App 1 1\n";
    const msi = "windows amd64 base default msi 2 " ++ sample_sha ++ " https://e/setup.msi\n";
    const pin = "publisher sha256 " ++ sample_sha ++ "\n";
    const dmg = "macos arm64 base default dmg 3 " ++ sample_sha ++ " https://e/setup.dmg\n";
    const team = "publisher team AB12CD34EF ";
    const expect = std.testing.expect;
    try expect(accepts(app ++ msi ++ pin ++ dmg ++ team ++ "Example Setup.app\n"));
    try expect(accepts(app ++ dmg ++ team ++ "Setup.pkg\n"));
    try expect(!accepts(app ++ msi));
    try expect(!accepts(app ++ msi ++ team ++ "Setup.app\n"));
    try expect(!accepts(app ++ dmg ++ pin));
    try expect(!accepts(app ++ dmg ++ team ++ "../Setup.app\n"));
    try expect(!accepts(app ++ dmg ++ team ++ "Inner/Setup.pkg\n"));
    try expect(!accepts(app ++ dmg ++ team ++ "Setup.exe\n"));
}

test "installation policy is bounded and components require a compatible base" {
    const app = "Example 1 39\n";
    const policy = "destination xdg example EXAMPLE_HOME\nmanifest .owned\nlauncher example\n";
    const glibc = "linux amd64 base default glibc>=2.17 txz 1 " ++ sample_sha ++ " https://e/a\n";
    const musl = "linux amd64 base default musl tgz 1 " ++ sample_sha ++ " https://e/b\n";
    const component = "component python " ++ glibc;
    const expect = std.testing.expect;
    try expect(accepts(app ++ policy ++ glibc ++ musl ++ component));
    try expect(!accepts(app ++ row ++ policy));
    try expect(!accepts(app ++ policy ++ policy ++ row));
    try expect(!accepts(app ++ component));
    try expect(!accepts(app ++ musl ++ component));
    try expect(!accepts(app ++ glibc ++ component ++ component));
    try expect(!accepts(app ++ glibc ++ row));
    try expect(!accepts(app ++ "linux amd64 base default glibc>=2. txz 1 " ++ sample_sha ++ " https://e/a\n"));
    try expect(!accepts(app ++ "macos arm64 base default musl zip 1 " ++ sample_sha ++ " https://e/a\n"));
    try expect(!accepts(app ++ "linux amd64 base with-python zip 1 " ++ sample_sha ++ " https://e/a\n"));
    inline for (.{ "destination xdg ..", "destination xdg app PATH", "destination xdg /etc", "launcher a/b", "launcher .", "manifest ../m", "manifest .install-receipt" }) |bad|
        try expect(!accepts(app ++ bad ++ "\n" ++ row));
}

test "macOS minimum belongs to the whole variant, including components" {
    const app = "Example 1 39\n";
    const base = "macos arm64 base default macos>=12.3 zip 1 " ++ sample_sha ++ " https://e/a\n";
    const other = "macos arm64 base default macos>=12.4 txz 1 " ++ sample_sha ++ " https://e/b\n";
    try std.testing.expect(accepts(app ++ base ++ "component python " ++ base));
    try std.testing.expect(!accepts(app ++ base ++ other));
    try std.testing.expect(!accepts(app ++ base ++ "component python " ++ other));
    try std.testing.expect(!accepts(app ++ "linux arm64 base default macos>=12.3 zip 1 " ++ sample_sha ++ " https://e/a\n"));
    try std.testing.expect(!accepts(app ++ "macos arm64 base default macos>=12 zip 1 " ++ sample_sha ++ " https://e/a\n"));
}

test "Windows minimum applies to portable and native rows and their components" {
    const app = "Example 1 39\n";
    const base = "windows amd64 base default windows>=10.0.19045 ";
    const suffix = " 1 " ++ sample_sha ++ " https://e/a\n";
    const zip = base ++ "zip" ++ suffix;
    try std.testing.expect(accepts(app ++ zip ++ "component tools " ++ zip));
    inline for (.{ "msi", "exe" }) |fmt| {
        try std.testing.expect(accepts(app ++ base ++ fmt ++ suffix ++ "publisher sha256 " ++ sample_sha ++ "\n"));
    }
    try std.testing.expect(!accepts(app ++ zip ++ "windows amd64 base default windows>=10.0.22000 txz" ++ suffix));
    try std.testing.expect(!accepts(app ++ "macos amd64 base default windows>=10.0.19045 zip" ++ suffix));
    try std.testing.expect(!accepts(app ++ "windows amd64 base default windows>=10.0 zip" ++ suffix));
}
