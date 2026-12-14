// A fixed set of operations per signed archive, serialized across the range,
// prefetch and extraction workers. No URL, path or free text enters this API.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const actions = @import("actions.zig");
extern fn ui_lock() void;
extern fn ui_unlock() void;
extern fn rhun_machine_output(bool) ?*anyopaque;
extern fn atexit(*const fn () callconv(.c) void) c_int;

pub const Kind = enum { start, progress, complete, failure, result };
pub const Phase = enum { download, read, verify, extract, overlay, install };
pub const Category = enum { setup, download, read, verify, extract, overlay, install, integration, cancelled };
pub const Event = struct {
    kind: Kind,
    id: usize,
    phase: Phase,
    component: []const u8,
    elapsed_ms: u64,
    duration_ms: u64,
    bytes: usize,
    total: usize,
    category: ?Category = null,
};

var stream: ?*anyopaque = null;
var github = false;
var epoch: f64 = 0;
var result: ?Category = null;
var success = false;
var summary = true;

pub fn enabled() bool {
    return stream != null;
}
pub fn output() ?*anyopaque {
    return stream;
}
pub fn open(use_actions: bool, summarize: bool) void {
    epoch = c.seconds();
    github = use_actions;
    summary = summarize;
    stream = rhun_machine_output(github) orelse a.die("cannot open installation event stream");
    if (github) actions.configure(summary);
    if (atexit(finish) != 0) a.die("cannot register event stream cleanup");
}
pub fn selected(plan: *const a.Plan) void {
    if (!enabled()) return;
    slots[0].asset = plan.app.asset;
    for (plan.components[0..plan.component_count], 1..) |ptr, i| slots[i].asset = ptr;
    if (github) actions.init(plan, summary);
}

fn now() u64 {
    return @intFromFloat(@max(0, c.seconds() - epoch) * 1000);
}
fn emit(e: Event) void {
    if (github) {
        if (e.kind != .progress) actions.onEvent(e);
    } else {
        // Component identifiers are restricted to ASCII letters, digits, ._-.
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{{\"v\":1,\"event\":\"{s}\",\"op_id\":{d},\"phase\":\"{s}\",\"component\":\"{s}\",\"elapsed_ms\":{d},\"duration_ms\":{d},\"bytes\":{d},\"total\":{d},\"ok\":{s},\"error\":{s}{s}{s}}}\n", .{
            @tagName(e.kind),                                                                                      e.id,                                 @tagName(e.phase),                           e.component,                          e.elapsed_ms, e.duration_ms, e.bytes, e.total,
            if (e.category != null) "false" else if (e.kind == .complete or e.kind == .result) "true" else "null", if (e.category != null) "\"" else "", if (e.category) |v| @tagName(v) else "null", if (e.category != null) "\"" else "",
        }) catch unreachable;
        _ = c.fwrite(line.ptr, 1, line.len, stream);
    }
    _ = c.fflush(stream);
}
const Operation = struct {
    asset: ?*const a.Asset = null,
    active: bool = false,
    id: usize = 0,
    phase: Phase = .install,
    start_ms: u64 = 0,
    last_ms: ?u64 = null,
    bytes: usize = 0,
    total: usize = 0,

    fn send(self: *Operation, kind: Kind, ms: u64, category: ?Category) void {
        const component = if (self.asset) |asset| (if (asset.component[0] == 0) "base" else c.span(&asset.component)) else "";
        emit(.{ .id = self.id, .kind = kind, .phase = self.phase, .component = component, .elapsed_ms = ms, .duration_ms = ms -| self.start_ms, .bytes = self.bytes, .total = self.total, .category = category });
    }
};
var slots: [65]Operation = @splat(.{});
fn operation(asset: ?*const a.Asset) *Operation {
    if (asset == null) return &slots[64];
    for (&slots) |*op| if (op.asset == asset) return op;
    unreachable;
}
pub fn begin(phase: Phase, asset: ?*const a.Asset, total: usize) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    const op = operation(asset);
    const index = (@intFromPtr(op) - @intFromPtr(&slots)) / @sizeOf(Operation);
    op.* = .{ .asset = asset, .active = true, .id = index * 6 + @as(usize, @intFromEnum(phase)) + 1, .phase = phase, .start_ms = now(), .total = total };
    op.send(.start, op.start_ms, null);
}
pub fn progress(phase: Phase, asset: *const a.Asset, n: usize) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    const op = operation(asset);
    if (!op.active or op.phase != phase or n <= op.bytes) return;
    op.bytes = n;
    if (github) return;
    const ms = now();
    if (op.last_ms) |last| if (ms -| last < 100) return;
    op.last_ms = ms;
    op.send(.progress, ms, null);
}
pub fn complete(phase: Phase, asset: ?*const a.Asset) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    const op = operation(asset);
    if (op.phase != phase or !op.active) return;
    if (op.total != 0) op.bytes = op.total;
    op.send(.complete, now(), null);
    op.active = false;
}
pub fn fail(phase: Phase, asset: ?*const a.Asset, category: Category) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    if (result == null) result = category;
    const op = operation(asset);
    if (op.phase != phase or !op.active) return;
    op.send(.failure, now(), category);
    op.active = false;
}
pub fn outcome(category: ?Category) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    if (category == null) success = true else if (result == null) {
        result = category;
    }
}
// Runs after staging cleanup and worker joins, including on die()/exit().
fn finish() callconv(.c) void {
    const ms = now();
    for (&slots) |*op| {
        if (!op.active) continue;
        const category: Category = if (result != null) .cancelled else switch (op.phase) {
            inline else => |phase| @field(Category, @tagName(phase)),
        };
        if (result == null) result = category;
        op.send(.failure, ms, category);
    }
    if (!success and result == null) result = .setup;
    emit(.{ .kind = .result, .id = 0, .phase = .install, .component = "", .elapsed_ms = ms, .duration_ms = ms, .bytes = 0, .total = 0, .category = result });
    _ = c.fclose(stream);
}
