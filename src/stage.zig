const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const options = @import("options");
const selection = @import("selection.zig");
const Candidates = selection.Candidates;
const hostlibc = @import("hostlibc.zig");
const places = @import("places.zig");
const upgrade = @import("upgrade.zig");
const Payload = @import("apple.zig").Payload;
const Str = [*c]const u8;
const eq = c.eq;
const die = a.die;

extern const licenses: u8;
extern fn stage_config(*a.Config) void;
extern fn stage_open_self() c_int;
extern fn stage_cores() c_int;
extern fn stage_avx2() bool;
extern fn stage_remove_tree(Str) void;
extern fn stage_open_input(Str) c_int;
extern fn stage_open_payload(Str) c_int;
extern fn stage_fifo(c_int) bool;
extern fn stage_again() bool;
extern fn stage_readable(c_int, c_int) c_int;
extern fn stage_map(c_int, usize, bool) [*c]u8;
extern fn stage_start(c_uint, a.Worker) bool;
extern fn stage_join(c_uint) void;
extern fn stage_hash() *anyopaque;
extern fn mbedtls_sha256_init(*anyopaque) void;
extern fn mbedtls_sha256_starts(*anyopaque, c_int) c_int;
extern fn mbedtls_sha256_update(*anyopaque, [*]const u8, usize) c_int;
extern fn mbedtls_sha256_finish(*anyopaque, [*]u8) c_int;
extern fn mbedtls_sha256_free(*anyopaque) void;
extern fn macos_payload(*usize) ?*const Payload;
extern fn macos_path([*]u8, u32) bool;
extern fn macos_gui(*const a.Release) c_int;
extern fn munmap([*c]u8, usize) c_int;
extern fn ftruncate(c_int, i64) c_int;
extern fn mkdir(Str, c_uint) c_int;
extern fn atexit(*const fn () callconv(.c) void) c_int;
extern fn os_handle(c_int, *const fn (c_int) callconv(.c) void) void;
extern fn os_ignore_pipe() void;

var r = mem.zeroes(a.Release);
export var jobs: c_int = 1;
var cancelled = std.atomic.Value(c_int).init(0);
export fn rhun_interrupted() c_int {
    return cancelled.load(.monotonic);
}
fn interrupt(sig: c_int) callconv(.c) void {
    cancelled.store(sig, .monotonic);
}
fn watchInterrupts() void {
    const sig = os.signals();
    os_handle(sig.interrupt, interrupt);
    os_handle(sig.term, interrupt);
    os_handle(sig.hup, interrupt);
}
fn checkInterrupt() void {
    const sig = rhun_interrupted();
    if (sig != 0) {
        a.ui_finish(false);
        _ = c.fputs("Cancelled.\n", c.stderr());
        c.exit(128 + sig);
    }
}
fn failure(message: Str) noreturn {
    checkInterrupt();
    a.ui_finish(false);
    die(message);
}
export fn parallel(worker: a.Worker, n: c_int) bool {
    if (n < 1 or n > a.MAX_JOBS) return false;
    var i: u32 = 0;
    while (i < n and stage_start(i, worker)) i += 1;
    const ok = i == n;
    while (i != 0) {
        i -= 1;
        stage_join(i);
    }
    return ok;
}

