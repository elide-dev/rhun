//! Bounded, single-pass tar reader. No paths or links reach the filesystem
//! from here. The caller copies each header before advancing the stream.
const std = @import("std");
const mem = std.mem;
const c = @import("libc.zig");
const archivePath = @import("path.zig").archivePath;
const Member = @import("zip.zig").Member;
const Bytes = []const u8;
const invalid = error.InvalidArchive;

pub const Codec = enum(c_int) { deflate, gzip, xz, zstd };
extern fn archive_open([*]const u8, u32, Codec) ?*anyopaque;
extern fn archive_extend(*anyopaque, u32) void;
extern fn archive_close(*anyopaque) void;
extern fn archive_read(*anyopaque, [*]u8, *u32, *u32) c_int;

extern fn libdeflate_alloc_decompressor() ?*anyopaque;
extern fn libdeflate_free_decompressor(*anyopaque) void;
extern fn libdeflate_gzip_decompress_ex(*anyopaque, [*]const u8, usize, [*]u8, usize, *usize, *usize) c_int;

// ISIZE describes only the last member, modulo 2^32. Treat it as a
// speculative allocation hint and commit only after checking the full input.
// libdeflate skips FHCRC, so headers with that flag always go through inflate.
fn gzipBlock(data: Bytes) !?[]u8 {
    if (data.len < 18 or data.len > 33 << 20 or data[3] & 2 != 0) return null;
    const size = mem.readInt(u32, data[data.len - 4 ..][0..4], .little);
    if (size == 0 or size > 32 << 20 or size > @import("zip_budget.zig").host().mib << 20) return null;
    const d = libdeflate_alloc_decompressor() orelse return null;
    defer libdeflate_free_decompressor(d);
    const ptr: [*]u8 = @ptrCast(c.malloc(size) orelse return null);
    var used: usize = undefined;
    var written: usize = undefined;
    const result = libdeflate_gzip_decompress_ex(d, data.ptr, data.len, ptr, size, &used, &written);
    if (result == 0 and used == data.len) return ptr[0..written];
    c.free(ptr);
    if (result == 0 or result == 3) return null; // More members or insufficient space.
    return invalid;
}

// Two full Zstandard blocks per refill, or eight DEFLATE history windows.
pub const Scratch = [256 << 10]u8;

