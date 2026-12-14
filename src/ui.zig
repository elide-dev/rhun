// The painter owns frames. Worker threads publish increasing counters without
// waiting for terminal I/O. Phase changes and teardown serialize with drawing.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const terminal = @import("terminal.zig");
const skin = @import("skin.zig");
const tern = @import("tern.zig");

extern fn ui_spawn(a.Worker) bool;
extern fn ui_join() void;
extern fn ui_lock() void;
extern fn ui_unlock() void;

var frame = std.mem.zeroes(a.Frame);
var counter = std.atomic.Value(usize).init(0);
var start: f64 = 0;
var phase_start: f64 = 0;
var active = false;
var running = false;
var native_surface = false;
var ready = false;
var lines: c_int = 0;

fn name(phase: a.Phase) [*c]const u8 {
    const names = [_][*c]const u8{ "Downloading", "Reading", "Verifying", "Extracting", "Installing" };
    return names[phase];
}

fn draw() void {
    const now = c.seconds();
    frame.elapsed = now - start;
    frame.phase_time = now - phase_start;
    const previous = frame.done;
    frame.done = counter.load(.monotonic);
    if (native_surface) {
        if (previous != frame.done) {
            tern.tern_progress(if (frame.retry) "Retrying download" else if (frame.streaming()) "Unpacking" else name(frame.phase), frame.done, frame.total);
        }
        return;
    }
    var updated = frame.term;
    if (terminal.size(2, &updated)) {
        if (lines != 0 and (frame.term.width != updated.width or frame.term.height != updated.height)) {
            // The previous cursor coordinates are no longer safe after reflow.
            _ = c.fputc('\n', c.stderr());
            lines = 0;
        }
        frame.term = updated;
    }
    if (frame.term.width >= 24) lines = skin.paint(&frame, lines);
}

fn animate(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    while (true) {
        _ = c.usleep(62500);
        ui_lock();
        defer ui_unlock();
        if (!running) return null;
        if (ready) draw();
    }
}

pub export fn ui_start(app: a.Presentation) bool {
    if (active) return false;
    frame = std.mem.zeroes(a.Frame);
    frame.app = app;
    frame.skin = skin.choose_skin(app);
    if (app.plain) return false;
    frame.term = terminal.terminal_detect(2);
    if (!frame.term.interactive or frame.term.width < 24) return false;
    const release: *const a.Release = app.release;
    var title: [48]u8 = undefined;
    const preview: [*c]const u8 = if (app.preview) " preview" else "";
    _ = c.snprintf(&title, title.len, "%s%s", &release.name, preview);
    native_surface = tern.tern_open(&title, &release.version, &frame.skin.color);
    start = c.seconds();
    lines = 0;
    ready = false;
    running = true;
    if (!ui_spawn(animate)) {
        if (native_surface) tern.tern_close(false);
        running = false;
        return false;
    }
    active = true;
    return true;
}

pub export fn ui_phase(phase: a.Phase, total: usize) void {
    if (!active) {
        if (frame.app.preview) _ = c.fputs("Preview | ", c.stderr());
        _ = c.fprintf(c.stderr(), "%s\n", name(phase));
        return;
    }
    ui_lock();
    defer ui_unlock();
    if (phase == a.READ_ARCHIVE) frame.local = true;
    frame.retry = ready and frame.phase == a.DOWNLOAD and phase == a.DOWNLOAD;
    frame.phase = phase;
    frame.total = total;
    frame.done = std.math.maxInt(usize);
    counter.store(0, .monotonic);
    phase_start = c.seconds();
    ready = true;
    draw();
}

pub export fn ui_retry() void {
    if (!active) _ = c.fputs("Retrying as a single HTTPS request\n", c.stderr());
    ui_phase(a.DOWNLOAD, frame.app.asset.*.size);
}

pub export fn ui_update(done: usize) void {
    if (!active) return;
    var old = counter.load(.monotonic);
    while (done > old) old = counter.cmpxchgWeak(old, done, .monotonic, .monotonic) orelse return;
}

pub export fn ui_finish(success: bool) void {
    if (!active) return;
    ui_lock();
    running = false;
    if (success and ready) {
        frame.complete = true;
        counter.store(frame.total, .monotonic);
        draw();
    }
    if (native_surface) tern.tern_close(success);
    if (lines != 0) _ = c.fputc('\n', c.stderr());
    ui_unlock();
    ui_join();
    active = false;
}

// No network, payload, or install path is touched by the preview.
pub export fn ui_preview(bytes: usize) void {
    const steps = [_]usize{ 65, 0, 19, 37, 6 };
    const native = a.native_asset(frame.app.asset);
    const end: usize = if (native) a.VERIFY else a.INSTALL;
    for (steps[0 .. end + 1], 0..) |count, phase| {
        if (count == 0) continue;
        const total: usize = switch (phase) {
            a.EXTRACT => 1882,
            a.INSTALL => 1,
            else => bytes,
        };
        ui_phase(@intCast(phase), total);
        if (active) {
            for (1..count + 1) |i| {
                _ = c.usleep(32000);
                ui_update(total / count * i + total % count * i / count);
            }
        }
    }
    ui_finish(true);
    if (native) _ = c.puts("Preview | Check native publisher and open graphical installer");
    _ = c.puts("Preview complete. No files installed.");
}

pub fn component(asset: *const a.Asset) void {
    if (!active) {
        _ = c.fprintf(c.stderr(), "Component %s\n", &asset.component);
        frame.app.asset = asset;
        return;
    }
    ui_lock();
    defer ui_unlock();
    ready = false;
    frame.app.asset = asset;
}
