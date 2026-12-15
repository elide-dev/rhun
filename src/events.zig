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

pub const Version = enum(u8) { v1 = 1, v2 = 2 };
pub const Kind = enum { selection, start, progress, complete, failure, result };
pub const Phase = enum { download, read, verify, extract, overlay, install, stage, publish, cleanup };
pub const Category = enum { setup, download, read, verify, extract, overlay, install, integration, cancelled };
pub const ReleaseStatus = enum { unchecked, absent, rejected, verified };
pub const TransportError = enum { configuration, policy, tls, http, response, network };
pub const Transfer = struct {
    transfer_mode: enum { none, read, full, ranges } = .none,
    range_count: usize = 0,
    retries: u8 = 0,
    transport_error: ?TransportError = null,
};
const Selection = struct {
    format: []const u8,
    digest_algorithm: enum { sha256, blake3 },
    jobs: c_int,
    source: enum { github, cdn, local, cache },
};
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
    hash_us: ?u64 = null,
    selection: ?Selection = null,
    transfer: ?Transfer = null,
};

var stream: ?*anyopaque = null;
var github = false;
var version: ?Version = null;
var release_status: ReleaseStatus = .unchecked;
var trusted_attestation = false;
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
pub fn open(schema: ?Version, summarize: bool) void {
    epoch = c.seconds();
    version = schema;
    github = schema == null;
    summary = summarize;
    stream = rhun_machine_output(github) orelse a.die("cannot open installation event stream");
    if (github) actions.configure(summary);
    if (atexit(finish) != 0) a.die("cannot register event stream cleanup");
}
pub fn inspected(app: *const a.Presentation) void {
    trusted_attestation = app.signed_stage and app.release[0].attested;
}
pub fn release(status: ReleaseStatus) void {
    release_status = status;
}

// Selection is metadata for the forthcoming read/download, with the same
// operation ID. It does not open a span. A setup failure can precede start.
pub fn selected(plan: *const a.Plan, tool_cache: bool) void {
    if (!enabled()) return;
    assets[0] = plan.app.asset;
    for (plan.components[0..plan.component_count], 1..) |ptr, i| assets[i] = ptr;
    if (github) actions.init(plan, summary);
    if (version != .v2) return;
    for (assets[0 .. plan.component_count + 1], 0..) |ptr, i| {
        const asset = ptr.?;
        const archive = if (i == 0) plan.archive else plan.component_archives[i - 1];
        const phase: Phase = if (archive != null) .read else .download;
        const url = @import("fetch.zig").assetUrl(asset);
        emit(.{
            .id = operation(phase, asset).id(),
            .kind = .selection,
            .phase = phase,
            .component = identifier(asset),
            .elapsed_ms = now(),
            .duration_ms = 0,
            .bytes = 0,
            .total = asset.size,
            .selection = .{
                .format = c.span(&asset.format),
                .digest_algorithm = if (asset.blake3) .blake3 else .sha256,
                .jobs = plan.app.jobs,
                .source = if (archive != null)
                    (if (tool_cache) .cache else .local)
                else if (@import("github.zig").kind(c.span(url)) != null) .github else .cdn,
            },
        });
    }
}