// Only the main thread releases the shared payload, after all workers join.
var tmp: [1024]u8 = @splat(0);
var native_path: [1100]u8 = @splat(0);
var fd: c_int = -1;
var buf: [*c]u8 = null;
var mapped: usize = 0;
fn removeFile(path: Str) bool {
    return c.unlink(path) == 0 or os.os_errno() == os.ENOENT;
}
fn removeNative() bool {
    // A failed detach may leave a live filesystem under tmp. Never recurse.
    var cancel: [1120]u8 = undefined;
    _ = c.snprintf(&cancel, cancel.len, "%s.cancel", &native_path);
    var ok = removeFile(&cancel);
    if (!removeFile(&native_path)) ok = false;
    if (c.rmdir(&tmp) != 0) ok = false;
    if (!ok) _ = c.fprintf(c.stderr(), "Native staging cleanup incomplete in %s\n", &tmp);
    tmp[0] = 0;
    return ok;
}
fn cleanup() callconv(.c) void {
    if (buf != null) _ = munmap(buf, mapped);
    if (fd >= 0) _ = c.close(fd);
    if (tmp[0] != 0) {
        if (native_path[0] != 0) {
            _ = removeNative();
        } else stage_remove_tree(&tmp);
    }
}
fn bundle() bool {
    var path: [4096]u8 = undefined;
    if (!macos_path(&path, path.len)) die("cannot identify installer path");
    return c.strstr(&path, ".app/Contents/MacOS/") != null;
}
fn inspectSelf() void {
    if (options.macos) {
        var n: usize = 0;
        const p = macos_payload(&n) orelse die("missing or invalid signed macOS release");
        if (n != @sizeOf(Payload) or p.size > p.image.len or p.cfg.key[0] == 0 or !mem.startsWith(u8, &p.cfg.stamp, a.STAMP ++ "\x00")) die("missing or invalid signed macOS release");
        a.inspect(&p.image, p.size, &p.cfg, &r);
        return;
    }
    var cfg: a.Config = undefined;
    stage_config(&cfg);
    const self = stage_open_self();
    var info: os.Stat = undefined;
    if (self < 0 or !os.os_fstat(self, &info) or info.size == 0 or info.size > a.MAX_IMAGE) die("cannot read installer for verification");
    defer _ = c.close(self);
    const image = stage_map(self, info.size, false);
    if (image == null) die("cannot map installer");
    defer _ = munmap(image, info.size);
    a.inspect(image, info.size, &cfg, &r);
}
// Poll FIFOs at a bounded interval so a signal between reads cannot strand
// the main thread with a live staging directory.
fn readChunk(src: c_int, fifo: bool, out: []u8) isize {
    while (true) {
        checkInterrupt();
        if (fifo) {
            const ready = stage_readable(src, 100);
            if (ready == 0 or (ready < 0 and os.os_errno() == os.EINTR)) continue;
            if (ready < 0) return -1;
        }
        const n = c.read(src, out.ptr, out.len);
        if (n >= 0 or (os.os_errno() != os.EINTR and !(fifo and stage_again()))) return n;
    }
}
fn readLocal(path: Str, bytes: []u8) void {
    const src = stage_open_input(path);
    if (src < 0) failure("cannot open local archive");
    defer _ = c.close(src);
    const fifo = !c.isWindows() and stage_fifo(src);
    var i: usize = 0;
    while (i < bytes.len) {
        const n = readChunk(src, fifo, bytes[i..@min(i + (1 << 20), bytes.len)]);
        if (n <= 0) failure("wrong archive length or read error");
        i += @intCast(n);
        a.ui_update(i);
    }
    var extra: [1]u8 = undefined;
    if (readChunk(src, fifo, &extra) != 0) failure("wrong archive length or read error");
}
fn verify(asset: *const a.Asset, bytes: []const u8) void {
    a.ui_phase(a.VERIFY, bytes.len);
    const ctx = stage_hash();
    mbedtls_sha256_init(ctx);
    defer mbedtls_sha256_free(ctx);
    if (mbedtls_sha256_starts(ctx, 0) != 0) failure("SHA-256 failed");
    var i: usize = 0;
    while (i < bytes.len) {
        checkInterrupt();
        const n = @min(bytes.len - i, 1 << 20);
        if (mbedtls_sha256_update(ctx, bytes[i..].ptr, n) != 0) failure("SHA-256 failed");
        i += n;
        a.ui_update(i);
    }
    var hash: [32]u8 = undefined;
    if (mbedtls_sha256_finish(ctx, &hash) != 0) failure("SHA-256 failed");
    if (!mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), c.span(&asset.sha))) failure("SHA-256 mismatch");
}
fn handoff(asset: *a.Asset, readonly: bool) c_int {
    if (munmap(buf, mapped) != 0) failure("cannot release payload mapping");
    buf = null;
    if (c.fsync(fd) != 0) failure("cannot flush native payload");
    const closed = c.close(fd);
    fd = -1;
    if (closed != 0) failure("cannot close native payload");
    checkInterrupt();
    a.ui_finish(true);
    _ = c.fputs("SHA-256 verified. Checking native publisher.\n", c.stderr());
    if (!readonly) _ = c.fputs("After verification, use the native installer to finish or cancel.\n", c.stderr());
    const status = a.native_run(asset, &native_path, readonly);
    const clean = removeNative();
    checkInterrupt();
    if (status == 3) {
        _ = c.fputs("Native installation cancelled.\n", c.stderr());
        return 130;
    }
    if (status == 1) failure("native publisher verification failed");
    a.report_phase(a.INSTALL_ERROR);
    if (status == 4 or !clean) failure("cannot complete native installer cleanup");
    if (status < 0) failure("cannot run the system verification helper");
    if (status != 0 and (status != 5 or readonly or !eq(&asset.format, "msi"))) failure("native installer failed");
    if (readonly) {
        _ = c.fputs("Native publisher verified. No installer launched.\n", c.stderr());
    } else {
        _ = c.puts("Native installer handoff finished.");
        if (status == 5) _ = c.puts("Windows Installer reported a restart is required or in progress.");
        a.report_phase(a.SUCCESS);
    }
    return 0;
}
fn absoluteTemp(s: []const u8) bool {
    return places.absolute(s, c.isWindows());
}

