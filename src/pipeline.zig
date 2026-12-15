//! At most one archive is mapped at a time. Background reads and GETs into private
//! spool files reserve one job each from foreground ranges or extraction.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const fetch = @import("fetch.zig");
const Hasher = @import("artifact.zig").Hasher;
const events = @import("events.zig");
const Str = [*c]const u8;
const Atomic = std.atomic.Value;

extern fn stage_start(c_uint, a.Worker) bool;
extern fn stage_join(c_uint) void;
extern fn stage_open_payload(Str) c_int;
extern fn stage_open_input(Str) c_int;
extern fn stage_fifo(c_int) bool;
extern fn stage_again() bool;
extern fn stage_readable(c_int, c_int) c_int;

const Pending = struct {
    asset: *const a.Asset = undefined,
    path: [1100]u8 = undefined,
    spool: fetch.Spool = .{ .fd = -1 },
    archive: Str = null,
    prefix_ready: Atomic(bool) = .init(false),
    finished: Atomic(bool) = .init(false),
    running: bool = false,
    outcome: a.Outcome = a.DOWNLOAD_ERROR,
    reason: Str = "download failed",
};

const lookahead = 3;
var pending: [lookahead + 1]Pending = @splat(.{});
var online = false;
var limit: c_int = 0;
var next: usize = 0;
var failed = Atomic(c_uint).init(0);
var stopping = Atomic(bool).init(false);

pub fn aborted() bool {
    return failed.load(.acquire) != 0 or stopping.load(.monotonic);
}

// Poll named pipes even for the EOF check. A signal or a failure in
// another slot must stop a stalled reader without waiting for its writer.
fn readChunk(src: c_int, fifo: bool, out: []u8) isize {
    while (c.interrupted() == 0) {
        if (fifo) {
            const ready = stage_readable(src, 100);
            if (ready == 0 or (ready < 0 and os.os_errno() == os.EINTR)) continue;
            if (ready < 0) return -1;
        }
        const n = c.read(src, out.ptr, out.len);
        if (n >= 0 or (os.os_errno() != os.EINTR and !(fifo and stage_again()))) return n;
    }
    return -1;
}

// Foreground reads land directly in the mapping. Lookahead jobs use only
// 64 KiB each, writing and hashing the same bytes before reusing the buffer.
pub fn readLocal(path: Str, bytes: []u8, spool: ?*fetch.Spool, hasher: *Hasher) ?Str {
    const src = stage_open_input(path);
    if (src < 0) return "cannot open local archive";
    defer _ = c.close(src);
    const fifo = !c.isWindows() and stage_fifo(src);
    const asset = hasher.asset;
    var scratch: [65536]u8 = undefined;
    var i: usize = 0;
    while (i < asset.size) {
        const dest = if (spool != null) scratch[0..@min(scratch.len, asset.size - i)] else bytes[i..@min(i + (1 << 20), bytes.len)];
        const n = readChunk(src, fifo, dest);
        if (n <= 0) return "wrong archive length or read error";
        const chunk = dest[0..@intCast(n)];
        if (spool) |file| {
            if (!file.append(chunk, asset.size)) return "cannot stage local component";
        }
        if (!hasher.update(chunk)) return "archive digest failed";
        i += chunk.len;
        if (spool == null) a.ui_update(i);
        events.progress(.read, asset, i);
    }
    var extra: [1]u8 = undefined;
    if (readChunk(src, fifo, &extra) != 0) return "wrong archive length or read error";
    return null;
}

fn fail(slot: c_uint, phase: events.Phase, reason: Str) void {
    if (c.interrupted() != 0 or failed.cmpxchgStrong(0, slot, .acq_rel, .acquire) != null) return;
    const p = &pending[slot];
    p.outcome = if (phase == .download) a.DOWNLOAD_ERROR else a.VERIFY_ERROR;
    p.reason = reason;
    events.fail(phase, p.asset, switch (phase) {
        .read => .read,
        .download => .download,
        .verify => .verify,
        else => unreachable,
    });
}

// Keep join handles separate so a worker finishing out of order can return
// its job without leaving a hole in the foreground's contiguous range IDs.
const background = a.MAX_JOBS - 1;

fn worker(index: ?*anyopaque) callconv(.c) ?*anyopaque {
    const slot: c_uint = @intCast(@intFromPtr(index) - background);
    const p = &pending[slot];
    defer p.finished.store(true, .release);
    var hasher = Hasher.init(p.asset, slot);
    if (p.spool.memory != null and !hasher.watchPrefix(&p.prefix_ready)) {
        fail(slot, .verify, "cannot initialize prefix digest");
        return null;
    }
    if (p.archive != null) {
        if (readLocal(p.archive, &.{}, &p.spool, &hasher)) |reason| {
            fail(slot, if (hasher.failed) .verify else .read, reason);
            return null;
        }
    } else if (!fetch.prefetch(p.asset, &p.spool, &hasher)) {
        fail(slot, if (hasher.failed) .verify else .download, if (hasher.failed) "archive digest failed" else "component download failed");
        return null;
    }
    events.complete(if (p.archive != null) .read else .download, p.asset);
    if (c.interrupted() == 0) {
        if (hasher.finish()) |reason| fail(slot, .verify, reason);
    }
    return null;
}

