const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const options = @import("options");
const selection = @import("selection.zig");
const events = @import("events.zig");
const upgrade = @import("upgrade.zig");
const immutable = @import("immutable.zig");
const fetch = @import("fetch.zig");
const artifact = @import("artifact.zig");
const digest = @import("digest.zig");
const pipeline = @import("pipeline.zig");
extern fn archive_makedirs(Str) bool;
const Payload = @import("apple.zig").Payload;
const Str = [*c]const u8;
const eq = c.eq;
const die = a.die;

fn rejectRelease(message: Str) noreturn {
    events.release(.rejected);
    die(message);
}

extern const licenses: u8;
extern fn stage_config(*a.Config) void;
extern fn stage_open_self() c_int;
extern fn stage_cores() c_int;
extern fn stage_avx2() bool;
extern fn stage_remove_tree(Str) void;
extern fn stage_open_payload(Str) c_int;
extern fn stage_map(c_int, usize, bool) [*c]u8;
extern fn stage_start(c_uint, a.Worker) bool;
extern fn stage_join(c_uint) void;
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
    const sig = cancelled.load(.monotonic);
    return if (sig != 0) sig else if (pipeline.aborted() or decoding.failed.load(.acquire)) -1 else 0;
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
    const sig = cancelled.load(.monotonic);
    if (sig != 0) {
        events.outcome(.cancelled);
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
var payload_path: [1100]u8 = @splat(0);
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
    decoding.join(true);
    _ = pipeline.finish();
    events.closePending();
    events.begin(.cleanup, null, 0);
    if (buf != null) _ = munmap(buf, mapped);
    if (fd >= 0) _ = c.close(fd);
    if (tmp[0] != 0 and !upgrade.keep_backup) {
        if (native_path[0] != 0) {
            _ = removeNative();
        } else stage_remove_tree(&tmp);
    }
    events.complete(.cleanup, null);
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
    release_bundle: Str = null,
    network: fetch.Policy = .{},
    require_release: bool = false,
    allow_native: bool = false,
    json: bool = false,
    jsonl: ?events.Version = null,
    actions: bool = false,
    no_summary: bool = false,
    github: bool = false,
    tool_cache: bool = false,
    no_proxy: bool = false,
    variant: Str = "default",
    request: selection.Request = .{},
    components: [a.MAX_COMPONENTS][]const u8 = @splat(""),
    only_base: bool = false,
    pins: digest.ComponentPins = .{},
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
            if (plan.component_count == f.components.len) die(std.fmt.comptimePrint("select at most {d} components", .{a.MAX_COMPONENTS}));
            if (component.len == 0) die("unknown or duplicate component");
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
            .@"only-base" => f.only_base = true,
            .telemetry => f.allow_reports = true,
            .@"no-telemetry" => f.no_reports = true,
            .interactive => plan.interactive = true,
            .@"allow-native" => f.allow_native = true,
            .@"require-sandbox" => f.require_sandbox = true,
            .@"require-attestation" => plan.require_attestation = true,
            .@"require-release-attestation" => f.require_release = true,
            .@"strict-ci" => f.network.strict_ci = true,
            .yes, .noninteractive => f.noninteractive = true,
            .plain, .@"no-color" => app.plain = true,
            .@"no-banner" => f.no_banner = true,
            .debug => f.debug = true,
            .trace => f.trace = true,
            .@"preserve-installer" => plan.preserve = true,
            .json => f.json = true,
            .github => f.github = true,
            .@"tool-cache" => f.tool_cache = true,
            .@"github-actions" => f.actions = true,
            .@"no-summary" => f.no_summary = true,
            .events => {
                const version: events.Version = if (eq(value, "jsonl")) .v1 else if (eq(value, "jsonl-v2")) .v2 else die("use --events=jsonl or --events=jsonl-v2");
                if (f.jsonl != null and f.jsonl != version) die("choose one installation output mode");
                f.jsonl = version;
                continue;
            },
            .@"add-path", .@"no-path" => {
                const enabled = option == .@"add-path";
                if (plan.integration.path_explicit and plan.integration.add_path != enabled) die("conflicting PATH options");
                plan.integration.add_path = enabled;
                plan.integration.path_explicit = true;
            },
            .register => plan.integration.reg = true,
            .@"no-proxy" => f.no_proxy = true,
            .skin, .shell, .proxy, .prefix, .archive, .jobs, .mbps, .libc, .@"install-dir", .@"install-digest", .@"component-digest", .@"installer-format", .@"release-bundle", .@"expect-release", .@"allow-origin" => {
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
                    .@"release-bundle" => {
                        if (f.release_bundle != null) die("duplicate --release-bundle");
                        f.release_bundle = v;
                    },
                    .@"expect-release" => {
                        if (f.network.expected != null) rejectRelease("duplicate --expect-release");
                        f.network.expected = immutable.Origin.parse(c.span(v)) orelse rejectRelease("expected --expect-release=OWNER/REPO@TAG");
                        f.require_release = true;
                    },
                    .@"allow-origin" => {
                        if (!f.network.allowed.add(c.span(v))) die("expected up to 64 --allow-origin=https://HOST[:PORT] values");
                    },
                    .libc => {
                        if (f.request.libc.len != 0 or (!eq(v, "glibc") and !eq(v, "musl"))) die("choose one --libc=glibc or --libc=musl");
                        f.request.libc = c.span(v);
                    },
                    .@"installer-format" => {
                        if (f.request.format.len != 0) die("choose one archive format");
                        f.request.format = selection.archiveFormat(c.span(v)) orelse die("choose one archive format");
                    },
                    .@"component-digest" => {
                        if (!f.pins.add(c.span(v))) die("expected one --component-digest=NAME:sha256:HEX or NAME:blake3:HEX per component");
                    },
                    .@"install-digest" => {
                        if (f.request.digest.len != 0 or digest.parse(c.span(v)) == null) die("expected a single lowercase SHA-256 or blake3:HEX digest");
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
    // Reject incomplete pin requests before printing a verification banner.
    // The exact set also includes dependencies and saved selections.
    if (f.pins.count != 0 or (f.request.digest.len != 0 and plan.component_count != 0)) {
        if (f.request.digest.len == 0 or f.pins.count == 0)
            die("pin the base with --install-digest and every requested component with --component-digest");
        if (!app.signed_stage) die("component pins require a signed installer");
    }
    if (options.builder and !f.network.strict_ci) die("--current-policy requires --strict-ci");
    if (f.network.strict_ci) {
        if (plan.interactive or f.allow_native or f.allow_reports or plan.preserve or f.proxy != null or
            plan.integration.add_path or plan.integration.reg or plan.integration.shell != null)
            die("--strict-ci conflicts with interactive, native, integration, telemetry, proxy or preserve options");
        f.noninteractive = true;
        f.no_reports = true;
        plan.integration.path_explicit = true;
        app.plain = true;
    }
    if (f.network.constrained() and f.proxy == null) f.no_proxy = true;
    if (f.trace) app.plain = true;
    if (f.actions and f.jsonl != null) die("choose one installation output mode");
    if (f.no_summary and !f.actions) die("--no-summary requires --github-actions");
    if (f.actions or f.jsonl != null) {
        if (f.mode != .install or plan.interactive) die("machine output requires a noninteractive installation");
        app.plain = true;
        f.no_banner = true;
        f.noninteractive = true;
    }
    if (f.tool_cache and (plan.archive != null or plan.preserve or f.mode != .install)) die("--tool-cache requires an online installation");
    if (f.noninteractive and plan.interactive) die("conflicting interactive and noninteractive options");
    if (plan.preserve and (plan.archive != null or f.mode == .files or f.mode == .preview)) die("--preserve-installer requires a download");
    if (jobs < 1 or jobs > a.MAX_JOBS) die("invalid job count (1 to 16)");
    if (f.json and f.mode != .plan) die("--json requires --plan");
    if (plan.interactive and f.mode != .install) die("--interactive is only for installation");
    if (plan.require_attestation and (!app.signed_stage or !r.attested)) die("--require-attestation needs a signed installer and verified upstream provenance");
    if (f.require_release or f.release_bundle != null) {
        if (f.network.expected != null and !app.signed_stage) rejectRelease("--expect-release requires a signed installer");
        switch (f.mode) {
            .help, .licenses, .version, .list => die("release verification requires an archive selection"),
            else => {},
        }
        // Read the named file before the plan sandbox denies filesystem access.
        if (f.release_bundle != null) {
            if (r.release_repository[0] != 0) rejectRelease("cannot override an embedded GitHub release attestation");
            immutable.load(&r, f.release_bundle, f.network.expected) catch rejectRelease("invalid GitHub release bundle");
        }
        if (r.release_repository[0] == 0) {
            events.release(.absent);
            die("missing GitHub release attestation");
        }
        if (f.network.expected) |expected| {
            if (!expected.matches(&r)) rejectRelease("GitHub release does not match --expect-release");
        }
    }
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
fn destination(plan: *a.Plan, dest: *[901]u8, variant: Str) ?Str {
    if (plan.prefix == null) {
        plan.home = c.getenv("HOME");
        if (c.span(plan.home).len == 0) plan.home = c.getenv("USERPROFILE");
        const override = if (r.home_env[0] != 0) c.getenv(&r.home_env) else null;
        const xdg = c.getenv("XDG_DATA_HOME");
        if (c.span(override).len != 0) {
            if (!absoluteTemp(c.span(override))) return "install home override must be absolute";
            plan.prefix = override;
        } else {
            const use_xdg = r.directory[0] != 0 and absoluteTemp(c.span(xdg));
            if (!use_xdg and c.span(plan.home).len == 0) return "specify --prefix";
            const n = if (use_xdg) c.snprintf(dest, dest.len, "%s/%s", xdg, &r.directory) else if (r.directory[0] != 0) c.snprintf(dest, dest.len, "%s/.local/share/%s", plan.home, &r.directory) else c.snprintf(dest, dest.len, "%s/.%s-%s-%s", plan.home, &r.name, &r.version, variant);
            if (n < 0 or n >= dest.len) return "specify --prefix";
            plan.prefix = dest;
        }
    }
    const prefix = mem.trimEnd(u8, c.span(plan.prefix), if (c.isWindows()) "/\\" else "/");
    if (prefix.len == 0 or prefix.len > 900 or (c.isWindows() and prefix[prefix.len - 1] == ':')) return "invalid prefix";
    for (prefix) |ch| if (std.ascii.isControl(ch)) return "control character in prefix";
    if (plan.prefix != dest.ptr) @memcpy(dest[0..prefix.len], prefix);
    dest[prefix.len] = 0;
    plan.prefix = dest;
    return null;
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
fn transferFailure(message: Str) noreturn {
    decoding.join(true);
    if (decoding.failed.load(.acquire)) {
        a.report_phase(a.EXTRACT_ERROR);
        events.fail(.extract, decoding.asset, .extract);
        failure(pipeline.finish() orelse "invalid archive or extraction error");
    }
    failure(pipeline.finish() orelse message);
}

fn checkTransfer() void {
    if (rhun_interrupted() != 0) transferFailure("archive transfer interrupted");
}

// Slot 15 is free when a full GET uses slot zero. Component workers
// occupy slots 16..18. Always join before unmapping or removing the tree.
const Decoding = struct {
    window: artifact.Window = .{ .pins = &.{} },
    failed: std.atomic.Value(bool) = .init(false),
    running: bool = false,
    asset: *const a.Asset = undefined,
    target: Str = null,

    fn worker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
        const d = &decoding;
        _ = d.window.wait(0) catch return null;
        events.begin(.extract, d.asset, d.asset.expanded);
        if (@import("unpack.zig").unpackWithWindow(buf, mapped, d.target, d.asset, false, &d.window)) {
            events.complete(.extract, d.asset);
        } else if (!d.window.stopped.load(.acquire) and c.interrupted() == 0) {
            d.failed.store(true, .release);
        }
        return null;
    }

    fn join(self: *Decoding, stop: bool) void {
        if (!self.running) return;
        if (stop) self.window.stopped.store(true, .release);
        stage_join(a.MAX_JOBS - 1);
        self.running = false;
    }
};
var decoding: Decoding = .{};

fn acquire(plan: *const a.Plan, archive: Str, asset: *const a.Asset, native: bool, first: bool, target: Str) bool {
    checkTransfer();
    a.report_phase(if (archive != null) a.VERIFY_ERROR else a.DOWNLOAD_ERROR);
    a.ui_phase(if (archive != null) a.READ_ARCHIVE else a.DOWNLOAD, asset.size);
    mapped = asset.size;
    if (!first) {
        if (pipeline.take(plan, &tmp, asset, &payload_path)) |handle| {
            fd = handle;
            checkTransfer();
            if (fd < 0) transferFailure("cannot read downloaded component");
            buf = stage_map(fd, mapped, false);
            if (buf == null) transferFailure("cannot map downloaded component");
            return false;
        }
    }
    events.begin(if (archive != null) .read else .download, asset, mapped);
    if (first and !pipeline.start(plan, &tmp)) transferFailure("cannot start downloads");
    _ = c.snprintf(&payload_path, payload_path.len, "%s/payload", &tmp);
    fd = stage_open_payload(if (native) &native_path else &payload_path);
    if (fd < 0 or (!native and !c.isWindows() and c.unlink(&payload_path) != 0) or ftruncate(fd, @intCast(mapped)) != 0) transferFailure("cannot allocate payload");
    buf = stage_map(fd, mapped, true);
    if (buf == null) transferFailure("cannot map payload");
    checkTransfer();
    var hasher = artifact.Hasher.init(asset, 0);
    const overlap = target != null and asset.chunk_start != 0 and mapped > a.chunk_size and jobs >= 2;
    if (overlap) {
        if (mkdir(target, 0o700) != 0) transferFailure("cannot create staging tree");
        decoding.asset = asset;
        decoding.target = target;
        decoding.window = .{ .pins = r.chunks[asset.chunk_start - 1 ..] };
        if (!stage_start(a.MAX_JOBS - 1, Decoding.worker)) transferFailure("cannot start extraction");
        decoding.running = true;
        hasher.window = &decoding.window;
    }
    const problem: ?Str = if (archive != null)
        pipeline.readLocal(archive, buf[0..mapped], null, &hasher)
    else if (!fetch.fetch(asset, buf, &hasher)) "download failed" else null;
    if (problem) |reason| {
        if (overlap and hasher.failed and c.interrupted() == 0) {
            a.report_phase(a.VERIFY_ERROR);
            events.fail(.verify, asset, .verify);
            transferFailure("archive chunk digest failed");
        }
        transferFailure(reason);
    }
    events.complete(if (archive != null) .read else .download, asset);
    checkTransfer();
    a.report_phase(a.VERIFY_ERROR);
    if (!overlap) a.ui_phase(a.VERIFY, mapped);
    if (hasher.finish()) |reason| {
        events.fail(.verify, asset, .verify);
        transferFailure(reason);
    }
    decoding.join(false);
    checkTransfer();
    if (!overlap) a.ui_update(mapped);
    return overlap;
}
fn preserve(asset: *const a.Asset) void {
    const url = c.span(&asset.url)["https://".len..];
    const path = url[0 .. mem.findAny(u8, url, "?#") orelse url.len];
    const basename = path[(mem.findScalarLast(u8, path, '/') orelse transferFailure("no archive filename")) + 1 ..];
    var filename: [256]u8 = undefined;
    const name = std.fmt.bufPrintZ(&filename, "{s}", .{basename}) catch transferFailure("archive filename too long");
    if (!a.token(name.ptr) or !std.ascii.isAlphanumeric(name[0]) or !@import("path.zig").archivePath(name)) transferFailure("unsafe archive filename");
    const out = os.os_create_exclusive(name.ptr, 0o600);
    if (out < 0) transferFailure("cannot preserve download in current directory");
    var offset: usize = 0;
    while (offset < mapped and rhun_interrupted() == 0) {
        const n = c.write(out, buf + offset, @min(mapped - offset, 1 << 20));
        if (n < 0 and os.os_errno() == os.EINTR) continue;
        if (n <= 0) break;
        offset += @intCast(n);
    }
    if (c.close(out) != 0 or offset != mapped) {
        _ = removeFile(name.ptr);
        transferFailure("cannot preserve download");
    }
}
fn releasePayload() void {
    if (munmap(buf, mapped) != 0) transferFailure("cannot release archive");
    buf = null;
    const closed = c.close(fd);
    fd = -1;
    if (closed != 0 or (c.isWindows() and !removeFile(&payload_path))) transferFailure("cannot remove staged archive");
}
fn install(plan: *a.Plan, animated: bool, root: Str, saved: *const upgrade.Saved) c_int {
    events.begin(.stage, null, 0);
    a.report_phase(a.INSTALL_ERROR);
    if (!@import("integration.zig").validateLauncher(&plan.integration, root)) failure("missing or invalid launcher executable");
    if (!a.record_install(plan, root)) failure("cannot record installation");
    events.complete(.stage, null);
    a.ui_phase(a.INSTALL, 1);
    // Finish requested integration steps once publication has begun.
    checkInterrupt();
    events.begin(.publish, null, 0);
    if (r.manifest[0] != 0) {
        if (!upgrade.publish(root, plan.prefix, &r.manifest, plan, saved)) failure("cannot publish installation");
    } else if (!absent(plan.prefix) or c.rename(root, plan.prefix) != 0) failure("cannot publish installation");
    events.complete(.publish, null);
    events.begin(.install, null, 0);
    a.ui_finish(true);
    if (animated) _ = c.printf("%s verified\n", digest.algorithms(plan).ptr);
    _ = c.printf("Installed %s %s in %s\n", &r.name, &r.version, plan.prefix);
    for (plan.components[0..plan.component_count], 0..) |asset, i| {
        if (plan.keeping[i]) _ = c.printf("Keeping component %s\n", asset[0].component[0..].ptr);
    }
    a.report_phase(a.INTEGRATION_ERROR);
    if (!a.integration_apply(&plan.integration) or !a.archive_previous(plan)) {
        events.fail(.install, null, .integration);
        _ = c.fprintf(c.stderr(), "The installed files were kept in %s.\n", plan.prefix);
        return 1;
    }
    if (r.launcher[0] != 0) {
        if (plan.integration.add_path) _ = c.printf("Run %s --help to get started.\n", &r.launcher) else _ = c.printf("Run %s/bin/%s --help to get started.\n", plan.prefix, &r.launcher);
    }
    events.complete(.install, null);
    a.report_phase(a.SUCCESS);
    return 0;
}

comptime {
    if (!options.builder) @export(&main, .{ .name = "main" });
}
fn main(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    return run(argv[0..@intCast(argc)], null);
}

// The trusted builder has already authenticated the exact stage, publisher
// and envelope. Consume only its verified release, never the older code.
pub fn runVerified(release: *const a.Release, args: []const [*c]u8) c_int {
    if (!options.builder) @compileError("only the trusted builder can supply a verified release");
    return run(args, release);
}

fn run(args: []const [*c]u8, verified: ?*const a.Release) c_int {
    // Open the requested stream before self-verification, so handled startup
    // failures also produce exactly one result. Full validation follows below.
    var jsonl: ?events.Version = null;
    var actions = false;
    var summary = true;
    for (args[1..]) |arg| {
        if (eq(arg, "--events=jsonl")) jsonl = .v1;
        if (eq(arg, "--events=jsonl-v2")) jsonl = .v2;
        if (eq(arg, "--github-actions")) actions = true;
        if (eq(arg, "--no-summary")) summary = false;
    }
    if (actions or jsonl != null) {
        os_ignore_pipe();
        @import("report.zig").beforeRedirection();
        events.open(jsonl, summary);
    }
    if (options.builder) {
        // Avoid a second, stack-resident Release in the generated C.
        @memcpy(mem.asBytes(&r), mem.asBytes(verified.?));
    } else {
        inspectSelf();
        if (options.macos and ((args.len == 2 and eq(args[1], "--gui")) or ((args.len == 1 or (args.len == 2 and c.strncmp(args[1], "-psn_", 5) == 0)) and bundle()))) return macos_gui(&r);
    }
    var plan = mem.zeroes(a.Plan);
    const app = &plan.app;
    app.release = &r;
    app.signed_stage = options.signed_stage or options.builder;
    events.inspected(app);
    const flags = arguments(args, &plan);
    if (jsonl != flags.jsonl or actions != flags.actions) die("unexpected output flag as option value");
    fetch.github = flags.github;
    fetch.policy = flags.network;
    if (!flags.no_banner) {
        if (app.signed_stage) {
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
        else => {
            const status = execute(&plan, flags);
            if (status == 0) events.outcome(null);
            return status;
        },
    }
    return 0;
}
fn choicesFor(request: selection.Request, system: Str, arch: Str, variant: Str, archive: Str) selection.Candidates {
    var query = request;
    const match = selection.Candidates.match;
    const assets = r.assets[0..r.count];
    const avx2 = stage_avx2();
    if (query.format.len == 0 and archive != null) {
        if (selection.suffix(c.span(archive))) |fmt| {
            query.format = fmt;
            const by_suffix = match(assets, c.span(system), c.span(arch), c.span(variant), avx2, query);
            if (by_suffix.count != 0) return by_suffix;
            query.format = "";
        }
    }
    return match(assets, c.span(system), c.span(arch), c.span(variant), avx2, query);
}

const Host = struct {
    windows: bool,
    mac: bool,
    server: bool = false,

    fn name(self: Host) [:0]const u8 {
        return if (self.windows) "Windows" else if (self.mac) "macOS" else "glibc";
    }

    fn describe(self: Host, storage: []u8, value: u64, detected: bool) [:0]const u8 {
        if (value == 0) return std.fmt.bufPrintZ(storage, "could not detect {s}", .{self.name()}) catch unreachable;
        if (self.windows) {
            const label = if (detected and self.server) "Windows Server" else "Windows";
            return std.fmt.bufPrintZ(storage, "{s} {d}.{d}.{d}", .{ label, value >> 48, (value >> 32) & 0xffff, value & 0xffffffff }) catch unreachable;
        }
        return std.fmt.bufPrintZ(storage, "{s} {d}.{d}", .{ self.name(), value >> 16, value & 0xffff }) catch unreachable;
    }

    fn incompatible(self: Host, required: u64, detected: u64) noreturn {
        const advice = if (self.windows) "Update Windows or choose an older build." else if (self.mac) "Update macOS or choose an older build." else "Use a compatible Linux system or a static build.";
        var need: [64]u8 = undefined;
        var found: [64]u8 = undefined;
        var error_buf: [256]u8 = undefined;
        const message = std.fmt.bufPrintZ(&error_buf, "{s} requires {s} or newer ({s}{s}). {s}", .{
            c.span(&r.name), self.describe(&need, required, false), if (detected == 0) "" else "found ", self.describe(&found, detected, true), advice,
        }) catch die("incompatible host version");
        die(message.ptr);
    }
};

fn blocked(name: []const u8) noreturn {
    var message_buf: [192]u8 = undefined;
    const msg = std.fmt.bufPrintZ(&message_buf, "cannot keep component {s} for this distribution (use --only-base to drop saved components)", .{name}) catch die("unsupported component");
    die(msg.ptr);
}

fn resolve(plan: *a.Plan, f: *Flags, saved: *const upgrade.Saved) void {
    const components = @import("components.zig");
    var closure = components.Closure{};
    const requested = f.components;
    const archives = plan.component_archives;
    const count = plan.component_count;
    if (f.only_base and count != 0) die("--only-base conflicts with --with-NAME");
    if (!f.only_base) for (saved.names[0..saved.count]) |*prior| {
        const name = mem.sliceTo(prior, 0);
        if (!components.concrete(&r, name) or !closure.include(&r, name)) blocked(name);
    };
    for (requested[0..count], 0..) |name, i| {
        if (!closure.include(&r, name)) die("unsupported component for selected distribution or too many components");
        if (archives[i] != null and !components.concrete(&r, name)) die("component groups have no archive");
    }
    plan.component_count = closure.count;
    for (closure.names[0..closure.count], 0..) |name, i| {
        f.components[i] = name;
        plan.component_archives[i] = null;
        for (requested[0..count], 0..) |item, j| {
            if (!mem.eql(u8, name, item)) continue;
            plan.requested[i] = true;
            plan.component_archives[i] = archives[j];
        }
        for (saved.names[0..saved.count]) |*prior| {
            if (mem.eql(u8, name, mem.sliceTo(prior, 0))) plan.keeping[i] = true;
        }
    }
    if (f.pins.count != 0 or (f.request.digest.len != 0 and plan.component_count != 0)) {
        if (!f.pins.covers(f.components[0..plan.component_count]))
            die("pin the base with --install-digest and every requested component with --component-digest");
    }
}

fn execute(plan: *a.Plan, flags: Flags) c_int {
    var f = flags;
    const app = &plan.app;
    const mode = f.mode;
    const system: Str = if (c.isWindows()) "windows" else if (c.isXnu()) "macos" else if (c.isLinux()) "linux" else "unsupported";
    const arch: Str = if (c.isAmd64()) "amd64" else "arm64";
    if (plan.interactive) a.check_terminal(plan);
    if (!a.transport_configure(f.proxy, f.no_proxy)) die("invalid proxy options (use --proxy http[s]://host[:port] or --no-proxy)");
    const readonly = mode == .files or mode == .verify_only;
    var request = f.request;
    var host = Host{ .windows = c.isWindows(), .mac = c.isXnu() };
    if (!mem.eql(u8, request.libc, "musl")) {
        for (r.assets[0..r.count]) |*asset| {
            if (!eq(&asset.os, system) or !eq(&asset.arch, arch) or !eq(&asset.flavor, f.variant)) continue;
            if (asset.requirement[0] == 0 or eq(&asset.requirement, "musl")) continue;
            request.host_version = if (host.windows) os.os_windows_version(&host.server) else if (host.mac) selection.hostMacOS() else selection.hostGlibc();
            if (f.trace) {
                var description: [64]u8 = undefined;
                _ = c.fprintf(c.stderr(), "Host %s\n", host.describe(&description, request.host_version, true).ptr);
            }
            break;
        }
    }
    const choices = choicesFor(request, system, arch, f.variant, plan.archive);
    if (choices.count == 0 and choices.required_version != 0) host.incompatible(choices.required_version, request.host_version);
    const offline = f.network.constrained() or f.pins.count != 0 or f.request.digest.len != 0 or mode == .plan or mode == .preview or plan.archive != null or plan.interactive or f.tool_cache or r.release_repository[0] != 0;
    var mbps = f.mbps;
    if (choices.count > 1 and mbps == 0) {
        os_ignore_pipe();
        mbps = if (offline) 100 else a.sample_mbps(choices.pick(100, jobs).?);
    }
    const best = choices.pick(mbps, jobs) orelse die(if (request.digest.len != 0) "pinned digest does not match a compatible distribution" else "unsupported host or variant, libc or format (see --help)");
    if (f.debug or f.trace) _ = c.fprintf(c.stderr(), "Selected %s-%s %s %s %s (%llu bytes), %d workers\n", system, arch, &best.flavor, &best.requirement, &best.format, best.size, jobs);
    var dest: [901]u8 = undefined;
    var saved = upgrade.Saved{};
    // Resolve saved selections before verification. Report destination errors
    // only after recording the release verification result for CI.
    var destination_error: ?Str = null;
    if (!readonly and !a.native_asset(best) and mode != .preview) {
        destination_error = destination(plan, &dest, f.variant);
        if (destination_error == null and r.manifest[0] != 0) {
            saved.load(plan.prefix, &r.manifest) catch {
                saved = .{};
                destination_error = "invalid or unsafe ownership manifest or destination";
            };
        }
    }
    resolve(plan, &f, &saved);
    for (f.components[0..plan.component_count], 0..) |component, i| {
        request.component = component;
        request.digest = f.pins.get(component) orelse "";
        if (c.isLinux()) request.libc = if (best.requirement[0] == 'g') "glibc" else c.span(&best.requirement);
        const archive = plan.component_archives[i];
        if (plan.keeping[i] and plan.archive != null and archive == null) blocked(component);
        if ((plan.archive == null) != (archive == null)) die("supply --archive FILE and --with-NAME=FILE together for an offline installation");
        const candidates = choicesFor(request, system, arch, f.variant, archive);
        if (plan.keeping[i] and candidates.count == 0) blocked(component);
        if (mbps == 0 and !offline and candidates.count > 1) {
            os_ignore_pipe();
            mbps = a.sample_mbps(candidates.pick(100, jobs).?);
        }
        plan.components[i] = candidates.pick(if (mbps == 0) 100 else mbps, jobs) orelse die(if (request.digest.len != 0) "pinned digest does not match a compatible component" else "unsupported component for selected distribution");
    }
    const native = a.native_asset(best);
    if (native and f.network.strict_ci) die("--strict-ci requires a portable archive");
    if (f.allow_native and !native) die("--allow-native requires a native distribution");
    if (native) {
        if (!options.signed_stage) die("native installers require a signed descriptor");
        if (plan.preserve) die("--preserve-installer requires a portable archive");
        if (plan.prefix != null or plan.integration.add_path or plan.integration.reg or plan.integration.shell != null or mode == .files or f.mbps != 0) die("ZIP options do not apply to native installers (see --help)");
        if (mode == .install and !f.allow_native) die("review --plan first, then use --allow-native to open the graphical installer");
    }
    if (native and (events.enabled() or f.tool_cache)) die("machine output and tool caching require a portable archive");
    app.asset = best;
    app.jobs = jobs;
    if (r.release_repository[0] != 0) {
        if (!immutable.selected(plan)) rejectRelease("selected archive does not match the GitHub release attestation");
        if (!f.no_banner) _ = c.fprintf(c.stderr(), "GitHub release verified for %s @ %s\n", &r.release_repository, &r.release_tag);
    }
    events.release(if (r.release_repository[0] != 0) .verified else .absent);
    if (!f.network.selected(plan)) die("selected archive origin is not allowed by --allow-origin");
    if (destination_error == null and f.tool_cache) @import("tool_cache.zig").prepare(plan);
    events.selected(plan, f.tool_cache);
    if (destination_error) |reason| die(reason);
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

    if (readonly or native) {
        verificationDirectory(native, best);
        if (readonly) app.plain = true;
        _ = a.ui_start(app.*);
    } else {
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
        if (!animated and !plan.interactive and !events.enabled()) a.describe(plan, false);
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
    os_ignore_pipe();
    var root: [1100]u8 = undefined;
    _ = c.snprintf(&root, root.len, "%s/tree", &tmp);
    for (0..plan.component_count + 1) |i| {
        const asset: *const a.Asset = if (i == 0) best else plan.components[i - 1];
        const archive = if (i == 0) plan.archive else plan.component_archives[i - 1];
        if (i != 0) @import("ui.zig").component(asset);
        if (f.trace) _ = c.fprintf(c.stderr(), "Archive %zu of %zu | %s %s | backend %s\n", i + 1, plan.component_count + 1, digest.label(asset), &asset.sha, artifact.artifact_backend(asset.blake3));
        if (f.trace and (eq(&asset.format, "zip") or eq(&asset.format, "store"))) @import("unpack.zig").traceZip();
        var tree: [1100]u8 = undefined;
        _ = c.snprintf(&tree, tree.len, "%s/component-%zu", &tmp, i);
        const target: Str = if (i == 0) &root else &tree;
        const extracted = acquire(plan, archive, asset, native, i == 0, if (app.signed_stage and !readonly and !native) target else null);
        checkTransfer();
        if (archive == null and !native) @import("tool_cache.zig").store(asset, buf[0..mapped]);
        if (options.signed_stage and native) return handoff(best, readonly);
        pipeline.reclaim();
        checkTransfer();
        if (readonly) {
            if (!a.unpack(buf, asset.size, null, asset, mode == .files)) transferFailure("invalid archive or inventory mismatch");
            checkTransfer();
            const codec: Str = if (eq(&asset.format, "tgz")) "TGZ" else if (eq(&asset.format, "txz")) "TXZ" else if (eq(&asset.format, "tzst")) "TZST" else "ZIP";
            _ = c.fprintf(c.stderr(), "%s and %s inventory verified\n", digest.label(asset), codec);
        } else {
            if (!animated and !events.enabled()) {
                _ = c.printf("%s verified\n", digest.label(asset));
                _ = c.fflush(c.stdout());
            }
            a.report_phase(a.EXTRACT_ERROR);
            if (!extracted) {
                events.begin(.extract, asset, asset.expanded);
                if (mkdir(target, 0o700) != 0 or !a.unpack(buf, asset.size, target, asset, false)) transferFailure("invalid archive or extraction error");
                events.complete(.extract, asset);
            }
            checkTransfer();
            if (i != 0) {
                events.begin(.overlay, asset, 0);
                if (!upgrade.overlay(&root, target)) transferFailure("component overlay conflict");
                events.complete(.overlay, asset);
            }
        }
        if (plan.preserve) preserve(asset);
        releasePayload();
    }
    if (pipeline.finish()) |reason| failure(reason);
    checkInterrupt();
    if (readonly) return @intFromBool(c.fflush(c.stdout()) != 0 or c.ferror(c.stdout()) != 0);
    return install(plan, animated, &root, &saved);
}