const cli = @import("cli.zig");
const Flags = struct {
    mode: cli.Mode = .install,
    allow_reports: bool = false,
    no_reports: bool = false,
    require_sandbox: bool = false,
    allow_native: bool = false,
    json: bool = false,
    yes: bool = false,
    no_path: bool = false,
    explicit_variant: bool = false,
    no_proxy: bool = false,
    variant: Str = "default",
    proxy: Str = null,
    mbps: f64 = 0,
};
fn arguments(args: []const [*c]u8, plan: *a.Plan) Flags {
    var f = Flags{};
    var selected = false;
    const app = &plan.app;
    const skin = c.getenv("RHUN_SKIN");
    if (skin != null and a.valid_skin(skin)) app.skin = skin;
    jobs = std.math.clamp(stage_cores(), 1, 8);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const option: cli.Option = if (eq(arg, "-h")) .help else if (eq(arg, "-y")) .yes else if (c.strncmp(arg, "--", 2) == 0) cli.lookup(c.span(arg + 2)) orelse {
            if (selected) die("unknown option or conflicting variants (see --help)");
            for (r.assets[0..r.count]) |*asset| {
                if (eq(arg + 2, &asset.flavor)) break;
            } else die("unknown option or variant (see --help)");
            f.variant = arg + 2;
            selected = true;
            f.explicit_variant = true;
            continue;
        } else die("unknown option or conflicting variants (see --help)");
        if (option.action()) |mode| {
            if (f.mode != .install) die("choose a single action (see --help)");
            f.mode = mode;
            continue;
        }
        switch (option) {
            .telemetry => f.allow_reports = true,
            .@"no-telemetry" => f.no_reports = true,
            .interactive => plan.interactive = true,
            .yes, .noninteractive => f.yes = true,
            .@"allow-native" => f.allow_native = true,
            .@"require-sandbox" => f.require_sandbox = true,
            .@"require-attestation" => plan.require_attestation = true,
            .plain => app.plain = true,
            .json => f.json = true,
            .@"add-path" => plan.integration.add_path = true,
            .@"no-path" => f.no_path = true,
            .register => plan.integration.reg = true,
            .@"no-proxy" => f.no_proxy = true,
            .skin, .shell, .proxy, .prefix, .archive, .jobs, .mbps => {
                i += 1;
                if (i >= args.len or args[i][0] == 0 or c.strncmp(args[i], "--", 2) == 0 or eq(args[i], "-h"))
                    die("expected a value after option (see --help)");
                const value = args[i];
                for (c.span(value)) |ch| if (std.ascii.isControl(ch)) die("control character in option value");
                switch (option) {
                    .skin => {
                        if (!a.valid_skin(value)) die("expected --skin aurora, ember or tide");
                        app.skin = value;
                    },
                    .shell => plan.integration.shell = value,
                    .proxy => f.proxy = value,
                    .prefix => plan.prefix = value,
                    .archive => plan.archive = value,
                    .jobs => jobs = cli.number(c.span(value)) orelse die("invalid positive number"),
                    .mbps => f.mbps = @floatFromInt(cli.number(c.span(value)) orelse die("invalid positive number")),
                    else => unreachable,
                }
            },
            else => die("unknown option or variant (see --help)"),
        }
    }
    if (jobs < 1 or jobs > a.MAX_JOBS) die("invalid job count (1 to 16)");
    if (f.json and f.mode != .plan) die("--json requires --plan");
    if (plan.interactive and f.mode != .install) die("--interactive is only for installation");
    if (plan.interactive and f.yes) die("--interactive conflicts with -y, --yes and --noninteractive");
    if (plan.integration.add_path and f.no_path) die("--add-path conflicts with --no-path");
    if (plan.require_attestation and (!app.signed_stage or !r.attested)) die("--require-attestation needs a signed installer and verified upstream provenance");
    // Record terminal eligibility before a sandbox closes stdin.
    if (f.mode == .install or f.mode == .plan) a.report_policy(plan, f.allow_reports, f.no_reports);
    // Unattended runs never stop to ask about a failure report either.
    if (f.yes) plan.ask_failure = false;
    if (f.require_sandbox and f.mode != .plan) die("--require-sandbox requires --plan or --dry-run");
    if (f.mode == .plan) {
        plan.sandbox = a.sandbox_plan(f.require_sandbox);
        if (plan.sandbox == null) die("cannot enforce the requested plan sandbox");
    }
    return f;
}

