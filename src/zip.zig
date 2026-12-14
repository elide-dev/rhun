//! Checked, allocation-free reader for the supported single-disk ZIP subset.
//! Every returned slice borrows the validated input. Offsets use usize on
//! 64-bit hosts, so even sums of several ZIP32 lengths cannot wrap.
const std = @import("std");
const mem = std.mem;
const archivePath = @import("path.zig").archivePath;

fn u16le(bytes: []const u8, pos: usize) u16 {
    return mem.readInt(u16, bytes[pos..][0..2], .little);
}
fn u32le(bytes: []const u8, pos: usize) u32 {
    return mem.readInt(u32, bytes[pos..][0..4], .little);
}
pub const Member = struct {
    name: []const u8,
    data: []const u8,
    size: u32,
    crc: u32,
    deflate: bool,
    executable: bool,
    kind: enum { dir, link, file },
};
pub const Directory = struct {
    data: []const u8,
    headers: []const u8,
    remaining: usize,
    total: u64 = 0,

    pub fn open(bytes: []const u8) ?Directory {
        if (bytes.len < 22) return null;
        const end = bytes[bytes.len - 22 ..];
        if (!mem.startsWith(u8, end, "PK\x05\x06") or u32le(end, 4) != 0 or u16le(end, 20) != 0) return null;
        const count: usize = u16le(end, 10);
        const length: usize = u32le(end, 12);
        const offset: usize = u32le(end, 16);
        if (count == 0 or count > 30000 or count > length / 47 or offset + length != bytes.len - 22 or count != u16le(end, 8)) return null;
        return .{ .data = bytes[0..offset], .headers = bytes[offset .. offset + length], .remaining = count };
    }
    pub fn next(self: *Directory, store: bool) ?Member {
        const h = self.headers;
        if (self.remaining == 0 or h.len < 46 or !mem.startsWith(u8, h, "PK\x01\x02")) return null;
        const n: usize = u16le(h, 28);
        const header: usize = 46 + n + u16le(h, 30) + u16le(h, 32);
        const offset: usize = u32le(h, 42);
        if (n == 0 or n > 512 or header > h.len or offset + 30 > self.data.len or u16le(h, 34) != 0) return null;
        const name = h[46 .. 46 + n];
        const local = self.data[offset..];
        const method = u16le(h, 10);
        const flags = u16le(h, 8);
        const compressed: usize = u32le(h, 20);
        const size = u32le(h, 24);
        const begin: usize = 30 + n + u16le(local, 28);
        if (self.total + size > (@as(u64, 8) << 30) or !mem.startsWith(u8, local, "PK\x03\x04") or
            begin + compressed > local.len or u16le(local, 26) != n or !mem.eql(u8, name, local[30 .. 30 + n]) or
            u16le(local, 8) != method or flags & 1 != 0 or u16le(local, 6) != flags or
            (method != 0 and (store or method != 8)) or (method == 0 and compressed != size)) return null;
        const mode = u16le(h, 40);
        const dir = name[n - 1] == '/';
        const path = if (dir) name[0 .. n - 1] else name;
        if (!archivePath(path)) return null;
        const kind: @FieldType(Member, "kind") = if (dir) .dir else switch (mode & 0o170000) {
            0, 0o100000 => .file,
            0o120000 => .link,
            else => return null,
        };
        if (kind == .dir and size != 0) return null;
        self.headers = h[header..];
        self.remaining -= 1;
        self.total += size;
        return .{ .name = path, .data = local[begin .. begin + compressed], .size = size, .crc = u32le(h, 16), .deflate = method == 8, .executable = mode & 0o111 != 0, .kind = kind };
    }
};

fn fixture() [101]u8 {
    var z: [101]u8 = @splat(0);
    @memcpy(z[0..4], "PK\x03\x04");
    z[18] = 1;
    z[22] = 1;
    z[26] = 1;
    z[30] = 'f';
    z[31] = '!';
    @memcpy(z[32..36], "PK\x01\x02");
    z[52] = 1;
    z[56] = 1;
    z[60] = 1;
    z[78] = 'f';
    @memcpy(z[79..83], "PK\x05\x06");
    z[87] = 1;
    z[89] = 1;
    z[91] = 47;
    z[95] = 32;
    return z;
}

test "one member consumes the exact directory and borrows the body" {
    const z = fixture();
    var d = Directory.open(&z).?;
    const entry = d.next(true).?;
    try std.testing.expectEqualStrings("f", entry.name);
    try std.testing.expectEqualStrings("!", entry.data);
    try std.testing.expectEqual(@as(usize, 0), d.headers.len);
    try std.testing.expect(d.next(true) == null);
    for (0..z.len) |len| try std.testing.expect(Directory.open(z[0..len]) == null);
}

test "inconsistent names, flags, sizes, offsets, or volume claims fail closed" {
    for ([_]usize{ 0, 6, 8, 26, 28, 30, 32, 40, 42, 52, 56, 60, 62, 64, 66, 74, 78, 79, 83, 85, 87, 89, 91, 95, 99 }) |pos| {
        var z = fixture();
        z[pos] ^= 1;
        if (Directory.open(&z)) |directory| {
            var d = directory;
            try std.testing.expect(d.next(false) == null);
        }
    }
}
test "stored releases cannot select deflate and links retain their type" {
    var z = fixture();
    z[8] = 8;
    z[42] = 8;
    z[73] = 0o240;
    var d = Directory.open(&z).?;
    try std.testing.expect(d.next(true) == null);
    try std.testing.expect(d.next(false).?.kind == .link);
}
