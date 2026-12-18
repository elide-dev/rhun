//! A single XZ stream with independent blocks, as emitted by xz -T2.
//! Check the entire Index before dispatch. Walk it again in batches so
//! neither the number of blocks nor a forged size dictates an allocation.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const Bytes = []const u8;
const invalid = error.InvalidArchive;

// Two default xz -9 threaded blocks, each three times the dictionary.
// Larger blocks use the 64 MiB streaming decoder, as does --jobs 1.
const max_output = 384 << 20;

extern fn xz_crc64_init() void;
extern fn xz_crc32([*]const u8, usize, u32) u32;
extern fn archive_xz_block(u8, [*]const u8, usize, [*]u8, usize) bool;

fn little(bytes: Bytes) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

// Canonical little-endian base-128 integers are at most 63 bits in XZ.
fn integer(rest: *Bytes) !usize {
    var value: usize = 0;
    for (0..9) |i| {
        if (rest.len == 0) return invalid;
        const byte = rest.*[0];
        rest.* = rest.*[1..];
        value |= @as(usize, byte & 127) << @intCast(i * 7);
        if (byte < 128) {
            if (byte == 0 and i != 0) return invalid;
            return value;
        }
    }
    return invalid;
}

const Block = struct { input: Bytes, size: usize };

pub const Stream = struct {
    check: u8,
    budget: usize,
    blocks: Bytes,
    records: Bytes,
    left: usize,
    pending: ?Block = null,

    pub fn open(data: Bytes) !?Stream {
        if (a.jobs < 2 or data.len < 32) return null;
        // The tar reader is single-threaded. Initialize the CRC-64 table before
        // it launches any workers, never from inside a block decoder.
        xz_crc64_init();
        const flags = data[6..8];
        if (!std.mem.eql(u8, data[0..6], "\xfd7zXZ\x00") or flags[0] != 0 or
            xz_crc32(flags.ptr, 2, 0) != little(data[8..])) return invalid;
        switch (flags[1]) {
            0, 1, 4, 10 => {}, // None, CRC32, CRC64, SHA-256.
            else => return invalid,
        }
        const end = data.len - 12;
        const footer = data[end..];
        if (!std.mem.eql(u8, footer[10..], "YZ") or !std.mem.eql(u8, footer[8..10], flags) or
            xz_crc32(footer[4..].ptr, 6, 0) != little(footer)) return invalid;
        const length = (@as(usize, little(footer[4..])) + 1) * 4;
        if (length < 8 or length > end - 12) return invalid;
        const index = data[end - length .. end - 4];
        var crc: u32 = 0;
        var rest = index;
        while (rest.len != 0) {
            if (c.interrupted() != 0) return invalid;
            const n = @min(rest.len, 1 << 20);
            crc = xz_crc32(rest.ptr, n, crc);
            rest = rest[n..];
        }
        if (index[0] != 0 or crc != little(data[end - 4 ..])) return invalid;
        var records = index[1..];
        const count = try integer(&records);
        if (count < 2) return null;
        if (count > records.len / 2) return invalid;
        const stream: Stream = .{
            .check = flags[1],
            // Allow up to 1/8 of host memory, including visible cgroup limits.
            .budget = @min(max_output, @import("zip_budget.zig").host().mib << 22),
            .blocks = data[12 .. end - length],
            .records = records,
            .left = count,
        };
        var scan = stream;
        while (try scan.peek()) |block| {
            if (c.interrupted() != 0) return invalid;
            // Use the ordinary streaming decoder for oversized or empty
            // blocks. We cannot switch paths partway through a stream.
            if (block.size == 0 or block.size > stream.budget / 2) return null;
            scan.advance();
        }
        if (scan.blocks.len != 0 or scan.records.len > 3 or
            !std.mem.allEqual(u8, scan.records, 0)) return invalid;
        return stream;
    }

    pub fn peek(self: *Stream) !?Block {
        if (self.left == 0) return null;
        if (self.pending == null) {
            const unpadded = try integer(&self.records);
            const size = try integer(&self.records);
            // The Index excludes 0–3 bytes of Block Padding. Keep the exact
            // unpadded value for comparison with the decoder's observation.
            const padded = std.mem.alignForward(usize, unpadded, 4);
            if (unpadded < 5 or padded > self.blocks.len) return invalid;
            self.pending = .{ .input = self.blocks[0..unpadded], .size = size };
            self.blocks = self.blocks[padded..];
        }
        return self.pending;
    }

    pub fn advance(self: *Stream) void {
        self.pending = null;
        self.left -= 1;
    }
};

pub fn decode(stream: *const Stream, input: Bytes, output: []u8) usize {
    if (!archive_xz_block(stream.check, input.ptr, input.len, output.ptr, output.len)) return output.len + 1;
    return output.len;
}