pub const Stream = struct {
    decoder: ?*anyopaque = null,
    window: ?*@import("artifact.zig").Window = null,
    available: usize = 0,
    size: usize = 0,
    frames: @import("frames.zig").Frames = .{},
    buf: *Scratch,
    pending: Bytes = "",
    ended: bool = false,
    expanded: usize = 0,
    path: [514]u8 = undefined,
    target: [512]u8 = undefined,

    pub fn open(data: Bytes, codec: Codec, buf: *Scratch, window: ?*@import("artifact.zig").Window) !Stream {
        if (window) |w| {
            const end = try w.wait(0);
            return .{
                .buf = buf,
                .window = w,
                .size = data.len,
                .available = end,
                .decoder = archive_open(data.ptr, @intCast(end), .zstd) orelse return invalid,
            };
        }
        if (codec == .zstd) return .{ .buf = buf, .frames = .{ .rest = data } };
        if (codec == .gzip) {
            if (try gzipBlock(data)) |body| return .{
                .buf = buf,
                .frames = .{ .buffer = body },
                .pending = body,
                .expanded = body.len,
                .ended = true,
            };
        }
        if (codec == .xz) {
            if (try @import("xz.zig").Stream.open(data)) |index| return .{ .buf = buf, .frames = .{ .indexed = index, .rest = data } };
        }
        return .{ .buf = buf, .decoder = archive_open(data.ptr, @intCast(data.len), codec) orelse return invalid };
    }

    pub fn close(self: *Stream) void {
        if (self.decoder) |decoder| archive_close(decoder);
        self.frames.release();
    }

    fn refill(self: *Stream) !Bytes {
        if (self.decoder == null) {
            if (try self.frames.next()) |body| return body;
            self.frames.release();
            const rest = self.frames.rest;
            if (rest.len == 0) {
                self.ended = true;
                return "";
            }
            const codec: Codec = if (self.frames.indexed != null) .xz else .zstd;
            self.decoder = archive_open(rest.ptr, @intCast(rest.len), codec) orelse return invalid;
        }
        while (c.interrupted() == 0) {
            var len: u32 = self.buf.len;
            var remaining: u32 = undefined;
            const status = archive_read(self.decoder.?, self.buf, &len, &remaining);
            if (self.window) |window| {
                // A frame boundary at the end of a chunk is not necessarily EOF.
                if (status >= 0 and remaining == 0 and self.available < self.size) {
                    self.available = try window.wait(self.available);
                    archive_extend(self.decoder.?, @intCast(self.available));
                    if (len == 0) continue;
                    return self.buf[0..len];
                }
            }
            switch (status) {
                0 => if (len == 0) return invalid,
                1 => {
                    if (remaining != 0) return invalid;
                    self.ended = true;
                },
                2 => continue, // Consumed input without producing any tar bytes.
                else => return invalid,
            }
            return self.buf[0..len];
        }
        return invalid;
    }

    // Bound the complete stream including tar headers, metadata and padding.
    fn chunk(self: *Stream, limit: usize) !Bytes {
        if (self.pending.len == 0 and !self.ended) {
            self.pending = try self.refill();
            self.expanded += self.pending.len;
            if (self.expanded > (8 << 30) + (64 << 20)) return invalid;
        }
        const bytes = self.pending[0..@min(limit, self.pending.len, 1 << 20)];
        self.pending = self.pending[bytes.len..];
        return bytes;
    }

    fn read(self: *Stream, buf: []u8) !void {
        var rest = buf;
        while (rest.len > 0) {
            const bytes = try self.chunk(rest.len);
            if (bytes.len == 0) return invalid;
            @memcpy(rest[0..bytes.len], bytes);
            rest = rest[bytes.len..];
        }
    }

    pub fn consume(self: *Stream, size: usize, fd: c_int, progress_base: ?usize, comptime write: fn (c_int, Bytes) bool) !void {
        var left = size;
        while (left > 0) {
            const bytes = try self.chunk(left);
            if (bytes.len == 0 or (fd >= 0 and !write(fd, bytes))) return invalid;
            left -= bytes.len;
            if (progress_base) |base| @import("abi.zig").ui_update(base + size - left);
        }
        try self.pad(size);
    }

    fn pad(self: *Stream, size: usize) !void {
        var left = (512 - size % 512) % 512;
        while (left != 0) {
            const bytes = try self.chunk(left);
            if (bytes.len == 0 or !mem.allEqual(u8, bytes, 0)) return invalid;
            left -= bytes.len;
        }
    }

    fn finish(self: *Stream) !void {
        // Require a second end marker, then only zero-filled record padding.
        var count: usize = 0;
        while (true) {
            const bytes = try self.chunk(self.buf.len);
            if (bytes.len == 0) break;
            count += bytes.len;
            if (count > 1 << 20 or !mem.allEqual(u8, bytes, 0)) return invalid;
        }
        if (count < 512 or count % 512 != 0) return invalid;
    }

    pub fn next(self: *Stream) !?Member {
        var name: ?Bytes = null;
        var target: ?Bytes = null;
        var extended = false;
        while (true) {
            var h: [512]u8 = undefined;
            try self.read(&h);
            if (mem.allEqual(u8, &h, 0)) {
                if (extended) return invalid;
                try self.finish();
                return null;
            }
            var sum: u32 = 0;
            for (h, 0..) |v, i| sum += if (i >= 148 and i < 156) 32 else v;
            if (sum != try octal(h[148..156]) or !mem.eql(u8, h[257..262], "ustar")) return invalid;
            const size = try octal(h[124..136]);
            const kind: @FieldType(Member, "kind") = switch (h[156]) {
                0, '0' => .file,
                '5' => .dir,
                '2' => .link,
                // GNU long names, or a POSIX per-file extended header.
                'L', 'K', 'x' => {
                    if (size == 0 or size > 4096) return invalid;
                    var data: [4096]u8 = undefined;
                    try self.read(data[0..size]);
                    try self.pad(size);
                    if (h[156] == 'x') {
                        if (extended) return invalid;
                        try self.pax(data[0..size], &name, &target);
                    } else {
                        if (data[size - 1] != 0) return invalid;
                        const value = data[0 .. size - 1];
                        if (h[156] == 'L') try set(&name, &self.path, value) else try set(&target, &self.target, value);
                    }
                    extended = true;
                    continue;
                },
                else => return invalid,
            };
            if (kind != .file and size != 0) return invalid;
            if (name == null) {
                const leaf = mem.sliceTo(h[0..100], 0);
                const prefix = mem.sliceTo(h[345..500], 0);
                if (h[262] == 0 and prefix.len != 0) {
                    name = try std.fmt.bufPrint(&self.path, "{s}/{s}", .{ prefix, leaf });
                } else try set(&name, &self.path, leaf);
            }
            var path = name.?;
            if (kind == .dir and mem.endsWith(u8, path, "/")) path = path[0 .. path.len - 1];
            if (kind == .dir and mem.eql(u8, path, ".")) {
                if (target != null) return invalid;
                name = null;
                extended = false;
                continue;
            }
            if (mem.startsWith(u8, path, "./")) path = path[2..];
            if (path.len > 512 or !archivePath(path)) return invalid;
            if (kind == .link and target == null) try set(&target, &self.target, mem.sliceTo(h[157..257], 0));
            if (kind != .link and target != null) return invalid;
            const link = target orelse "";
            return .{
                .name = path,
                .kind = kind,
                .size = if (kind == .link) @intCast(link.len) else size,
                .data = link,
                .executable = try octal(h[100..108]) & 0o111 != 0,
                .crc = 0,
                .deflate = false,
            };
        }
    }

    fn pax(self: *Stream, data: Bytes, name: *?Bytes, target: *?Bytes) !void {
        var rest = data;
        while (rest.len != 0) {
            const space = mem.findScalar(u8, rest, ' ') orelse return invalid;
            const size = try std.fmt.parseUnsigned(u32, rest[0..space], 10);
            if (size > rest.len or size <= space + 3 or rest[size - 1] != '\n') return invalid;
            const field = rest[space + 1 .. size - 1];
            const sep = mem.findScalar(u8, field, '=') orelse return invalid;
            const key = field[0..sep];
            const value = field[sep + 1 ..];
            if (mem.eql(u8, key, "path")) {
                try set(name, &self.path, value);
            } else if (mem.eql(u8, key, "linkpath")) {
                try set(target, &self.target, value);
            } else if (mem.eql(u8, key, "size") or mem.startsWith(u8, key, "GNU.sparse")) return invalid;
            rest = rest[size..];
        }
    }
};

fn set(field: *?Bytes, buf: []u8, value: Bytes) !void {
    if (field.* != null or value.len == 0 or value.len > buf.len or mem.findScalar(u8, value, 0) != null) return invalid;
    @memcpy(buf[0..value.len], value);
    field.* = buf[0..value.len];
}

fn octal(field: Bytes) !u32 {
    const digits = mem.trim(u8, field, " \x00");
    if (mem.findNone(u8, digits, "01234567") != null) return invalid;
    return std.fmt.parseUnsigned(u32, digits, 8);
}