fn anyLibc() bool {
    for (r.assets[0..r.count]) |*asset| if (asset.libc[0] != 0) return true;
    return false;
}

extern fn realpath(Str, [*]u8) ?[*:0]u8;

// Map a system file read-only. Callers unmap with the returned length.
fn mapFile(path: Str, limit: u64) ?[]const u8 {
    const file = stage_open_input(path);
    if (file < 0) return null;
    defer _ = c.close(file);
    var info: os.Stat = undefined;
    if (!os.os_fstat(file, &info) or !info.regular or info.size < 64 or info.size > limit) return null;
    const bytes = stage_map(file, info.size, false);
    return if (bytes == null) null else bytes[0..info.size];
}

// Read the interpreter of /bin/sh, then the version nodes of the libc.so.6
// beside it or in the usual library directories. Never run a host program.
fn detectLibc(plan: *a.Plan) selection.Host {
    var host = selection.Host{};
    var interp: [512]u8 = @splat(0);
    if (mapFile("/bin/sh", 64 << 20)) |sh| {
        defer _ = munmap(@constCast(sh.ptr), sh.len);
        if (hostlibc.interpreter(sh)) |path| {
            if (path.len < interp.len) @memcpy(interp[0..path.len], path);
            host.family = hostlibc.family(path);
        }
    }
    if (host.family == .unknown) {
        const loader: Str = if (c.isAmd64()) "/lib/ld-musl-x86_64.so.1" else "/lib/ld-musl-aarch64.so.1";
        if (c.access(loader, 0) == 0) host.family = .musl;
    }
    if (host.family == .glibc) {
        var real: [4096]u8 = undefined;
        var dirs: [8][]const u8 = undefined;
        var n: usize = 0;
        if (realpath(&interp, &real)) |resolved| {
            const full = mem.span(resolved);
            if (mem.findScalarLast(u8, full, '/')) |i| {
                dirs[n] = full[0..i];
                n += 1;
            }
        }
        const plain = mem.sliceTo(&interp, 0);
        if (mem.findScalarLast(u8, plain, '/')) |i| {
            dirs[n] = plain[0..i];
            n += 1;
        }
        const fixed: []const []const u8 = if (c.isAmd64())
            &.{ "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib64", "/usr/lib64", "/usr/lib", "/lib" }
        else
            &.{ "/lib/aarch64-linux-gnu", "/usr/lib/aarch64-linux-gnu", "/lib64", "/usr/lib64", "/usr/lib", "/lib" };
        for (fixed) |dir| {
            if (n == dirs.len) break;
            dirs[n] = dir;
            n += 1;
        }
        for (dirs[0..n]) |dir| {
            var path: [4200]u8 = undefined;
            const file = std.fmt.bufPrintZ(&path, "{s}/libc.so.6", .{dir}) catch continue;
            const bytes = mapFile(file.ptr, 256 << 20) orelse continue;
            defer _ = munmap(@constCast(bytes.ptr), bytes.len);
            if (hostlibc.glibcRelease(bytes)) |v| {
                host.glibc = v;
                break;
            }
        }
    }
    plan.host_libc = switch (host.family) {
        .glibc => "glibc",
        .musl => "musl",
        .unknown => null,
    };
    plan.host_glibc = host.glibc orelse 0;
    return host;
}