// A slot's private spool remains reserved until consumed, even when the
// worker has already returned its job to the foreground.
fn fill(plan: *const a.Plan, tmp: Str, slot: c_uint) void {
    if (next == plan.component_count or c.interrupted() != 0) return;
    const p = &pending[slot];
    p.* = .{ .asset = plan.components[next], .archive = plan.component_archives[next] };
    next += 1;
    _ = c.snprintf(&p.path, p.path.len, "%s/payload-%zu", tmp, next);
    const phase: events.Phase = if (p.archive != null) .read else .download;
    events.begin(phase, p.asset, p.asset.size);
    p.spool.fd = stage_open_payload(&p.path);
    if (p.spool.fd < 0 or (!c.isWindows() and c.unlink(&p.path) != 0) or !stage_start(background + slot, worker)) {
        fail(slot, phase, "cannot start component transfer");
        return;
    }
    p.running = true;
    a.jobs -= 1;
}

pub fn start(plan: *const a.Plan, tmp: Str) bool {
    var remote = plan.archive == null;
    for (plan.component_archives[0..plan.component_count]) |archive| remote = remote or archive == null;
    if (remote and !fetch.beginBatch()) return false;
    online = remote;
    limit = a.jobs;
    const count: usize = @intCast(@min(lookahead, limit - 1));
    for (0..count) |i| fill(plan, tmp, @intCast(i + 1));
    return !aborted();
}

fn join(slot: usize) void {
    const p = &pending[slot];
    if (!p.running) return;
    stage_join(@intCast(background + slot));
    p.running = false;
    a.jobs += 1;
}

// With no overlays, reuse the first component slot for a single sequential
// transfer into the existing private mapping. A release-store after hashing
// makes the immutable prefix visible. Never hand out the rest before join.
fn verifiedSuffix() ?[]const u8 {
    join(1);
    if (c.interrupted() != 0) return null;
    const p = &pending[1];
    return p.spool.memory.?[p.asset.prefix_size..];
}

pub fn overlap(asset: *const a.Asset, archive: Str, bytes: []u8, root: Str) ?Str {
    const p = &pending[1];
    p.* = .{ .asset = asset, .archive = archive, .spool = .{ .fd = -1, .memory = bytes } };
    if (!stage_start(background + 1, worker)) return "cannot start archive transfer";
    p.running = true;
    a.jobs -= 1;
    // The caller uses transferFailure on any error, which cancels and
    // joins the pending transfer before releasing the mapping.
    while (!p.prefix_ready.load(.acquire)) {
        if (c.interrupted() != 0) return "archive transfer interrupted";
        _ = c.usleep(1000);
    }
    reclaim();
    if (c.interrupted() != 0) return "archive verification failed";
    a.report_phase(a.EXTRACT_ERROR);
    events.begin(.extract, asset, asset.expanded);
    if (!@import("unpack.zig").unpackParts(bytes[0..asset.prefix_size], root, asset, false, verifiedSuffix) or p.running)
        return "invalid archive or extraction error";
    events.complete(.extract, asset);
    return null;
}

// Between foreground phases no other thread is using the worker budget.
pub fn reclaim() void {
    for (&pending, 0..) |*p, slot| {
        if (p.running and p.finished.load(.acquire)) join(slot);
    }
}

// Wait only when an archive reaches its turn in the descriptor selection.
// The painter sees progress for the foreground asset, never a sum of bytes
// arriving on unrelated connections.
pub fn take(plan: *const a.Plan, tmp: Str, asset: *const a.Asset, path: *[1100]u8) ?c_int {
    for (&pending, 0..) |*p, slot| {
        if (p.spool.fd < 0 or p.asset != asset) continue;
        while (!p.finished.load(.acquire) and c.interrupted() == 0) {
            a.ui_update(p.spool.received.load(.monotonic));
            _ = c.usleep(16000);
        }
        join(slot);
        if (c.interrupted() != 0) return -1;
        a.ui_update(asset.size);
        a.ui_phase(a.VERIFY, asset.size);
        a.ui_update(asset.size);
        const fd = p.spool.fd;
        p.spool.fd = -1;
        path.* = p.path;
        fill(plan, tmp, @intCast(slot));
        return fd;
    }
    return null;
}

// Also runs from atexit. Never close descriptors, release libcurl's global
// state, or let cleanup remove the staging directory until every worker joins.
pub fn finish() ?Str {
    if (limit == 0) return null;
    stopping.store(true, .monotonic);
    for (&pending, 0..) |*p, i| {
        join(i);
        if (p.spool.fd >= 0) _ = c.close(p.spool.fd);
    }
    if (online) fetch.endBatch();
    a.jobs = limit;
    limit = 0;
    stopping.store(false, .monotonic);
    const slot = failed.load(.acquire);
    if (slot == 0) return null;
    const p = &pending[slot];
    a.report_phase(p.outcome);
    a.ui_finish(false);
    if (p.spool.problem[0] != 0) _ = c.fprintf(c.stderr(), "%s\n", &p.spool.problem);
    _ = c.fprintf(c.stderr(), "Component %s failed\n", &p.asset.component);
    return p.reason;
}
