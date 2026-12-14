// Send at most one aggregate record. Never persist consent, identifiers or
// retries. Keep all network calls and terminal I/O outside signal handlers.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const Str = [*c]const u8;
const is = std.ascii.eqlIgnoreCase;

fn yes(v: []const u8) bool {
    return is(v, "1") or is(v, "on") or is(v, "true") or is(v, "yes");
}
fn veto(v: []const u8) bool {
    return v.len > 0 and !is(v, "0") and !is(v, "off") and !is(v, "no") and !is(v, "false");
}

// Machine output redirects the standard descriptors before argument parsing.
// Keep the original terminal policy without enabling interactive prompts.
var original_terminal: ?bool = null;
fn terminalAttached() bool {
    return c.isatty(2) != 0 and c.isatty(1) != 0;
}
pub fn beforeRedirection() void {
    original_terminal = terminalAttached();
}

pub export fn report_policy(raw: [*c]a.Plan, allow: bool, opt_out: bool) void {
    const p: *a.Plan = raw;
    const release: *const a.Release = p.app.release;
    p.report_success = false;
    p.report_failure = false;
    p.ask_failure = false;
    const pref = c.span(c.getenv("INSTALLER_TELEMETRY"));
    const legacy = c.span(c.getenv("RHUN_TELEMETRY"));
    if (opt_out or veto(c.span(c.getenv("DO_NOT_TRACK"))) or veto(c.span(c.getenv("OTEL_SDK_DISABLED"))) or
        (pref.len > 0 and !yes(pref)) or (legacy.len > 0 and !yes(legacy))) return;
    if (release.endpoint[0] == 0) {
        if (allow) a.die("this installer was built without telemetry");
        return;
    }
    const explicit = allow or yes(pref) or yes(legacy);
    if (p.archive != null and !explicit) return;
    p.report_success = explicit or release.opt_out;
    const terminal = original_terminal orelse terminalAttached();
    p.ask_failure = release.interactive and release.questions[a.REPORT][0] != 0 and a.prompt_supported(p);
    // A person at a terminal never implicitly consents to sending failures.
    p.report_failure = p.report_success and !p.ask_failure and (!terminal or explicit);
}

pub export fn failure_policy(p: [*c]const a.Plan) Str {
    return if (p.*.ask_failure) "ask" else if (p.*.report_failure) "send" else "off";
}

fn millis() i64 {
    return @intFromFloat(c.seconds() * 1000);
}

// A fixed-size, fully initialized message. No pointers or padding cross the
// pipe, and the reader checks both the length and exit status before use.
const Result = extern struct {
    outcome: a.Outcome = a.SETUP_ERROR,
    reserved: u32 = 0,
    download_ms: i64 = 0,
};
var channel: c_int = -1;
var result: Result = .{};
var transfer_start: i64 = 0;

pub export fn report_phase(outcome: a.Outcome) void {
    if (channel < 0) return;
    if (result.outcome == a.DOWNLOAD_ERROR) result.download_ms = millis() - transfer_start;
    if (outcome == a.DOWNLOAD_ERROR) transfer_start = millis();
    result.outcome = outcome;
}

fn finish() callconv(.c) void {
    if (channel < 0) return;
    if (result.outcome == a.DOWNLOAD_ERROR) result.download_ms = millis() - transfer_start;
    while (c.write(channel, &result, @sizeOf(Result)) < 0 and os.os_errno() == os.EINTR) {}
    _ = c.close(channel);
    channel = -1;
}

fn bucket(ms: i64) i64 {
    const bounded = std.math.clamp(ms, 0, 3_600_000);
    return @divTrunc(bounded + 99, 100) * 100;
}

extern fn os_release([*c]u8, usize) bool;
extern fn time(?*i64) i64;

// Do not transmit kernel build identifiers or host-specific suffixes.
fn osVersion(buf: []u8) []const u8 {
    var raw: [256]u8 = undefined;
    if (!os_release(&raw, raw.len)) return "unknown";
    const release = c.span(&raw);
    const dot = std.mem.findScalar(u8, release, '.') orelse return "unknown";
    if (dot == 0 or dot > 4) return "unknown";
    for (release[0..dot]) |ch| if (!std.ascii.isDigit(ch)) return "unknown";
    var end = dot + 1;
    while (end < release.len and std.ascii.isDigit(release[end])) end += 1;
    if (end == dot + 1 or end > dot + 5) return "unknown";
    const major = std.fmt.parseUnsigned(u16, release[0..dot], 10) catch return "unknown";
    const minor = std.fmt.parseUnsigned(u16, release[dot + 1 .. end], 10) catch return "unknown";
    return std.fmt.bufPrint(buf, "{d}.{d}", .{ major, minor }) catch "unknown";
}

const Attribute = struct {
    key: []const u8,
    value: struct {
        stringValue: ?[]const u8 = null,
        boolValue: ?bool = null,
        intValue: ?[]const u8 = null,
    },
};

const categories = [_][*:0]const u8{ "setup", "download", "verify", "extract", "install", "integration", "crash" };

