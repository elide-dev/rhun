const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const options = @import("options");
const selection = @import("selection.zig");
const upgrade = @import("upgrade.zig");
extern fn archive_makedirs(Str) bool;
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
    if (tmp[0] != 0 and !upgrade.keep_backup) {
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
    if (!c.isWindows()) return mem.startsWith(u8, s, "/");
    return s.len >= 3 and ((s[0] == '/' and std.ascii.isAlphabetic(s[1]) and s[2] == '/') or
        (std.ascii.isAlphabetic(s[0]) and s[1] == ':' and (s[2] == '/' or s[2] == '\\')));
}

const cli = @import("cli.zig");
const Flags = struct {
    mode: cli.Mode = .install,
    allow_reports: bool = false,
    no_reports: bool = false,
    require_sandbox: bool = false,
    allow_native: bool = false,
    json: bool = false,
    no_proxy: bool = false,
    variant: Str = "default",
    request: selection.Request = .{},
    components: [64][]const u8 = @splat(""),
    noninteractive: bool = false,
    debug: bool = false,
    trace: bool = false,
    no_banner: bool = false,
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
        const raw = c.span(arg);
        const name = if (eq(arg, "-h")) "help" else if (eq(arg, "-y")) "yes" else if (mem.startsWith(u8, raw, "--"))
            mem.sliceTo(raw[2..], '=')
        else
            die("unknown option or conflicting variants (see --help)");
        const value: Str = if (raw.len > name.len + 2) arg + 3 + name.len else null;
        if (value != null) {
            if (value[0] == 0) die("empty option value");
            for (c.span(value)) |ch| if (std.ascii.isControl(ch)) die("control character in option value");
        }
        if (mem.startsWith(u8, name, "with-")) {
            const component = name[5..];
            if (component.len == 0 or plan.component_count >= r.count) die("unknown or duplicate component");
            for (f.components[0..plan.component_count]) |previous| {
                if (mem.eql(u8, previous, component)) die("duplicate component");
            }
            f.components[plan.component_count] = component;
            plan.component_archives[plan.component_count] = value;
            plan.component_count += 1;
            continue;
        }
        const option = cli.lookup(name) orelse {
            if (selected or value != null) die("unknown option or conflicting variants (see --help)");
            for (r.assets[0..r.count]) |*asset| {
                if (asset.component[0] == 0 and eq(arg + 2, &asset.flavor)) {
                    f.variant = arg + 2;
                    selected = true;
                    break;
                }
            } else {
                if (!eq(arg, "--musl") or f.request.libc.len != 0) die("unknown option or variant (see --help)");
                f.request.libc = "musl";
            }
            continue;
        };
        switch (option) {
            .telemetry => f.allow_reports = true,
            .@"no-telemetry" => f.no_reports = true,
            .interactive => plan.interactive = true,
            .@"allow-native" => f.allow_native = true,
            .@"require-sandbox" => f.require_sandbox = true,
            .@"require-attestation" => plan.require_attestation = true,
            .yes, .noninteractive => f.noninteractive = true,
            .plain, .@"no-color" => app.plain = true,
            .@"no-banner" => f.no_banner = true,
            .debug => f.debug = true,
            .trace => f.trace = true,
            .@"preserve-installer" => plan.preserve = true,
            .json => f.json = true,
            .@"add-path", .@"no-path" => {
                const enabled = option == .@"add-path";
                if (plan.integration.path_explicit and plan.integration.add_path != enabled) die("conflicting PATH options");
                plan.integration.add_path = enabled;
                plan.integration.path_explicit = true;
            },
            .register => plan.integration.reg = true,
            .@"no-proxy" => f.no_proxy = true,
            .skin, .shell, .proxy, .prefix, .archive, .jobs, .mbps, .libc, .@"install-dir", .@"install-digest", .@"installer-format" => {
                const v = value orelse blk: {
                    i += 1;
                    if (i >= args.len or args[i][0] == 0 or c.strncmp(args[i], "--", 2) == 0 or eq(args[i], "-h") or eq(args[i], "-y"))
                        die("expected a value after option (see --help)");
                    break :blk args[i];
                };
                for (c.span(v)) |ch| if (std.ascii.isControl(ch)) die("control character in option value");
                switch (option) {
                    .skin => {
                        if (!a.valid_skin(v)) die("expected --skin aurora, ember or tide");
                        app.skin = v;
                    },
                    .shell => plan.integration.shell = v,
                    .proxy => f.proxy = v,
                    .prefix, .@"install-dir" => {
                        if (plan.prefix != null) die("duplicate install directory");
                        plan.prefix = v;
                    },
                    .archive => plan.archive = v,
                    .libc => {
                        if (f.request.libc.len != 0 or (!eq(v, "glibc") and !eq(v, "musl"))) die("choose one --libc=glibc or --libc=musl");
                        f.request.libc = c.span(v);
                    },
                    .@"installer-format" => {
                        if (f.request.format.len != 0 or (!eq(v, "tgz") and !eq(v, "txz") and !eq(v, "zip") and !eq(v, "store"))) die("choose one archive format");
                        f.request.format = c.span(v);
                    },
                    .@"install-digest" => {
                        if (f.request.digest.len != 0 or c.strlen(v) != 64 or c.strspn(v, "0123456789abcdef") != 64) die("expected a single lowercase SHA-256 digest");
                        f.request.digest = c.span(v);
                    },
                    .jobs => jobs = cli.number(c.span(v)) orelse die("invalid positive number"),
                    .mbps => f.mbps = @floatFromInt(cli.number(c.span(v)) orelse die("invalid positive number")),
                    else => unreachable,
                }
                continue;
            },
            else => {
                const mode = option.action() orelse die("unknown option or variant (see --help)");
                if (f.mode != .install) die("choose a single action (see --help)");
                f.mode = mode;
            },
        }
        if (value != null) die("unexpected option value");
    }
    if (f.trace) app.plain = true;
    if (f.noninteractive and plan.interactive) die("conflicting interactive and noninteractive options");
    if (plan.preserve and (plan.archive != null or f.mode == .files or f.mode == .preview)) die("--preserve-installer requires a download");
    if (jobs < 1 or jobs > a.MAX_JOBS) die("invalid job count (1 to 16)");
    if (f.json and f.mode != .plan) die("--json requires --plan");
    if (plan.interactive and f.mode != .install) die("--interactive is only for installation");
    if (plan.require_attestation and (!app.signed_stage or !r.attested)) die("--require-attestation needs a signed installer and verified upstream provenance");
    // Record terminal eligibility before a sandbox closes stdin.
    if (f.mode == .install or f.mode == .plan) a.report_policy(plan, f.allow_reports, f.no_reports);
    if (f.noninteractive) plan.ask_failure = false;
    if (f.require_sandbox and f.mode != .plan) die("--require-sandbox requires --plan or --dry-run");
    if (f.mode == .plan) {
        plan.sandbox = a.sandbox_plan(f.require_sandbox);
        if (plan.sandbox == null) die("cannot enforce the requested plan sandbox");
    }
    return f;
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
fn destination(plan: *a.Plan, dest: *[901]u8, variant: Str) void {
    if (plan.prefix == null) {
        plan.home = c.getenv("HOME");
        if (c.span(plan.home).len == 0) plan.home = c.getenv("USERPROFILE");
        const override = if (r.home_env[0] != 0) c.getenv(&r.home_env) else null;
        const xdg = c.getenv("XDG_DATA_HOME");
        if (c.span(override).len != 0) {
            if (!absoluteTemp(c.span(override))) die("install home override must be absolute");
            plan.prefix = override;
        } else {
            const use_xdg = r.directory[0] != 0 and absoluteTemp(c.span(xdg));
            if (!use_xdg and c.span(plan.home).len == 0) die("specify --prefix");
            const n = if (use_xdg) c.snprintf(dest, dest.len, "%s/%s", xdg, &r.directory) else if (r.directory[0] != 0) c.snprintf(dest, dest.len, "%s/.local/share/%s", plan.home, &r.directory) else c.snprintf(dest, dest.len, "%s/.%s-%s-%s", plan.home, &r.name, &r.version, variant);
            if (n < 0 or n >= dest.len) die("specify --prefix");
            plan.prefix = dest;
        }
    }
    const prefix = mem.trimEnd(u8, c.span(plan.prefix), if (c.isWindows()) "/\\" else "/");
    if (prefix.len == 0 or prefix.len > 900 or (c.isWindows() and prefix[prefix.len - 1] == ':')) die("invalid prefix");
    for (prefix) |ch| if (std.ascii.isControl(ch)) die("control character in prefix");
    if (plan.prefix != dest.ptr) @memcpy(dest[0..prefix.len], prefix);
    dest[prefix.len] = 0;
    plan.prefix = dest;
}
fn ensureParent(prefix: Str) void {
    var path: [901]u8 = undefined;
    const parent = mem.findLastAny(u8, c.span(prefix), if (c.isWindows()) "/\\" else "/") orelse return;
    if (parent == 0) return;
    @memcpy(path[0..parent], prefix[0..parent]);
    if (c.isWindows()) mem.replaceScalar(u8, path[0..parent], '\\', '/');
    path[parent] = 0;
    if (!archive_makedirs(&path)) failure("cannot create install parent");
}
fn absent(path: Str) bool {
    var st: os.Stat = undefined;
    return !os.os_lstat(path, &st) and os.os_errno() == os.ENOENT;
}
fn acquire(archive: Str, best: *const a.Asset, native: bool) void {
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
fn preserve(asset: *const a.Asset) void {
    const url = c.span(&asset.url)["https://".len..];
    const path = url[0 .. mem.findAny(u8, url, "?#") orelse url.len];
    const basename = path[(mem.findScalarLast(u8, path, '/') orelse failure("no archive filename")) + 1 ..];
    var filename: [256]u8 = undefined;
    const name = std.fmt.bufPrintZ(&filename, "{s}", .{basename}) catch failure("archive filename too long");
    if (!a.token(name.ptr) or !std.ascii.isAlphanumeric(name[0]) or !@import("path.zig").archivePath(name)) failure("unsafe archive filename");
    const out = os.os_create_exclusive(name.ptr, 0o600);
    if (out < 0) failure("cannot preserve download in current directory");
    var offset: usize = 0;
    while (offset < mapped and rhun_interrupted() == 0) {
        const n = c.write(out, buf + offset, @min(mapped - offset, 1 << 20));
        if (n < 0 and os.os_errno() == os.EINTR) continue;
        if (n <= 0) break;
        offset += @intCast(n);
    }
    if (c.close(out) != 0 or offset != mapped) {
        _ = removeFile(name.ptr);
        failure("cannot preserve download");
    }
}
fn releasePayload() void {
    if (munmap(buf, mapped) != 0) failure("cannot release archive");
    buf = null;
    const closed = c.close(fd);
    fd = -1;
    var path: [1100]u8 = undefined;
    _ = c.snprintf(&path, path.len, "%s/payload", &tmp);
    if (closed != 0 or !removeFile(&path)) failure("cannot remove staged archive");
}
fn install(plan: *a.Plan, animated: bool, root: Str) c_int {
    a.report_phase(a.INSTALL_ERROR);
    if (!@import("integration.zig").validateLauncher(&plan.integration, root)) failure("missing or invalid launcher executable");
    if (!a.record_install(plan, root)) failure("cannot record installation");
    a.ui_phase(a.INSTALL, 1);
    // Finish requested integration steps once publication has begun.
    checkInterrupt();
    if (r.manifest[0] != 0) {
        if (!upgrade.publish(root, plan.prefix, &r.manifest)) failure("cannot publish installation");
    } else if (!absent(plan.prefix) or c.rename(root, plan.prefix) != 0) failure("cannot publish installation");
    a.ui_finish(true);
    if (animated) _ = c.puts("SHA-256 verified");
    _ = c.printf("Installed %s %s in %s\n", &r.name, &r.version, plan.prefix);
    a.report_phase(a.INTEGRATION_ERROR);
    if (!a.integration_apply(&plan.integration) or !a.archive_previous(plan)) {
        _ = c.fprintf(c.stderr(), "The installed files were kept in %s.\n", plan.prefix);
        return 1;
    }
    if (r.launcher[0] != 0) {
        if (plan.integration.add_path) _ = c.printf("Run %s --help to get started.\n", &r.launcher) else _ = c.printf("Run %s/bin/%s --help to get started.\n", plan.prefix, &r.launcher);
    }
    a.report_phase(a.SUCCESS);
    return 0;
}

export fn main(argc: c_int, argv: [*c][*c]u8) c_int {
    inspectSelf();
    if (options.macos and ((argc == 2 and eq(argv[1], "--gui")) or ((argc == 1 or (argc == 2 and c.strncmp(argv[1], "-psn_", 5) == 0)) and bundle()))) return macos_gui(&r);
    var plan = mem.zeroes(a.Plan);
    const app = &plan.app;
    app.release = &r;
    app.signed_stage = options.signed_stage;
    const flags = arguments(argv[0..@intCast(argc)], &plan);
    if (!flags.no_banner) {
        if (options.signed_stage) {
            _ = c.fputs("OpenPGP signature and stage SHA-256 verified\n", c.stderr());
            if (r.attested) _ = c.fputs("Upstream build signatures and GitHub provenance verified against signed keys\n", c.stderr());
        } else _ = c.fputs("Unsigned development installer\n", c.stderr());
    }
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
fn choicesFor(request: selection.Request, system: Str, arch: Str, variant: Str, archive: Str) selection.Candidates {
    var query = request;
    const match = selection.Candidates.match;
    const assets = r.assets[0..r.count];
    const avx2 = stage_avx2();
    if (query.format.len == 0 and archive != null) {
        for ([_][]const u8{ ".zip", ".tgz", ".txz" }) |ext| {
            if (!mem.endsWith(u8, c.span(archive), ext)) continue;
            query.format = ext[1..];
            const by_suffix = match(assets, c.span(system), c.span(arch), c.span(variant), avx2, query);
            if (by_suffix.compressed != null) return by_suffix;
            query.format = "";
        }
    }
    return match(assets, c.span(system), c.span(arch), c.span(variant), avx2, query);
}

fn execute(plan: *a.Plan, f: Flags) c_int {
    const app = &plan.app;
    const mode = f.mode;
    const system: Str = if (c.isWindows()) "windows" else if (c.isXnu()) "macos" else if (c.isLinux()) "linux" else "unsupported";
    const arch: Str = if (c.isAmd64()) "amd64" else "arm64";
    if (plan.interactive) a.check_terminal(plan);
    if (!a.transport_configure(f.proxy, f.no_proxy)) die("invalid proxy options (use --proxy http[s]://host[:port] or --no-proxy)");
    const readonly = mode == .files or mode == .verify_only;
    var request = f.request;
    if (c.isLinux() and request.libc.len == 0) {
        for (r.assets[0..r.count]) |*asset| {
            if (asset.libc[0] != 0 and eq(&asset.arch, arch) and eq(&asset.flavor, f.variant)) {
                request.glibc = selection.hostGlibc();
                break;
            }
        }
    }
    const choices = choicesFor(request, system, arch, f.variant, plan.archive);
    var mbps = f.mbps;
    if (choices.compressed != null and choices.stored != null and mbps == 0) {
        os_ignore_pipe();
        mbps = if (mode == .plan or mode == .preview or plan.archive != null or plan.interactive) 100 else a.sample_mbps(choices.compressed.?);
    }
    const best = choices.pick(mbps, jobs) orelse die(if (request.digest.len != 0) "pinned digest does not match a compatible distribution" else "unsupported host or variant, libc or format (see --help)");
    if (f.debug or f.trace) _ = c.fprintf(c.stderr(), "Selected %s-%s %s %s %s (%llu bytes), %d workers\n", system, arch, &best.flavor, &best.libc, &best.format, best.size, jobs);
    for (f.components[0..plan.component_count], 0..) |component, i| {
        request.component = component;
        request.digest = "";
        request.libc = if (best.libc[0] == 'g') "glibc" else c.span(&best.libc);
        const archive = plan.component_archives[i];
        if ((plan.archive == null) != (archive == null)) die("supply --archive FILE and --with-NAME=FILE together for an offline installation");
        const candidates = choicesFor(request, system, arch, f.variant, archive);
        plan.components[i] = candidates.pick(if (mbps == 0) 100 else mbps, jobs) orelse die("unsupported component for selected distribution");
    }
    const native = a.native_asset(best);
    if (f.allow_native and !native) die("--allow-native requires a native distribution");
    if (native) {
        if (!options.signed_stage) die("native installers require a signed descriptor");
        if (plan.preserve) die("--preserve-installer requires a portable archive");
        if (plan.prefix != null or plan.integration.add_path or plan.integration.reg or plan.integration.shell != null or mode == .files or f.mbps != 0) die("ZIP options do not apply to native installers (see --help)");
        if (mode == .install and !f.allow_native) die("review --plan first, then use --allow-native to open the graphical installer");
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
        destination(plan, &dest, f.variant);
        plan.integration.command = &r.launcher;
        if (!plan.integration.path_explicit) plan.integration.add_path = r.launcher[0] != 0 and !c.isWindows();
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
        if (!plan.interactive) @import("questions.zig").warnExisting(plan);
        animated = a.ui_start(app.*);
        if (!animated and !plan.interactive) a.describe(plan, false);
        if (r.manifest[0] == 0) {
            if (!absent(plan.prefix)) failure("destination must be new");
        } else {
            var info: os.Stat = undefined;
            if (os.os_lstat(plan.prefix, &info)) {
                if (!info.directory) failure("destination must be a directory");
            } else if (os.os_errno() != os.ENOENT) failure("cannot inspect destination");
        }
        if (r.directory[0] != 0 or r.manifest[0] != 0) ensureParent(plan.prefix);
        watchInterrupts();
        _ = c.snprintf(&tmp, tmp.len, "%s.install-XXXXXX", plan.prefix);
        if (c.mkdtemp(&tmp) == null) failure("cannot stage beside destination");
    }
    if (atexit(cleanup) != 0) {
        cleanup();
        failure("cannot register staging cleanup");
    }
    var root: [1100]u8 = undefined;
    _ = c.snprintf(&root, root.len, "%s/tree", &tmp);
    for (0..plan.component_count + 1) |i| {
        const asset: *const a.Asset = if (i == 0) best else plan.components[i - 1];
        const archive = if (i == 0) plan.archive else plan.component_archives[i - 1];
        if (i != 0) @import("ui.zig").component(asset);
        if (f.trace) _ = c.fprintf(c.stderr(), "Archive %zu of %zu | SHA-256 %s\n", i + 1, plan.component_count + 1, &asset.sha);
        acquire(archive, asset, native);
        if (options.signed_stage and native) return handoff(best, readonly);
        if (readonly) {
            if (!a.unpack(buf, asset.size, null, asset, mode == .files)) failure("invalid archive or inventory mismatch");
            checkInterrupt();
            const codec: Str = if (eq(&asset.format, "tgz")) "TGZ" else if (eq(&asset.format, "txz")) "TXZ" else "ZIP";
            _ = c.fprintf(c.stderr(), "SHA-256 and %s inventory verified\n", codec);
        } else {
            if (!animated) {
                _ = c.puts("SHA-256 verified");
                _ = c.fflush(c.stdout());
            }
            var tree: [1100]u8 = undefined;
            _ = c.snprintf(&tree, tree.len, "%s/component-%zu", &tmp, i);
            const target: Str = if (i == 0) &root else &tree;
            a.report_phase(a.EXTRACT_ERROR);
            if (mkdir(target, 0o700) != 0 or !a.unpack(buf, asset.size, target, asset, false)) failure("invalid archive or extraction error");
            if (i != 0 and !upgrade.overlay(&root, target)) failure("component overlay conflict");
        }
        if (plan.preserve) preserve(asset);
        releasePayload();
    }
    if (readonly) return @intFromBool(c.fflush(c.stdout()) != 0 or c.ferror(c.stdout()) != 0);
    return install(plan, animated, &root);
}