fn verificationDirectory(native: bool, best: *a.Asset) void {
    watchInterrupts();
    var base: Str = c.getenv("TMPDIR");
    if (c.span(base).len == 0) base = if (c.isWindows()) c.getenv("TEMP") else "/tmp";
    if (c.span(base).len == 0 or (native and !absoluteTemp(c.span(base)))) die("cannot create private verification directory");
    const n = c.snprintf(&tmp, tmp.len, "%s/install-XXXXXX", base);
    if (n < 0 or n >= tmp.len or c.mkdtemp(&tmp) == null) die("cannot create private verification directory");
    if (native) _ = c.snprintf(&native_path, native_path.len, "%s/payload.%s", &tmp, &best.format);
}
fn separator(ch: u8) bool {
    return ch == '/' or (c.isWindows() and ch == '\\');
}
fn missing(path: Str) bool {
    return c.access(path, 0) != 0 and os.os_errno() == os.ENOENT;
}
// The environment override behaves like --prefix. The signed descriptor
// alone decides the default and whether missing parents may be created.
fn destination(plan: *a.Plan, dest: *[901]u8, variant: Str) void {
    plan.origin = "prefix";
    if (plan.prefix == null) {
        var home: Str = c.getenv("HOME");
        if (c.span(home).len == 0) home = c.getenv("USERPROFILE");
        const env: Str = if (r.dest_env[0] != 0) c.getenv(&r.dest_env) else null;
        if (c.span(env).len != 0) {
            if (!places.absolute(c.span(env), c.isWindows())) {
                _ = c.fprintf(c.stderr(), "installer: %s must be an absolute path\n", &r.dest_env);
                c.exit(1);
            }
            plan.prefix = env;
            plan.origin = &r.dest_env;
        } else if (r.dest_scope != 0) {
            const path = places.defaultDestination(dest[0 .. dest.len - 1], @enumFromInt(r.dest_scope), c.span(&r.dest_name), .{
                .home = c.span(home),
                .xdg_data_home = c.span(c.getenv("XDG_DATA_HOME")),
                .local_app_data = c.span(c.getenv("LOCALAPPDATA")),
            }, c.isWindows()) orelse die("specify --prefix");
            plan.home = home;
            plan.prefix = path.ptr;
            plan.origin = "release";
            const end = mem.findLastAny(u8, path, if (c.isWindows()) "/\\" else "/") orelse 0;
            if (end > 0) {
                const saved = dest[end];
                dest[end] = 0;
                plan.parents = missing(dest);
                dest[end] = saved;
            }
        } else {
            plan.home = home;
            if (c.span(plan.home).len == 0) die("specify --prefix");
            const n = c.snprintf(dest, dest.len, "%s/.%s-%s-%s", plan.home, &r.name, &r.version, variant);
            if (n < 0 or n >= dest.len) die("specify --prefix");
            plan.prefix = dest;
            plan.origin = "default";
        }
    }
    const prefix = c.span(plan.prefix);
    if (prefix.len == 0 or prefix.len > 900) die("invalid prefix");
    for (prefix) |ch| if (std.ascii.isControl(ch)) die("control character in prefix");
}
// Create the release default's missing ancestors as private directories,
// as XDG asks for its base directories. Existing components are left alone.
fn makeParents(prefix: Str) void {
    var path: [901]u8 = undefined;
    const full = c.span(prefix);
    @memcpy(path[0..full.len], full);
    path[full.len] = 0;
    for (full, 0..) |ch, i| {
        if (i == 0 or !separator(ch) or separator(full[i - 1]) or (i == 2 and full[1] == ':')) continue;
        path[i] = 0;
        if (missing(&path) and mkdir(&path, 0o700) != 0 and !isDirectory(&path)) failure("cannot create the destination's parent directory");
        path[i] = ch;
    }
}
fn isDirectory(path: Str) bool {
    var st: os.Stat = undefined;
    return os.os_lstat(path, &st) and st.directory;
}
// Exit 1 without touching the existing path or leaving a staging directory.
fn refuseExisting(prefix: Str) noreturn {
    checkInterrupt();
    a.ui_finish(false);
    _ = c.fprintf(c.stderr(), "installer: destination must be new: %s already exists. Choose another --prefix.\n", prefix);
    c.exit(1);
}
// Classify the destination of an upgrade-enabled release. Refuse, unchanged,
// anything that is not absent, empty or a previous installation of this product.
fn previousInstall(plan: *a.Plan) void {
    var owned: u32 = 0;
    const state = upgrade.inspect(plan.prefix, &r.manifest, &owned);
    plan.replaces = state == .previous or state == .empty;
    plan.owned = owned;
    const why: Str = switch (state) {
        .absent, .empty, .previous => return,
        .not_directory => "it is not a directory",
        .not_owned => "it is not owned by the current user",
        .invalid => "its owned-file manifest is unsafe or invalid",
        .foreign => "it is not empty and has no owned-file manifest from a previous installation",
    };
    checkInterrupt();
    a.ui_finish(false);
    _ = c.fprintf(c.stderr(), "installer: cannot install over %s: %s (%s). Choose another --prefix.\n", plan.prefix, why, &r.manifest);
    c.exit(1);
}
fn absent(path: Str) bool {
    var st: os.Stat = undefined;
    return !os.os_lstat(path, &st) and os.os_errno() == os.ENOENT;
}
fn acquire(archive: Str, best: *a.Asset, native: bool) void {
    if (atexit(cleanup) != 0) {
        cleanup();
        failure("cannot register staging cleanup");
    }
    checkInterrupt();
    var path: [1100]u8 = undefined;
    _ = c.snprintf(&path, path.len, "%s/payload", &tmp);
    fd = stage_open_payload(if (native) &native_path else &path);
    if (fd < 0 or ftruncate(fd, @intCast(best.size)) != 0) failure("cannot allocate payload");
    mapped = best.size;
    buf = stage_map(fd, mapped, true);
    if (buf == null) failure("cannot map payload");
    os_ignore_pipe();
    a.report_phase(if (archive != null) a.VERIFY_ERROR else a.DOWNLOAD_ERROR);
    a.ui_phase(if (archive != null) a.READ_ARCHIVE else a.DOWNLOAD, best.size);
    checkInterrupt();
    if (archive != null) {
        readLocal(archive, buf[0..mapped]);
    } else if (!a.fetch(best, buf)) failure("download failed");
    a.report_phase(a.VERIFY_ERROR);
    verify(best, buf[0..mapped]);
}
fn install(plan: *a.Plan, best: *a.Asset, animated: bool) c_int {
    if (!animated) {
        _ = c.puts("SHA-256 verified");
        _ = c.fflush(c.stdout());
    }
    var root: [1100]u8 = undefined;
    _ = c.snprintf(&root, root.len, "%s/tree", &tmp);
    a.report_phase(a.EXTRACT_ERROR);
    if (mkdir(&root, 0o700) != 0 or !a.unpack(buf, best.size, &root, best, false)) failure("invalid archive or extraction error");
    a.report_phase(a.INSTALL_ERROR);
    if (!a.record_install(plan, &root)) failure("cannot record installation");
    if (r.upgrade and !upgrade.record(&root, &r.manifest)) failure("cannot record the installed files");
    a.ui_phase(a.INSTALL, 1);
    // Finish requested integration steps once publication has begun.
    checkInterrupt();
    var summary: ?upgrade.Summary = null;
    if (r.upgrade and !absent(plan.prefix)) {
        summary = .{};
        switch (upgrade.replace(&root, plan.prefix, &tmp, &r.manifest, &summary.?)) {
            .replaced => {},
            .refused => failure("the destination changed or conflicts with the new release. Nothing was replaced"),
            .failed => failure("cannot replace the previous installation. It was left in place"),
            .stranded => {
                // Never delete staged files that may now belong to the user.
                tmp[0] = 0;
                failure("replacement interrupted. Recover the files named above from the staging directory");
            },
        }
        if (summary.?.leftover != 0) {
            var payload: [1100]u8 = undefined;
            _ = c.snprintf(&payload, payload.len, "%s/payload", &tmp);
            _ = removeFile(&payload);
            _ = c.fprintf(c.stderr(), "Kept %zu unexpected files from the previous installation in %s\n", summary.?.leftover, &tmp);
            tmp[0] = 0;
        }
    } else if (!absent(plan.prefix) or c.rename(&root, plan.prefix) != 0) failure("cannot publish installation");
    a.ui_finish(true);
    if (animated) _ = c.puts("SHA-256 verified");
    if (summary) |s| _ = c.printf("Replaced the previous installation. Kept %zu files it did not own and removed %zu it no longer ships.\n", s.kept, s.removed);
    _ = c.printf("Installed %s in %s\n", &r.name, plan.prefix);
    a.report_phase(a.INTEGRATION_ERROR);
    if (!a.integration_apply(&plan.integration) or !a.archive_previous(plan)) {
        _ = c.fprintf(c.stderr(), "The installed files were kept in %s.\n", plan.prefix);
        return 1;
    }
    a.report_phase(a.SUCCESS);
    return 0;
}