fn sendReport(p: *const a.Plan, final: Result, elapsed: i64) void {
    const ok = final.outcome == a.SUCCESS;
    if (ok and !p.report_success) return;
    if (!ok) {
        if (final.outcome >= categories.len) return;
        if (p.ask_failure) {
            if (!a.report_consent(p, categories[final.outcome])) return;
        } else if (!p.report_failure) return;
    }
    const release: *const a.Release = p.app.release;
    const asset: *const a.Asset = p.app.asset;
    var version: [16]u8 = undefined;
    const metadata = [_]Attribute{
        .{ .key = "service.name", .value = .{ .stringValue = c.span(&release.name) } },
        .{ .key = "service.version", .value = .{ .stringValue = c.span(&release.version) } },
        .{ .key = "os.type", .value = .{ .stringValue = c.span(&asset.os) } },
        .{ .key = "os.version", .value = .{ .stringValue = osVersion(&version) } },
    };
    // A GUI handoff cannot establish what the user ultimately installed.
    const handoff = a.native_asset(asset);
    const event: []const u8 = if (handoff) "handoff" else "install";
    var body: [32]u8 = undefined;
    var stamp: [32]u8 = undefined;
    var total: [16]u8 = undefined;
    var transfer: [16]u8 = undefined;
    const fmt = std.fmt.bufPrint;
    const minute = @divTrunc(time(null), 60) * 60;
    var fields = [_]Attribute{
        .{ .key = if (handoff) "handoff.success" else "install.success", .value = .{ .boolValue = ok } },
        .{ .key = if (handoff) "handoff.duration_ms" else "install.duration_ms", .value = .{
            .intValue = fmt(&total, "{d}", .{bucket(elapsed)}) catch return,
        } },
        .{ .key = "download.duration_ms", .value = .{
            .intValue = fmt(&transfer, "{d}", .{bucket(final.download_ms)}) catch return,
        } },
        .{ .key = "error.type", .value = .{} },
    };
    if (!ok) fields[3].value.stringValue = std.mem.span(categories[final.outcome]);
    const record = .{
        .timeUnixNano = fmt(&stamp, "{d}000000000", .{minute}) catch return,
        .severityNumber = @as(u8, if (ok) 9 else 17),
        .severityText = @as([]const u8, if (ok) "INFO" else "ERROR"),
        .body = .{ .stringValue = fmt(&body, "{s}.{s}", .{ event, if (ok) "success" else "failure" }) catch return },
        .attributes = fields[0..@as(usize, if (ok) 3 else 4)],
    };
    const scope = .{ .scope = .{ .name = "installer" }, .logRecords = .{record} };
    const resource = .{ .resource = .{ .attributes = metadata }, .scopeLogs = .{scope} };
    var json: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&json);
    std.json.Stringify.value(.{ .resourceLogs = .{resource} }, .{ .emit_null_optional_fields = false }, &out) catch return;
    out.writeByte(0) catch return;
    _ = a.transport_post(&release.endpoint, &release.project, &json);
}

extern fn os_handle(c_int, *const fn (c_int) callconv(.c) void) void;
extern fn os_ignore_pipe() void;
extern fn os_cloexec_pipe(*[2]c_int) c_int;
extern fn fork() c_int;
extern fn atexit(*const fn () callconv(.c) void) c_int;

// Windows console interrupts already reach the worker. Only POSIX children
// are signalled by the parent. Keep the handler async-signal-safe.
var worker: c_int = 0;
const target: *volatile c_int = &worker;
fn forward(sig: c_int) callconv(.c) void {
    const pid = target.*;
    if (pid > 0) _ = os.kill(pid, sig);
}

pub export fn report_begin(raw: [*c]const a.Plan) void {
    const p: *const a.Plan = raw;
    if (!p.report_success and !p.report_failure and !p.ask_failure) return;
    var fds: [2]c_int = undefined;
    if (os_cloexec_pipe(&fds) != 0) return;
    _ = c.fflush(null);
    os_ignore_pipe();
    const start = millis();
    const child = fork();
    if (child == 0) {
        _ = c.close(fds[0]);
        channel = fds[1];
        if (atexit(finish) != 0) {
            _ = c.close(channel);
            channel = -1;
        }
        return;
    }
    _ = c.close(fds[1]);
    if (child < 0) {
        _ = c.close(fds[0]);
        return;
    }

    // A launcher waits for us. Stay alive while the child owns an installer
    // or mounted image, even when the user cancels the installation.
    const signals = os.signals();
    if (c.isXnu() or a.native_asset(p.app.asset)) {
        if (!c.isWindows()) target.* = child;
        os_handle(signals.interrupt, forward);
        os_handle(signals.hup, forward);
        os_handle(signals.term, forward);
    }
    var code: c_int = undefined;
    var sig: c_int = undefined;
    while (true) {
        const done = os.os_wait(child, false, &code, &sig);
        if (done < 0 and os.os_errno() == os.EINTR) continue;
        target.* = 0;
        if (done != child) c._Exit(1);
        break;
    }
    var final: Result = .{};
    const size = c.read(fds[0], &final, @sizeOf(Result));
    _ = c.close(fds[0]);
    if (sig != 0) {
        if (sig == signals.segv or sig == signals.abrt or sig == signals.ill or sig == signals.fpe or sig == signals.bus) {
            _ = c.fputs("Installer process crashed.\n", c.stderr());
            sendReport(p, .{ .outcome = a.CRASH }, millis() - start);
        }
        c._Exit(128 + sig);
    }
    if (code < 0) c._Exit(1);
    // User interrupts exit with 128 + signal and aren't reportable failures.
    if (code < 128 and size == @sizeOf(Result) and final.reserved == 0 and
        (final.outcome == a.SUCCESS) == (code == 0)) sendReport(p, final, millis() - start);
    c._Exit(code);
}
