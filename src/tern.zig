// One serialized, noninteractive Tern Surface Protocol v1 flow.
// See https://docs.stencil.so/tern/protocol/
const std = @import("std");
const c = @import("libc.zig");
const terminal = @import("terminal.zig");
const Str = [*c]const u8;

extern fn ui_probe_begin() bool;
extern fn ui_probe_end() bool;
extern fn ui_poll(timeout_ms: c_int) c_int;

const hello = @import("hello.zig");
const apc = hello.apc;
const st = "\x1b\\";
const close = apc ++ "x;{\"id\":\"installer\",\"keep\":true}" ++ st;
var sequence: u32 = 0;

fn nowMillis() i64 {
    return @intFromFloat(c.seconds() * 1000);
}

// Tern answers hello before the primary device attributes reply. Consume
// both before handing input back. Never print received bytes.
fn query(reply: []u8) ?[]const u8 {
    const probe = apc ++ "q;{\"q\":\"hello\",\"v\":[1],\"app\":\"installer\"}" ++ st ++ "\x1b[c";
    if (ui_poll(0) != 0 or c.write(2, probe, probe.len) != probe.len) return null;
    const deadline = nowMillis() + 350;
    for (reply, 0..) |*byte, index| {
        const timeout = deadline - nowMillis();
        if (timeout <= 0 or ui_poll(@intCast(timeout)) != 1) return null;
        // A block read could swallow keystrokes queued after DA1.
        if (c.read(0, byte, 1) != 1) return null;
        if (byte.* != 'c') continue;
        const data = reply[0 .. index + 1];
        const da = std.mem.find(u8, data, "\x1b[?") orelse continue;
        if (!std.mem.endsWith(u8, data[0..da], st)) return null;
        return data[0 .. da - st.len];
    }
    return null;
}

fn negotiate(reply: []u8) ?[]const u8 {
    if (c.isatty(0) == 0 or c.isatty(1) == 0 or c.isatty(2) == 0 or !terminal.ui_tty(false)) return null;
    if (!ui_probe_begin()) return null;
    const result = query(reply);
    if (!ui_probe_end()) return null;
    return result;
}

fn frame(comptime ops: []const u8, args: anytype) void {
    const prefix = apc ++ "f;{\"sf\":\"installer\",\"s\":%u,\"ops\":[";
    sequence += 1;
    _ = @call(.auto, c.fprintf, .{ c.stderr(), prefix ++ ops ++ "]}" ++ st, sequence } ++ args);
}

fn open(name: Str, version: Str, rgb: [*c]const c_uint, document: bool) bool {
    if (sequence != 0 or !terminal.canProbeTern() or
        !hello.label(c.span(name), 64) or !hello.label(c.span(version), 48)) return false;

    var reply: [8192]u8 = undefined;
    const caps = hello.parse(negotiate(&reply) orelse return false, document) catch return false;
    // listen:false means the terminal never sends events or frame acks.
    const font: Str = if (caps.font) ",\"font\":\"sans\"" else "";
    _ = c.fprintf(c.stderr(), apc ++ "o;{\"id\":\"installer\",\"mode\":\"flow\",\"role\":\"installer.install\",\"listen\":false%s}" ++ st, font);
    if (caps.styles) {
        const css =
            \\s;{"sf":"installer","name":"brand","css":"[data-role='brand']{color:#%06x;font-weight:600}[data-role='flag']{font-family:monospace;min-width:204px;color:#%06x}[data-role='title']{font-size:18px;font-weight:700;color:#%06x}.sf.sf-progress .track .fill{background:linear-gradient(90deg,#%06x,#%06x,#%06x)}"}
        ;
        _ = c.fprintf(c.stderr(), apc ++ css ++ st, rgb[1] & 0xffffff, rgb[2] & 0xffffff, rgb[0] & 0xffffff, rgb[0] & 0xffffff, rgb[1] & 0xffffff, rgb[2] & 0xffffff);
    }
    if (document) {
        frame(
            \\["add","main","installer",null,{"id":"main","k":"col","p":{"gap":"xs"}}]
        , .{});
    } else {
        frame(
            \\["add","main","installer",null,{"id":"main","k":"col","c":[{"id":"head","k":"row","p":{"align":"center","gap":"sm"},"c":[{"id":"name","k":"text","p":{"text":"%s","role":"brand"}},{"id":"release","k":"text","p":{"text":"%s","tone":"muted","grow":1}},{"id":"activity","k":"spinner","p":{"style":"orbit","label":"Preparing"}}]},{"id":"bar","k":"progress"}]}]
        , .{ name, version });
    }
    return true;
}

pub export fn tern_open(name: Str, version: Str, rgb: [*c]const c_uint) bool {
    return open(name, version, rgb, false);
}

pub export fn tern_progress(phase: Str, completed: usize, total: usize) void {
    if (sequence == 0 or !hello.label(c.span(phase), 48)) return;
    if (total == 0) {
        frame(
            \\["set","activity",{"label":"%s"}],["set","bar",{"value":null,"label":""}]
        , .{phase});
        return;
    }
    const done = @min(completed, total);
    const p: u32 = @intFromFloat(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)) * 10000);
    var detail: [80]u8 = undefined;
    if (c.eq(phase, "Extracting")) {
        _ = c.snprintf(&detail, detail.len, "%zu / %zu entries", done, total);
    } else if (total >= 1048576) {
        _ = c.snprintf(&detail, detail.len, "%zu / %zu MiB", done >> 20, total >> 20);
    } else {
        _ = c.snprintf(&detail, detail.len, "%u%%", p / 100);
    }
    frame(
        \\["set","activity",{"label":"%s"}],["set","bar",{"value":%u.%04u,"label":"%s"}]
    , .{ phase, p / 10000, p % 10000, &detail });
}

pub export fn tern_close(success: bool) void {
    if (sequence == 0) return;
    const result: Str = if (success) "Complete" else "Failed";
    const tone: Str = if (success) "success" else "error";
    frame(
        \\["del","activity"],["del","bar"],["add","result","head",null,{"id":"result","k":"text","p":{"text":"%s","tone":"%s"}}]
    , .{ result, tone });
    tern_end_help();
}

pub export fn tern_help(name: Str, version: Str, rgb: [*c]const c_uint) bool {
    return open(name, version, rgb, true);
}

pub export fn tern_option(key: Str, value: Str) void {
    if (sequence == 0 or !hello.safeText(c.span(key), 128) or !hello.safeText(c.span(value), 256)) return;
    const n = sequence + 1;
    const role: Str = if (value[0] != 0) "flag" else if (n == 2) "title" else "brand";
    frame(
        \\["add","row%u","main",null,{"id":"row%u","k":"row","p":{"gap":"sm"},"c":[{"id":"key%u","k":"text","p":{"text":"%s","role":"%s"}},{"id":"val%u","k":"text","p":{"text":"%s","grow":1}}]}]
    , .{ n, n, n, key, role, n, value });
}

pub export fn tern_end_help() void {
    if (sequence != 0) _ = c.fputs(close, c.stderr());
    sequence = 0;
}
