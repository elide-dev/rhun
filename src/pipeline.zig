//! At most one archive is mapped at a time. Background GETs into private
//! spool files reserve one job each from foreground ranges or extraction.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const fetch = @import("fetch.zig");
const events = @import("events.zig");
const Str = [*c]const u8;
const Atomic = std.atomic.Value;

extern fn stage_start(c_uint, a.Worker) bool;
extern fn stage_join(c_uint) void;
extern fn stage_open_payload(Str) c_int;
extern fn stage_hash(c_uint) *anyopaque;
extern fn mbedtls_sha256_init(*anyopaque) void;
extern fn mbedtls_sha256_starts(*anyopaque, c_int) c_int;
extern fn mbedtls_sha256_update(*anyopaque, [*]const u8, usize) c_int;
extern fn mbedtls_sha256_finish(*anyopaque, [*]u8) c_int;
extern fn mbedtls_sha256_free(*anyopaque) void;
extern fn pread(c_int, [*]u8, usize, i64) isize;

const Pending = struct {
    asset: *const a.Asset = undefined,
    path: [1100]u8 = undefined,
    spool: fetch.Spool = .{ .fd = -1 },
    verifying: Atomic(bool) = .init(false),
    verified: Atomic(usize) = .init(0),
    finished: Atomic(bool) = .init(false),
    running: bool = false,
    outcome: a.Outcome = a.DOWNLOAD_ERROR,
    reason: Str = "download failed",
};

const lookahead = 3;
var pending: [lookahead + 1]Pending = @splat(.{});
var limit: c_int = 0;
var next: usize = 0;
var failed = Atomic(c_uint).init(0);
var stopping = Atomic(bool).init(false);

pub fn aborted() bool {
    return failed.load(.acquire) != 0 or stopping.load(.monotonic);
}

// Slot zero is always the foreground. A lookahead worker verifies the exact
// file descriptor it filled; the main thread maps that descriptor read-only
// only after joining it. No second full archive buffer or reopen is needed.
pub fn verify(asset: *const a.Asset, bytes: []const u8, slot: c_uint) ?Str {
    const ctx = stage_hash(slot);
    const problem = "SHA-256 failed";
    mbedtls_sha256_init(ctx);
    defer mbedtls_sha256_free(ctx);
    if (mbedtls_sha256_starts(ctx, 0) != 0) return problem;
    var scratch: [65536]u8 = undefined;
    var i: usize = 0;
    while (i < asset.size) {
        if (c.interrupted() != 0) return problem;
        const chunk = if (slot == 0) bytes[i..@min(bytes.len, i + (1 << 20))] else blk: {
            const n = pread(pending[slot].spool.fd, &scratch, @min(scratch.len, asset.size - i), @intCast(i));
            if (n < 0 and os.os_errno() == os.EINTR) continue;
            if (n <= 0) return "cannot read downloaded component";
            break :blk scratch[0..@intCast(n)];
        };
        if (mbedtls_sha256_update(ctx, chunk.ptr, chunk.len) != 0) return problem;
        i += chunk.len;
        if (slot == 0) a.ui_update(i) else pending[slot].verified.store(i, .monotonic);
        events.progress(.verify, asset, i);
    }
    var hash: [32]u8 = undefined;
    if (mbedtls_sha256_finish(ctx, &hash) != 0) return problem;
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), c.span(&asset.sha))) return "SHA-256 mismatch";
    return null;
}

fn fail(slot: c_uint, outcome: a.Outcome, reason: Str) void {
    if (c.interrupted() != 0 or failed.cmpxchgStrong(0, slot, .acq_rel, .acquire) != null) return;
    const p = &pending[slot];
    p.outcome = outcome;
    p.reason = reason;
    if (outcome == a.VERIFY_ERROR) {
        events.fail(.verify, p.asset, .verify);
    } else events.fail(.download, p.asset, .download);
}

// Keep join handles separate so a worker finishing out of order can return
// its job without leaving a hole in the foreground's contiguous range IDs.
const background = a.MAX_JOBS - 1;

fn worker(index: ?*anyopaque) callconv(.c) ?*anyopaque {
    const slot: c_uint = @intCast(@intFromPtr(index) - background);
    const p = &pending[slot];
    defer p.finished.store(true, .release);
    if (!fetch.prefetch(p.asset, &p.spool)) {
        fail(slot, a.DOWNLOAD_ERROR, "component download failed");
        return null;
    }
    events.complete(.download, p.asset);
    if (c.interrupted() != 0) return null;
    events.begin(.verify, p.asset, p.asset.size);
    p.verifying.store(true, .release);
    if (verify(p.asset, "", slot)) |reason| {
        fail(slot, a.VERIFY_ERROR, reason);
    } else events.complete(.verify, p.asset);
    return null;
}

// Local files and cache hits stay in the foreground. A slot's spool remains
// reserved until consumed, even if its job has already been reclaimed.
fn fill(plan: *const a.Plan, tmp: Str, slot: c_uint) void {
    while (next < plan.component_count and plan.component_archives[next] != null) next += 1;
    if (next == plan.component_count or c.interrupted() != 0) return;
    const p = &pending[slot];
    p.* = .{ .asset = plan.components[next] };
    next += 1;
    _ = c.snprintf(&p.path, p.path.len, "%s/payload-%zu", tmp, next);
    events.begin(.download, p.asset, p.asset.size);
    p.spool.fd = stage_open_payload(&p.path);
    if (p.spool.fd < 0 or !stage_start(background + slot, worker)) {
        fail(slot, a.DOWNLOAD_ERROR, "cannot start component download");
        return;
    }
    p.running = true;
    a.jobs -= 1;
}

pub fn start(plan: *const a.Plan, tmp: Str) bool {
    var remote = plan.archive == null;
    for (plan.component_archives[0..plan.component_count]) |archive| remote = remote or archive == null;
    if (!remote) return true;
    if (!fetch.beginBatch()) return false;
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
        while (!p.finished.load(.acquire) and !p.verifying.load(.acquire) and c.interrupted() == 0) {
            a.ui_update(p.spool.received.load(.monotonic));
            _ = c.usleep(16000);
        }
        if (p.verifying.load(.acquire)) {
            a.ui_update(asset.size);
            a.ui_phase(a.VERIFY, asset.size);
        }
        while (!p.finished.load(.acquire) and c.interrupted() == 0) {
            a.ui_update(p.verified.load(.monotonic));
            _ = c.usleep(16000);
        }
        join(slot);
        if (c.interrupted() != 0) return -1;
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
    fetch.endBatch();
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
