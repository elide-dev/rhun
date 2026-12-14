const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const cdn = @import("cdn.zig");
const options = @import("options");
const Str = [*c]const u8;
const die = a.die;
const eq = c.eq;
var envelope: a.Envelope = std.mem.zeroes(a.Envelope);
var release: a.Release = std.mem.zeroes(a.Release);
var raw: [a.SLOT]u8 = @splat(0);
extern fn rhun_template(bool, *usize) [*]const u8;
extern fn os_spawn(*c_int, [*]const Str, [*]const Str) c_int;
extern var environ: [*]const Str;

pub fn allocate(size: usize) []u8 {
    const p: [*]u8 = @ptrCast(c.malloc(size) orelse die("out of memory"));
    return p[0..size];
}
fn readfile(name: Str, buffer: []u8) []u8 {
    const file = if (name != null) c.fopen(name, "rb") else c.stdin();
    if (file == null) die("cannot open input");
    defer if (name != null) {
        _ = c.fclose(file);
    };
    const n = c.fread(buffer.ptr, 1, buffer.len, file);
    if (n == 0 or c.fgetc(file) != -1 or c.ferror(file) != 0) die("empty, unreadable or oversized input");
    return buffer[0..n];
}
pub fn writeNew(path: Str, data: []const u8, mode: c_uint) bool {
    const fd = os.os_create_exclusive(path, mode);
    if (fd < 0) return false;
    var left = data;
    while (left.len > 0) {
        const n = c.write(fd, left.ptr, left.len);
        if (n < 0 and os.os_errno() == os.EINTR) continue;
        if (n <= 0) break;
        left = left[@intCast(n)..];
    }
    if (c.close(fd) == 0 and left.len == 0) return true;
    _ = c.unlink(path);
    return false;
}
fn save(path: Str, bytes: []const u8, mode: c_uint) void {
    if (!writeNew(path, bytes, mode)) die("cannot create output (already exists?)");
}
fn template(sign: bool) []const u8 {
    var n: usize = undefined;
    const p = rhun_template(sign, &n);
    return p[0..n];
}
fn personalize(cfg: *a.Config, sign: bool) []u8 {
    const base = template(sign);
    cfg.length = base.len;
    const out = allocate(base.len);
    @memcpy(out, base);
    var offset: usize = 0;
    var patches: usize = 0;
    while (std.mem.findPos(u8, base, offset, a.STAMP ++ "\x00")) |i| {
        if (base.len - i < @sizeOf(a.Config)) die("truncated key slot");
        offset = i + @sizeOf(a.Config);
        @memcpy(out[i..offset], std.mem.asBytes(cfg));
        patches += 1;
    }
    if (patches != 2) die("expected one key slot per architecture");
    return out;
}
pub fn spawn(argv: [*]const Str, env: ?[*]const Str) c_int {
    var pid: c_int = undefined;
    if (os_spawn(&pid, argv, env orelse environ) != 0) return 1;
    while (true) {
        var status: c_int = undefined;
        var sig: c_int = undefined;
        const result = os.os_wait(pid, false, &status, &sig);
        if (result == pid) return if (sig == 0) status else 128 + sig;
        if (result >= 0 or os.os_errno() != os.EINTR) return 1;
    }
}
// Only a complete verified image reaches disk. Reuse consumed argv slots to
// forward the original arguments directly, including whitespace and quotes.
fn runVerified(data: []const u8, args: [*c][*c]u8) c_int {
    var base: Str = c.getenv("TMPDIR");
    if (c.span(base).len == 0) base = if (c.isWindows()) c.getenv("TEMP") else "/tmp";
    var dir: [1024]u8 = undefined;
    var path: [1100]u8 = undefined;
    const n = c.snprintf(&dir, dir.len, "%s/rhun-run-XXXXXX", if (base == null) @as(Str, "") else base);
    if (c.span(base).len == 0 or (base[0] != '/' and !(c.isWindows() and base[1] == ':')) or n < 0 or n >= dir.len or c.mkdtemp(&dir) == null)
        die("cannot create a private launcher directory");
    _ = c.snprintf(&path, path.len, "%s/install.exe", &dir);
    var status: c_int = 1;
    var clean = true;
    if (writeNew(&path, data, 0o700)) {
        var start = args - 1;
        start[0] = &path;
        if (!c.isWindows()) {
            start -= 1;
            start[0] = @constCast("/bin/sh");
        }
        _ = c.fflush(null);
        status = spawn(@ptrCast(start), null);
        clean = c.unlink(&path) == 0;
    } else _ = c.fputs("rhun: could not save verified installer\n", c.stderr());
    if (c.rmdir(&dir) != 0 or !clean) {
        _ = c.fprintf(c.stderr(), "rhun: temporary launcher cleanup failed in %s\n", &dir);
        if (status == 0) status = 1;
    }
    return status;
}
fn config() a.Config {
    var cfg = std.mem.zeroes(a.Config);
    @memcpy(cfg.stamp[0..a.STAMP.len], a.STAMP);
    return cfg;
}
// Bootstrap accepts only this builder's stage. A publisher identity must
// still be authenticated separately with --verify and an independent key.
fn checkInstaller(data: []const u8) void {
    var cfg = config();
    var image = personalize(&cfg, false);
    if (!std.mem.startsWith(u8, data, image)) {
        const base = template(true);
        if (data.len < base.len) die("invalid installer size");
        const pos = std.mem.find(u8, base, a.STAMP ++ "\x00") orelse die("missing key slot");
        if (base.len - pos < @sizeOf(a.Config)) die("missing key slot");
        const candidate = std.mem.bytesAsValue(a.Config, data[pos..][0..@sizeOf(a.Config)]);
        a.public_key(&cfg, &candidate.key, candidate.key.len);
        c.free(image.ptr);
        image = personalize(&cfg, true);
        if (!std.mem.startsWith(u8, data, image)) die("installer differs from this builder's stage");
    }
    c.free(image.ptr);
    a.inspect(data.ptr, data.len, &cfg, &release);
}
const usage =
    \\Rhun  |  Build and verify standalone installers
    \\
    \\  rhun.exe RELEASE.rhun OUTPUT.exe           Unsigned development build
    \\  rhun.exe --prepare PUBLIC.gpg RELEASE.rhun elide.run
    \\  rhun.exe --seal PUBLIC.gpg elide.run elide.run.sig OUTPUT.exe
    \\  rhun.exe --verify PUBLIC.gpg INSTALLER.exe
    \\
