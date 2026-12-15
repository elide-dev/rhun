const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const cdn = @import("cdn.zig");
const seal_format = @import("seal.zig");
const trust = @import("trust.zig");
const options = @import("options");
const Str = [*c]const u8;
const die = a.die;
const eq = c.eq;
var envelope: a.Envelope = std.mem.zeroes(a.Envelope);
var release: a.Release = std.mem.zeroes(a.Release);
var raw: [a.SLOT]u8 = @splat(0);
extern fn rhun_template(bool, *usize) [*]const u8;
extern fn os_spawn(*c_int, [*]const Str, [*]const Str) c_int;
extern fn rhun_memfd() c_int;
extern fn rhun_seal_fd(c_int, [*]const u8, usize) bool;
extern fn rhun_spawn_group(*c_int, [*]const Str, [*]const Str) bool;
extern fn os_handle(c_int, *const fn (c_int) callconv(.c) void) void;
extern var environ: [*]const Str;

pub fn allocate(size: usize) []u8 {
    const p: [*]u8 = @ptrCast(c.malloc(size) orelse die("out of memory"));
    return p[0..size];
}
fn readfile(name: Str, buffer: []u8) []u8 {
    return readBounded(name, buffer, "oversized input");
}
fn readDescriptor(name: Str) []u8 {
    return readBounded(name, raw[0..seal_format.max_descriptor], seal_format.descriptor_limit);
}
fn readBounded(name: Str, buffer: []u8, overflow: Str) []u8 {
    const file = if (name != null) c.fopen(name, "rb") else c.stdin();
    if (file == null) die("cannot open input");
    defer if (name != null) {
        _ = c.fclose(file);
    };
    const n = c.fread(buffer.ptr, 1, buffer.len, file);
    if (c.fgetc(file) != -1) die(overflow);
    if (n == 0 or c.ferror(file) != 0) die("empty or unreadable input");
    return buffer[0..n];
}
pub fn writeNew(path: Str, data: []const u8, mode: c_uint) bool {
    const fd = os.os_create_exclusive(path, mode);
    if (fd < 0) return false;
    const complete = writeAll(fd, data);
    if (c.close(fd) == 0 and complete) return true;
    _ = c.unlink(path);
    return false;
}
fn writeAll(fd: c_int, data: []const u8) bool {
    var left = data;
    while (left.len > 0) {
        const n = c.write(fd, left.ptr, left.len);
        if (n < 0 and os.os_errno() == os.EINTR) continue;
        if (n <= 0) break;
        left = left[@intCast(n)..];
    }
    return left.len == 0;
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
    for (trust.offsets(base)) |offset| @memcpy(out[offset..][0..@sizeOf(a.Config)], std.mem.asBytes(cfg));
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
var cancellation = std.atomic.Value(c_int).init(0);
fn interrupt(sig: c_int) callconv(.c) void {
    cancellation.store(sig, .monotonic);
}

// Reuse consumed argv slots. The user arguments cross no shell parser.
fn launch(path: [*c]u8, args: [*c][*c]u8) c_int {
    var start = args - 1;
    start[0] = path;
    if (!c.isWindows()) {
        start -= 1;
        start[0] = @constCast("/bin/sh");
    }
    const argv: [*]const Str = @ptrCast(start);
    _ = c.fflush(null);
    const signal = cancellation.load(.monotonic);
    if (signal != 0) return 128 + signal;
    var pid: c_int = undefined;
    const group = !c.isWindows() and c.isatty(0) == 0;
    if (group) {
        if (!rhun_spawn_group(&pid, argv, environ)) return 1;
    } else if (os_spawn(&pid, argv, environ) != 0) return 1;
    var forwarded = false;
    while (true) {
        const stopped = cancellation.load(.monotonic);
        if (stopped != 0 and group and !forwarded) {
            _ = os.kill(-pid, stopped);
            forwarded = true;
        }
        var status: c_int = undefined;
        var sig: c_int = undefined;
        const result = os.os_wait(pid, true, &status, &sig);
        if (result == pid) {
            if (stopped != 0) return 128 + stopped;
            return if (sig == 0) status else 128 + sig;
        }
        if (result < 0 and os.os_errno() != os.EINTR) return 1;
        _ = c.usleep(10000);
    }
}

// Only launch the authenticated snapshot. Neither the shell nor the
// installer will ever reopen the caller's original pathname.
fn runVerified(data: []const u8, args: [*c][*c]u8) c_int {
    const signals = os.signals();
    os_handle(signals.interrupt, interrupt);
    os_handle(signals.hup, interrupt);
    os_handle(signals.term, interrupt);
    var path: [1100]u8 = undefined;
    const fd = rhun_memfd();
    if (fd >= 0) {
        defer _ = c.close(fd);
        if (!writeAll(fd, data) or !rhun_seal_fd(fd, data.ptr, data.len)) die("cannot seal verified installer");
        _ = c.snprintf(&path, path.len, "/proc/self/fd/%d", fd);
        return launch(&path, args);
    }
    var base: Str = c.getenv("TMPDIR");
    if (c.span(base).len == 0) base = if (c.isWindows()) c.getenv("TEMP") else "/tmp";
    const tmp = c.span(base);
    const drive = c.isWindows() and tmp.len >= 3 and std.ascii.isAlphabetic(tmp[0]) and
        tmp[1] == ':' and (tmp[2] == '/' or tmp[2] == '\\');
    if (!drive and !std.mem.startsWith(u8, tmp, "/")) die("expected an absolute temporary directory");
    var dir: [1024]u8 = undefined;
    const n = c.snprintf(&dir, dir.len, "%s/rhun-run-XXXXXX", base);
    if (n < 0 or n >= dir.len or c.mkdtemp(&dir) == null)
        die("cannot create a private launcher directory");
    _ = c.snprintf(&path, path.len, "%s/install.exe", &dir);
    var status: c_int = 1;
    var clean = true;
    if (writeNew(&path, data, if (c.isWindows()) 0o700 else 0o500)) {
        status = launch(&path, args);
        clean = c.unlink(&path) == 0;
    } else _ = c.fputs("rhun: could not save verified installer\n", c.stderr());
    if (c.rmdir(&dir) != 0 or !clean) {
        _ = c.fprintf(c.stderr(), "rhun: temporary launcher cleanup failed in %s\n", &dir);
        if (status == 0) status = 1;
    }
    return status;
}
// Bootstrap accepts only this builder's stage. A publisher identity must
// still be authenticated separately with --verify and an independent key.
fn checkInstaller(data: []const u8) void {
    var cfg = trust.emptyConfig();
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
    \\  rhun.exe --stage-manifest
    \\  rhun.exe --verify PUBLIC.gpg INSTALLER.exe [POLICY] [--json]
    \\
++ (if (options.with_macos)
    \\  rhun.exe --macos PUBLIC.gpg INSTALLER.exe OUTPUT --id BUNDLE_ID
    \\    --identity NAME --notary-profile PROFILE   Sign and notarize a CLI, .app or .dmg
    \\    --ad-hoc                                  Local tests only
    \\  rhun.exe --macos PUBLIC.gpg INSTALLER.exe FILE --unsigned   For later signing
    \\
else
    "") ++
    \\  rhun.exe --run PUBLIC.gpg INSTALLER.exe [POLICY] -- [OPTIONS]
    \\  rhun.exe --run-stdin PUBLIC.gpg [POLICY] -- [OPTIONS] < INSTALLER.exe
    \\  POLICY: --trusted-stages 0.7,0.8,0.9,current or --min-stage 0.8
    \\  The default trusts only the builder's exact embedded stage.
    \\  Add --current-policy before -- to use this builder's installer with --strict-ci.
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
    if (argc == 2 and eq(args[1], "--stage-manifest")) {
        trust.manifest(template(true));
        return 0;
    }
    if (argc == 6 and eq(args[1], "--cdn")) {
        cdn.rewrite(args[2], args[3], readDescriptor(args[4]), args[5]);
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
    const verify = argc >= 4 and eq(args[1], "--verify");
    const stream = argc >= 4 and eq(args[1], "--run-stdin");
    const run = stream or (argc >= 5 and eq(args[1], "--run"));
    const mac = argc >= 6 and eq(args[1], "--macos");
    if (mac and !options.with_macos) die("this builder lacks the macOS template (use the release builder)");
    const sign = prep or seal or verify or run or mac;
    if (!sign and (argc != 3 or args[1][0] == '-')) die("usage: rhun.exe RELEASE OUTPUT.exe\n  See --help for signed installers.");
    var cfg = trust.emptyConfig();
    if (sign) {
        var packet: [560]u8 = undefined;
        const f = c.fopen(args[2], "rb") orelse die("cannot open public key");
        const n = c.fread(&packet, 1, packet.len, f);
        _ = c.fclose(f);
        a.public_key(&cfg, &packet, n);
    }
    if (verify or run) {
        const start: usize = if (stream) 3 else 4;
        const end = if (run) for (args[start..], start..) |arg, index| {
            if (eq(arg, "--")) break index;
        } else die("use -- before installer options") else args.len;
        const data = readfile(if (stream) null else args[3], allocate(a.MAX_IMAGE));
        defer c.free(data.ptr);
        if (trust.verify(template(true), data, &cfg, &release, args[start..end], if (run) args[end + 1 ..] else null))
            return @import("stage.zig").runVerified(&release, args[end..]);
        return if (run) runVerified(data, argv + end + 1) else 0;
    }
    const image = personalize(&cfg, sign);
    defer c.free(image.ptr);
    const output = args[args.len - 1];
    if (mac) {
        const data = readfile(args[3], allocate(a.MAX_IMAGE));
        defer c.free(data.ptr);
        if (!std.mem.startsWith(u8, data, image)) die("installer differs from trusted stage or key");
        a.inspect(data.ptr, data.len, &cfg, &release);
        if (options.with_macos) return @import("apple.zig").build(args, &cfg, data, &release);
        unreachable;
    }
    if (seal) {
        envelope.n = readBounded(args[3], envelope.run[0 .. a.SLOT - 1], std.fmt.comptimePrint("prepared descriptor exceeds {d} bytes", .{a.SLOT - 1})).len;
        envelope.s = readfile(args[4], &envelope.sig).len;
    } else {
        const data = readDescriptor(args[if (prep) @as(usize, 3) else 1]);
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
