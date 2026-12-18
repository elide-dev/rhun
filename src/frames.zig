//! Decode independent Zstandard frames or indexed XZ blocks in bounded
//! batches. Only the tar reader advances the stream, in archive order.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const xz = @import("xz.zig");
const Bytes = []const u8;
const zstd_max_output = 64 << 20;
const invalid = error.InvalidArchive;

extern fn archive_zstd_frame([*]const u8, usize, *usize) usize;
extern fn ZSTD_createDCtx() ?*anyopaque;
extern fn ZSTD_freeDCtx(*anyopaque) usize;
extern fn ZSTD_decompressDCtx(*anyopaque, [*]u8, usize, [*]const u8, usize) usize;

const Frame = struct {
    input: Bytes,
    capacity: usize,
    output: []u8 = undefined,
    written: usize = 0,
};

// Like the ZIP worker pool, a.parallel launches and joins one group at a time.
// Concurrent downloads reserve their workers before setting a.jobs.
var active: ?*Frames = null;
var cursor = std.atomic.Value(usize).init(0);

fn decode(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    const batch = active.?;
    var ctx: ?*anyopaque = null;
    defer if (ctx) |d| {
        _ = ZSTD_freeDCtx(d);
    };
    while (c.interrupted() == 0) {
        const i = cursor.fetchAdd(1, .monotonic);
        if (i >= batch.count) break;
        const f = &batch.items[i];
        if (batch.indexed) |*index| {
            f.written = xz.decode(index, f.input, f.output);
        } else {
            if (ctx == null) ctx = ZSTD_createDCtx() orelse {
                f.written = f.capacity + 1;
                break;
            };
            f.written = ZSTD_decompressDCtx(ctx.?, f.output.ptr, f.output.len, f.input.ptr, f.input.len);
        }
    }
    return null;
}

pub const Frames = struct {
    rest: Bytes = "",
    indexed: ?xz.Stream = null,
    items: [a.MAX_JOBS]Frame = undefined,
    index: usize = 0,
    count: usize = 0,
    buffer: []u8 = &.{},

    pub fn release(self: *Frames) void {
        if (self.buffer.len != 0) c.free(self.buffer.ptr);
        self.buffer = &.{};
    }

    // Return null to hand the unconsumed suffix to the streaming decoder.
    pub fn next(self: *Frames) !?Bytes {
        while (true) {
            if (c.interrupted() != 0) return invalid;
            if (self.index == self.count and !try self.fill()) return null;
            const frame = &self.items[self.index];
            self.index += 1;
            if (frame.written != 0) return frame.output[0..frame.written];
        }
    }

    fn fill(self: *Frames) !bool {
        if (a.jobs < 2) return false;
        var input = self.rest;
        var total: usize = 0;
        self.count = 0;
        self.index = 0;
        while (self.count < self.items.len) {
            // Amortize thread startup across tiny frames without increasing
            // the number of workers or queueing additional large blocks.
            const extra = self.count >= a.jobs;
            const small_batch = 2 << 20;
            if (extra and total >= small_batch) break;
            if (c.interrupted() != 0) return invalid;
            const frame = &self.items[self.count];
            if (self.indexed) |*index| {
                const block = try index.peek() orelse break;
                if (block.size > index.budget - total or (extra and block.size > small_batch - total)) break;
                frame.* = .{ .input = block.input, .capacity = block.size };
                index.advance();
            } else {
                if (input.len == 0) break;
                var bound: usize = undefined;
                const size = archive_zstd_frame(input.ptr, input.len, &bound);
                if (size == 0 or size > input.len) return invalid;
                if (bound > zstd_max_output - total or (extra and bound > small_batch - total)) break;
                frame.* = .{ .input = input[0..size], .capacity = bound };
                input = input[size..];
                if (bound == 0) continue; // Skippable metadata, e.g. a pzstd index.
            }
            total += frame.capacity;
            self.count += 1;
        }
        // A lone Zstandard frame can stream with a small read buffer. An XZ
        // block must use its index even when it is the last in a batch.
        if (self.count == 0 or (self.count == 1 and self.indexed == null)) return false;
        if (self.buffer.len < total) {
            self.release();
            // Resume streaming if we still have the original XZ stream or
            // an untouched suffix of complete Zstandard frames.
            const ptr: [*]u8 = @ptrCast(c.malloc(total) orelse {
                if (self.rest.len != 0) return false;
                return invalid;
            });
            self.buffer = ptr[0..total];
        }
        var output = self.buffer;
        for (self.items[0..self.count]) |*frame| {
            frame.output = output[0..frame.capacity];
            output = output[frame.capacity..];
        }
        active = self;
        defer active = null;
        cursor.store(0, .monotonic);
        if (self.count == 1 or total < 512) {
            _ = decode(null);
        } else if (!a.parallel(decode, @intCast(@min(self.count, a.jobs)))) return invalid;
        if (c.interrupted() != 0) return invalid;
        // Both codecs report a failed decode with a result above capacity.
        for (self.items[0..self.count]) |frame| if (frame.written > frame.capacity) return invalid;
        self.rest = if (self.indexed != null) "" else input;
        return true;
    }
};
