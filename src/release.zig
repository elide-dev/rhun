// Parsing policy for the public, signed descriptor. Fields are delimited
// before conversion. A value too long for the ABI may never become two fields.
const std = @import("std");
const a = @import("abi.zig");
const places = @import("places.zig");
const archivePath = @import("path.zig").archivePath;
const manifest = @import("manifest.zig");
const hostlibc = @import("hostlibc.zig");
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

// libc glibc MAJOR.MINOR | libc musl, directly after a Linux ZIP row.
fn libc(asset: *a.Asset, line: Bytes) bool {
    if (asset.libc[0] != 0 or native(asset) or !eq(mem.sliceTo(&asset.os, 0), "linux")) return false;
    var fields = mem.tokenizeAny(u8, line, " \t");
    const kind = fields.next() orelse return false;
    if (eq(kind, "glibc")) {
        asset.glibc = hostlibc.parseVersion(fields.next() orelse return false) orelse return false;
    } else if (!eq(kind, "musl")) return false;
    return copy(&asset.libc, kind) and fields.next() == null;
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

// destination home|data NAME [ENVIRONMENT_VARIABLE]
fn destination(r: *a.Release, line: Bytes) bool {
    var fields = mem.tokenizeAny(u8, line, " \t");
    const scope = fields.next() orelse return false;
    const name = fields.next() orelse return false;
    r.dest_scope = @intFromEnum(if (eq(scope, "home")) places.Scope.home else if (eq(scope, "data")) places.Scope.data else return false);
    if (!identifier(name) or !archivePath(name) or !copy(&r.dest_name, name)) return false;
    if (fields.next()) |env| {
        if (!places.envName(env) or !copy(&r.dest_env, env)) return false;
    }
    return fields.next() == null;
}

fn distribution(r: *a.Release, line: Bytes) bool {
    if (r.count == r.assets.len) return false;
    const asset = &r.assets[r.count];
    var fields = mem.tokenizeAny(u8, line, " \t");
    const os = fields.next() orelse return false;
    const arch = fields.next() orelse return false;
    const cpu = fields.next() orelse return false;
    const flavor = fields.next() orelse return false;
    const format = fields.next() orelse return false;
    const size = decimal(u32, fields.next() orelse return false) orelse return false;
    const sha = fields.next() orelse return false;
    const url = fields.next() orelse return false;
    if (fields.next() != null or !oneOf(os, &.{ "linux", "macos", "windows" }) or
        !oneOf(arch, &.{ "amd64", "arm64" }) or
        !(eq(cpu, "base") or (eq(cpu, "avx2") and eq(arch, "amd64"))) or
        !identifier(flavor) or @import("cli.zig").lookup(flavor) != null or size == 0 or size == std.math.maxInt(u32) or
        !digest(sha) or !mem.startsWith(u8, url, "https://") or url.len <= 8 or
        mem.findScalar(u8, "/?#:", url[8]) != null or mem.findAny(u8, url, "@\\") != null) return false;
    for (url) |c| if (c < 33 or c > 126) return false;
    if (!copy(&asset.os, os) or !copy(&asset.arch, arch) or !copy(&asset.cpu, cpu) or
        !copy(&asset.flavor, flavor) or !copy(&asset.format, format) or
        !copy(&asset.sha, sha) or !copy(&asset.url, url)) return false;
    asset.size = size;
    if (!oneOf(format, &.{ "zip", "store" }) and !native(asset)) return false;

    // Bandwidth and CPU may select variants, never the installation method.
    for (r.assets[0..r.count]) |*other| {
        if (!eq(mem.sliceTo(&other.os, 0), os) or !eq(mem.sliceTo(&other.arch, 0), arch) or
            !eq(mem.sliceTo(&other.flavor, 0), flavor)) continue;
        if (eq(mem.sliceTo(&other.format, 0), format)) {
            if (eq(mem.sliceTo(&other.cpu, 0), cpu)) return false;
        } else if (native(asset) or native(other)) return false;
    }
    r.count += 1;
    return true;
}

/// Named after the guided-install receipt so a product-neutral install has
/// no product-specific files.
pub const default_manifest = ".install-manifest";

const Lines = struct {
    rest: []u8,

    // Keep the proof borrowed from the descriptor and NUL-terminated for
    // verify_provenance, including when it was followed by blank lines.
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

fn descriptor(data: []u8, r: *a.Release) bool {
    @memset(mem.asBytes(r), 0);
    var lines = Lines{ .rest = data };
    if (!branding(r, lines.next() orelse return false)) return false;
    while (lines.next()) |line| {
        if (r.proof != null) return false;
        if (eq(line, "interactive on")) {
            if (r.interactive or r.count != 0) return false;
            r.interactive = true;
        } else if (mem.startsWith(u8, line, "telemetry ")) {
            if (r.count != 0 or r.endpoint[0] != 0 or !reporting(r, line["telemetry ".len..])) return false;
        } else if (mem.startsWith(u8, line, "destination ")) {
            if (r.count != 0 or r.dest_scope != 0 or !destination(r, line["destination ".len..])) return false;
        } else if (eq(line, "path on")) {
            if (r.count != 0 or r.path_default) return false;
            r.path_default = true;
        } else if (eq(line, "upgrade") or mem.startsWith(u8, line, "upgrade ")) {
            const name = mem.trim(u8, line["upgrade".len..], " \t");
            if (r.count != 0 or r.upgrade or !manifest.validName(if (name.len == 0) default_manifest else name) or
                !copy(&r.manifest, if (name.len == 0) default_manifest else name)) return false;
            r.upgrade = true;
        } else if (mem.startsWith(u8, line, "question ")) {
            if (!question(r, line["question ".len..])) return false;
        } else if (mem.startsWith(u8, line, "libc ")) {
            if (r.count == 0 or !libc(&r.assets[r.count - 1], line["libc ".len..])) return false;
        } else if (mem.startsWith(u8, line, "contents ")) {
            if (r.count == 0 or !contents(&r.assets[r.count - 1], line["contents ".len..])) return false;
        } else if (mem.startsWith(u8, line, "@github-v1 ")) {
            r.proof = line.ptr;
        } else {
            if (!distribution(r, line)) return false;
            const asset = &r.assets[r.count - 1];
            if (native(asset) and !publisher(asset, lines.next() orelse return false)) return false;
        }
    }
    if (r.questions[a.REPORT][0] != 0 and r.endpoint[0] == 0) return false;
    if (r.interactive and r.questions[a.CONFIRM][0] == 0) return false;
    return r.count != 0;
}

export fn parse(data: [*c]u8, r: [*c]a.Release) bool {
    if (data == null or r == null) return false;
    for (0..a.SLOT) |n| {
        if (data[n] == 0) return descriptor(data[0..n], r);
    }
    return false;
}

const sample_sha = "a" ** 64;
const row = "linux amd64 base default zip 1 " ++ sample_sha ++ " https://example.org/tool.zip\n";

fn accepts(bytes: Bytes) bool {
    var r: a.Release = undefined;
    var data: [a.SLOT]u8 = undefined;
    @memcpy(data[0..bytes.len], bytes);
    if (bytes.len < data.len) data[bytes.len] = 0;
    return parse(&data, &r);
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

test "a default destination is one portable component with an optional override" {
    const expect = std.testing.expect;
    var text = ("App 1 1\ndestination data elide ELIDE_HOME\n" ++ row ++ "\x00").*;
    var r: a.Release = undefined;
    try expect(parse(&text, &r));
    try expect(r.dest_scope == @intFromEnum(places.Scope.data));
    try expect(eq(mem.sliceTo(&r.dest_name, 0), "elide") and eq(mem.sliceTo(&r.dest_env, 0), "ELIDE_HOME"));
    try expect(accepts("App 1 1\ndestination home .elide\n" ++ row));
    try expect(accepts("App 1 1\r\ndestination  data\tel-ide_1.x\r\n" ++ row));
    inline for ([_]Bytes{
        "destination data\n",                     "destination prefix elide\n",
        "destination data ../elide\n",            "destination data a/b\n",
        "destination data ..\n",                  "destination data con\n",
        "destination data elide.\n",              "destination data elide elide_home\n",
        "destination data elide HOME X\n",        "destination data elide\ndestination home x\n",
        "destination data " ++ "x" ** 64 ++ "\n", "destination data e\x1bl\n",
    }) |bad| try expect(!accepts("App 1 1\n" ++ bad ++ row));
    try expect(!accepts("App 1 1\n" ++ row ++ "destination data elide\n"));
    // Existing descriptors keep a zero scope and the versioned home default.
    var plain = ("App 1 1\n" ++ row ++ "\x00").*;
    try expect(parse(&plain, &r) and r.dest_scope == 0 and r.dest_env[0] == 0);
}

test "default PATH integration is a single signed switch" {
    const expect = std.testing.expect;
    var text = ("App 1 1\npath on\n" ++ row ++ "\x00").*;
    var r: a.Release = undefined;
    try expect(parse(&text, &r) and r.path_default);
    var plain = ("App 1 1\n" ++ row ++ "\x00").*;
    try expect(parse(&plain, &r) and !r.path_default);
    for ([_]Bytes{ "path on\npath on\n", "path off\n", "path\n", "path on x\n" }) |bad| {
        var buf: [512]u8 = undefined;
        try expect(!accepts(try std.fmt.bufPrint(&buf, "App 1 1\n{s}" ++ row, .{bad})));
    }
    try expect(!accepts("App 1 1\n" ++ row ++ "path on\n"));
}

test "libc requirements follow a Linux ZIP row once" {
    const expect = std.testing.expect;
    const musl = "linux amd64 base musl zip 1 " ++ sample_sha ++ " https://example.org/musl.zip\n";
    var text = ("App 1 1\n" ++ row ++ "libc glibc 2.17\ncontents 1 1 bin\n" ++ musl ++ "libc musl\n\x00").*;
    var r: a.Release = undefined;
    try expect(parse(&text, &r));
    try expect(eq(mem.sliceTo(&r.assets[0].libc, 0), "glibc") and r.assets[0].glibc == 2 << 16 | 17);
    try expect(eq(mem.sliceTo(&r.assets[1].libc, 0), "musl") and r.assets[1].glibc == 0);
    var plain = ("App 1 1\n" ++ row ++ "\x00").*;
    try expect(parse(&plain, &r) and r.assets[0].libc[0] == 0);
    const mac = "macos arm64 base default zip 1 " ++ sample_sha ++ " https://e/m.zip\n";
    inline for ([_]Bytes{
        row ++ "libc glibc\n",  row ++ "libc glibc 2\n",         row ++ "libc musl 1.2\n",
        row ++ "libc uclibc\n", row ++ "libc musl\nlibc musl\n", mac ++ "libc musl\n",
        "libc musl\n" ++ row,   row ++ "libc glibc 2.17 x\n",
    }) |bad| try expect(!accepts("App 1 1\n" ++ bad));
}

test "upgrades are opt-in and name one manifest file" {
    const expect = std.testing.expect;
    var text = ("App 1 1\nupgrade\n" ++ row ++ "\x00").*;
    var r: a.Release = undefined;
    try expect(parse(&text, &r) and r.upgrade and eq(mem.sliceTo(&r.manifest, 0), ".install-manifest"));
    var elide = ("App 1 1\nupgrade .elide-manifest\n" ++ row ++ "\x00").*;
    try expect(parse(&elide, &r) and r.upgrade and eq(mem.sliceTo(&r.manifest, 0), ".elide-manifest"));
    var plain = ("App 1 1\n" ++ row ++ "\x00").*;
    try expect(parse(&plain, &r) and !r.upgrade and r.manifest[0] == 0);
    inline for ([_]Bytes{
        "upgrade ../m\n",                "upgrade a/b\n",      "upgrade .install-receipt\n",
        "upgrade a b\n",                 "upgrade\nupgrade\n", "upgrades\n",
        "upgrade " ++ "m" ** 64 ++ "\n",
    }) |bad| try expect(!accepts("App 1 1\n" ++ bad ++ row));
    try expect(!accepts("App 1 1\n" ++ row ++ "upgrade\n"));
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