++ (if (options.with_macos)
    \\  rhun.exe --macos PUBLIC.gpg INSTALLER.exe OUTPUT --id BUNDLE_ID
    \\    --identity NAME --notary-profile PROFILE   Sign and notarize a CLI, .app or .dmg
    \\    --ad-hoc                                  Local tests only
    \\  rhun.exe --macos PUBLIC.gpg INSTALLER.exe FILE --unsigned   For later signing
    \\
else
    "") ++
    \\  rhun.exe --run-stdin PUBLIC.gpg -- [OPTIONS] < INSTALLER.exe
    \\  rhun.exe --cdn BASE_URL PREFIX RELEASE.rhun NEW.rhun
    \\  rhun.exe --bootstrap BASE_URL PREFIX INSTALLER.exe NEW_DIR
    \\Use - for an empty CDN prefix. Run --cdn before signing.
    \\
    \\Use a trusted copy of the matching builder and public key.
    \\Sign elide.run between --prepare and --seal with GnuPG RSA/SHA-256.
    \\MSI, EXE, PKG and DMG releases require a signed descriptor and a publisher pin.
    \\The generated installer supports --help, --plan and --verify-only.
;
export fn main(argc: c_int, argv: [*c][*c]u8) c_int {
    const args = argv[0..@intCast(argc)];
    if (argc == 2 and (eq(args[1], "--help") or eq(args[1], "-h"))) {
        _ = c.puts(usage);
        return 0;
    }
    if (argc == 6 and eq(args[1], "--cdn")) {
        cdn.rewrite(args[2], args[3], readfile(args[4], raw[0 .. raw.len - 1]), args[5]);
        return 0;
    }
    if (argc == 6 and eq(args[1], "--bootstrap")) {
        const data = readfile(args[4], allocate(a.MAX_IMAGE));
        defer c.free(data.ptr);
        checkInstaller(data);
        cdn.bootstrap(args[2], args[3], data, args[5]);
        return 0;
    }
    const prep = argc == 5 and eq(args[1], "--prepare");
    const seal = argc == 6 and eq(args[1], "--seal");
    const verify = argc == 4 and eq(args[1], "--verify");
    const stream = argc >= 4 and eq(args[1], "--run-stdin") and eq(args[3], "--");
    const mac = argc >= 6 and eq(args[1], "--macos");
    if (mac and !options.with_macos) die("this builder lacks the macOS template (use the release builder)");
    const sign = prep or seal or verify or stream or mac;
    if (!sign and (argc != 3 or args[1][0] == '-')) die("usage: rhun.exe RELEASE OUTPUT.exe\n  See --help for signed installers.");
    var cfg = config();
    if (sign) {
        var packet: [560]u8 = undefined;
        const f = c.fopen(args[2], "rb") orelse die("cannot open public key");
        const n = c.fread(&packet, 1, packet.len, f);
        _ = c.fclose(f);
        a.public_key(&cfg, &packet, n);
    }
    const image = personalize(&cfg, sign);
    defer c.free(image.ptr);
    const output = args[args.len - 1];
    if (verify or stream or mac) {
        const data = readfile(if (stream) null else args[3], allocate(a.MAX_IMAGE));
        defer c.free(data.ptr);
        if (!std.mem.startsWith(u8, data, image)) die("installer differs from trusted stage or key");
        a.inspect(data.ptr, data.len, &cfg, &release);
        if (options.with_macos and mac) return @import("apple.zig").build(args, &cfg, data, &release);
        if (stream) return runVerified(data, argv + 4);
        _ = c.puts("Verified stage and OpenPGP signature");
        return 0;
    }
    if (seal) {
        envelope.n = readfile(args[3], envelope.run[0 .. a.SLOT - 1]).len;
        envelope.s = readfile(args[4], &envelope.sig).len;
    } else {
        const data = readfile(args[if (prep) @as(usize, 3) else 1], raw[0 .. raw.len - 1]);
        a.prepare(image.ptr, &cfg, &envelope, data.ptr, data.len);
        if (prep) {
            if (std.mem.findScalar(u8, data, 0) != null) die("invalid release descriptor");
            a.parse_checked(&raw, &release);
            save(output, envelope.run[0..envelope.n], 0o600);
            return 0;
        }
    }
    a.validate(image.ptr, &cfg, &envelope, &release);
    var n: usize = undefined;
    const out = a.package(image.ptr, &cfg, &envelope, &n);
    defer c.free(out);
    save(output, out[0..n], 0o700);
    _ = c.printf("%s %s | %u distributions | %s | %s\n", &release.name, &release.version, release.count, if (seal) @as(Str, "signed") else @as(Str, "unsigned"), output);
    return 0;
}