fn now() u64 {
    return @intFromFloat(@max(0, c.seconds() - epoch) * 1000);
}
fn identifier(asset: *const a.Asset) []const u8 {
    return if (asset.component[0] == 0) "base" else c.span(&asset.component);
}
fn fields(json: *std.json.Stringify, value: anytype) !void {
    inline for (std.meta.fields(@TypeOf(value))) |field| {
        try json.objectField(field.name);
        try json.write(@field(value, field.name));
    }
}
fn writeJson(e: Event) !void {
    // All text is either a fixed enum or a bounded descriptor identifier.
    var buf: [768]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    var json = std.json.Stringify{ .writer = &out };
    const ok: ?bool = if (e.category != null) false else if (e.kind == .complete or e.kind == .result) true else null;
    try json.beginObject();
    try fields(&json, .{
        .v = @intFromEnum(version.?),
        .event = e.kind,
        .op_id = e.id,
        .phase = e.phase,
        .component = e.component,
        .elapsed_ms = e.elapsed_ms,
        .duration_ms = e.duration_ms,
        .bytes = e.bytes,
        .total = e.total,
        .ok = ok,
        .@"error" = e.category,
    });
    if (e.hash_us) |us| try fields(&json, .{ .hash_us = us });
    if (version == .v2) {
        if (e.selection) |selection| try fields(&json, selection);
        if (e.transfer) |transfer| try fields(&json, transfer);
        if (e.kind == .result) try fields(&json, .{
            .release_verification = release_status,
            .trusted_attestation = trusted_attestation,
        });
    }
    try json.endObject();
    try out.writeByte('\n');
    const line = out.buffered();
    _ = c.fwrite(line.ptr, 1, line.len, stream);
}
fn emit(e: Event) void {
    if (github) {
        if (e.kind != .progress) actions.onEvent(e);
    } else writeJson(e) catch unreachable;
    _ = c.fflush(stream);
}
const Operation = struct {
    asset: ?*const a.Asset = null,
    active: bool = false,
    phase: Phase = .install,
    start_ms: u64 = 0,
    last_ms: ?u64 = null,
    bytes: usize = 0,
    total: usize = 0,
    hash_us: ?u64 = null,
    transfer: Transfer = .{},

    fn id(self: *const Operation) usize {
        return (@intFromPtr(self) - @intFromPtr(&slots)) / @sizeOf(Operation) + 1;
    }

    fn send(self: *Operation, kind: Kind, ms: u64, category: ?Category) void {
        const terminal = kind == .complete or kind == .failure;
        if (category == .cancelled) self.transfer.transport_error = null;
        emit(.{
            .id = self.id(),
            .kind = kind,
            .phase = self.phase,
            .component = if (self.asset) |asset| identifier(asset) else "",
            .elapsed_ms = ms,
            .duration_ms = ms -| self.start_ms,
            .bytes = self.bytes,
            .total = self.total,
            .category = category,
            .hash_us = self.hash_us,
            .transfer = if (terminal and (self.phase == .read or self.phase == .download)) self.transfer else null,
        });
    }
};
// An archive can have a transfer and a verification in flight together.
// The final four operations use the whole-installation row.
const phases = std.meta.fields(Phase).len;
var assets: [a.MAX_ARCHIVES]?*const a.Asset = @splat(null);
var slots: [(assets.len + 1) * phases]Operation = @splat(.{});

fn operation(phase: Phase, asset: ?*const a.Asset) *Operation {
    const index = if (asset == null) assets.len else for (assets, 0..) |ptr, i| {
        if (ptr == asset) break i;
    } else unreachable;
    return &slots[index * phases + @intFromEnum(phase)];
}
pub fn begin(phase: Phase, asset: ?*const a.Asset, total: usize) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    const op = operation(phase, asset);
    op.* = .{ .asset = asset, .active = true, .phase = phase, .start_ms = now(), .total = total };
    if (phase == .read) op.transfer.transfer_mode = .read;
    op.send(.start, op.start_ms, null);
}
pub fn transferred(asset: *const a.Asset, details: Transfer) void {
    if (version != .v2) return;
    ui_lock();
    defer ui_unlock();
    operation(.download, asset).transfer = details;
}
pub fn progress(phase: Phase, asset: *const a.Asset, n: usize) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    const op = operation(phase, asset);
    if (!op.active or op.phase != phase or n <= op.bytes) return;
    op.bytes = n;
    if (github) return;
    const ms = now();
    if (op.last_ms) |last| if (ms -| last < 100) return;
    op.last_ms = ms;
    op.send(.progress, ms, null);
}
pub fn complete(phase: Phase, asset: ?*const a.Asset) void {
    completed(phase, asset, null);
}
pub fn verified(asset: *const a.Asset, hash_us: u64) void {
    completed(.verify, asset, hash_us);
}
fn completed(phase: Phase, asset: ?*const a.Asset, hash_us: ?u64) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    const op = operation(phase, asset);
    if (op.phase != phase or !op.active) return;
    op.hash_us = hash_us;
    if (op.total != 0) op.bytes = op.total;
    op.send(.complete, now(), null);
    op.active = false;
}
pub fn fail(phase: Phase, asset: ?*const a.Asset, category: Category) void {
    if (!enabled()) return;
    ui_lock();
    defer ui_unlock();
    if (result == null) result = category;
    const op = operation(phase, asset);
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
// Close failed work as soon as the last worker joins. Cleanup time belongs
// to its own interval, even when the installer exits in the middle of a read.
pub fn closePending() void {
    if (!enabled()) return;
    const ms = now();
    for (&slots) |*op| {
        if (!op.active) continue;
        const category: Category = if (result != null) .cancelled else switch (op.phase) {
            .stage, .publish, .cleanup => .install,
            inline else => |phase| @field(Category, @tagName(phase)),
        };
        if (result == null) result = category;
        op.send(.failure, ms, category);
        op.active = false;
    }
}
fn finish() callconv(.c) void {
    closePending();
    const ms = now();
    if (!success and result == null) result = .setup;
    emit(.{ .kind = .result, .id = 0, .phase = .install, .component = "", .elapsed_ms = ms, .duration_ms = ms, .bytes = 0, .total = 0, .category = result });
    _ = c.fclose(stream);
}