export fn main(argc: c_int, argv: [*c][*c]u8) c_int {
    inspectSelf();
    if (options.signed_stage) {
        _ = c.fputs("OpenPGP signature and stage SHA-256 verified\n", c.stderr());
        if (r.attested) _ = c.fputs("Upstream build signatures and GitHub provenance verified against signed keys\n", c.stderr());
    } else _ = c.fputs("Unsigned development installer\n", c.stderr());
    if (options.macos and ((argc == 2 and eq(argv[1], "--gui")) or ((argc == 1 or (argc == 2 and c.strncmp(argv[1], "-psn_", 5) == 0)) and bundle()))) return macos_gui(&r);
    var plan = mem.zeroes(a.Plan);
    const app = &plan.app;
    app.release = &r;
    app.signed_stage = options.signed_stage;
    const flags = arguments(argv[0..@intCast(argc)], &plan);
    const mode = flags.mode;
    switch (mode) {
        .help => a.help(app.*),
        .version => {
            _ = c.printf("%s %s\n", &r.name, &r.version);
        },
        .list => a.distributions(&r),
        .licenses => {
            _ = c.puts(&licenses);
        },
        else => return execute(&plan, flags),
    }
    return 0;
}
fn execute(plan: *a.Plan, f: Flags) c_int {
    const app = &plan.app;
    const mode = f.mode;
    const system: Str = if (c.isWindows()) "windows" else if (c.isXnu()) "macos" else if (c.isLinux()) "linux" else "unsupported";
    const arch: Str = if (c.isAmd64()) "amd64" else "arm64";
    if (plan.interactive) a.check_terminal(plan);
    if (!a.transport_configure(f.proxy, f.no_proxy)) die("invalid proxy options (use --proxy http[s]://host[:port] or --no-proxy)");
    const readonly = mode == .files or mode == .verify_only;
    var variant = f.variant;
    if (!options.macos and c.isLinux() and anyLibc()) {
        const host = detectLibc(plan);
        if (!f.explicit_variant) {
            if (selection.libcFallback(r.assets[0..r.count], c.span(system), c.span(arch), c.span(variant), host)) |row| {
                variant = &row.flavor;
                plan.auto_variant = true;
            }
        }
    }
    const choices = Candidates.match(r.assets[0..r.count], c.span(system), c.span(arch), c.span(variant), stage_avx2());
    var mbps = f.mbps;
    if (choices.compressed != null and choices.stored != null and mbps == 0) {
        os_ignore_pipe();
        mbps = if (mode == .plan or mode == .preview or plan.archive != null or plan.interactive) 100 else a.sample_mbps(choices.compressed.?);
    }
    const best = choices.pick(mbps, jobs) orelse die("unsupported host or variant (see --help)");
    const native = a.native_asset(best);
    if (f.allow_native and !native) die("--allow-native requires a native distribution");
    if (native) {
        if (!options.signed_stage) die("native installers require a signed descriptor");
        if (plan.prefix != null or plan.integration.add_path or plan.integration.reg or plan.integration.shell != null or mode == .files or f.mbps != 0) die("ZIP options do not apply to native installers (see --help)");
        if (mode == .install and !f.allow_native) die("review --plan first, then use --allow-native to open the graphical installer");
    }
    // A release can make PATH integration the ZIP default. Users opt out.
    plan.path_declined = f.no_path;
    if (!native and r.path_default) {
        plan.integration.prefer_link = true;
        if (!f.no_path and !plan.integration.add_path) {
            plan.integration.add_path = true;
            plan.path_implied = true;
        }
    }
    app.asset = best;
    app.jobs = jobs;
    app.preview = mode == .preview;
    if (app.preview) {
        if (!a.ui_start(app.*)) _ = c.printf("%s %s | %s-%s | simulated preview\n", &r.name, &r.version, system, arch);
        _ = c.fflush(c.stdout());
        a.ui_preview(best.size);
        return 0;
    }
    if (mode == .install and (plan.report_success or plan.report_failure)) _ = c.fprintf(c.stderr(), "Install reporting to %s includes result, version, OS and timings. Disable with --no-telemetry or INSTALLER_TELEMETRY=0.\n", &r.endpoint);
    if (native and (mode == .plan or mode == .install)) {
        if (mode == .plan) {
            a.describe(plan, f.json);
            return 0;
        }
        if (plan.interactive) {
            if (!a.questions(plan)) return 0;
        } else a.describe(plan, false);
        a.report_begin(plan);
    }
    var animated = false;
    var dest: [901]u8 = undefined;
    if (readonly or native) {
        verificationDirectory(native, best);
        if (readonly) app.plain = true;
        _ = a.ui_start(app.*);
    } else {
        destination(plan, &dest, variant);
        if (r.upgrade) previousInstall(plan);
        if (plan.interactive) {
            if (!a.questions(plan)) return 0;
            a.report_begin(plan);
        } else {
            if (mode != .plan) a.report_begin(plan);
            if (!a.integration_plan(&plan.integration, plan.prefix, &r.name)) return 1;
            if (mode == .plan) {
                a.describe(plan, f.json);
                return 0;
            }
        }
        if (!plan.interactive and (plan.integration.reg or plan.integration.add_path)) _ = c.fprintf(c.stderr(), "%s\n", &plan.integration.summary);
        animated = a.ui_start(app.*);
        if (!animated and !plan.interactive) a.describe(plan, false);
        if (r.upgrade) {
            previousInstall(plan);
        } else if (!absent(plan.prefix)) refuseExisting(plan.prefix);
        if (plan.parents) makeParents(plan.prefix);
        watchInterrupts();
        _ = c.snprintf(&tmp, tmp.len, "%s.install-XXXXXX", plan.prefix);
        if (c.mkdtemp(&tmp) == null) failure("cannot stage beside destination");
    }
    acquire(plan.archive, best, native);
    if (options.signed_stage and native) return handoff(best, readonly);
    if (readonly) {
        if (!a.unpack(buf, best.size, null, best, mode == .files)) failure("invalid archive or inventory mismatch");
        checkInterrupt();
        _ = c.fputs("SHA-256 and ZIP inventory verified\n", c.stderr());
        return @intFromBool(c.fflush(c.stdout()) != 0 or c.ferror(c.stdout()) != 0);
    }
    return install(plan, best, animated);
}
