//! Host C library facts read from files. Cosmopolitan binaries do not link the
//! host libc, so the installer reads the ELF interpreter of a system program
//! and the release version that the host's libc.so.6 reports.
const std = @import("std");
const mem = std.mem;

pub const Family = enum { unknown, glibc, musl };

fn int(comptime T: type, bytes: []const u8, at: u64) ?T {
    const n = @sizeOf(T);
    if (at > bytes.len or bytes.len - at < n) return null;
    const i: usize = @intCast(at);
    return mem.readInt(T, bytes[i..][0..n], .little);
}

fn elf64(bytes: []const u8) bool {
    // ELFCLASS64, little-endian: both supported Linux CPUs.
    return bytes.len >= 64 and mem.eql(u8, bytes[0..4], "\x7fELF") and bytes[4] == 2 and bytes[5] == 1;
}

/// The PT_INTERP path of a 64-bit little-endian ELF executable.
pub fn interpreter(bytes: []const u8) ?[]const u8 {
    if (!elf64(bytes)) return null;
    const phoff = int(u64, bytes, 32) orelse return null;
    const size = int(u16, bytes, 54) orelse return null;
    const count = int(u16, bytes, 56) orelse return null;
    if (size < 56) return null;
    for (0..count) |i| {
        const ph = phoff +| @as(u64, i) * size;
        if ((int(u32, bytes, ph) orelse return null) != 3) continue;
        const offset = int(u64, bytes, ph + 8) orelse return null;
        const length = int(u64, bytes, ph + 32) orelse return null;
        if (offset > bytes.len or length > bytes.len - offset or length == 0 or length > 4096) return null;
        const start: usize = @intCast(offset);
        const path = mem.sliceTo(bytes[start..][0..@intCast(length)], 0);
        return if (path.len != 0 and path[0] == '/') path else null;
    }
    return null;
}

pub fn family(interp: []const u8) Family {
    const name = interp[if (mem.findScalarLast(u8, interp, '/')) |i| i + 1 else 0..];
    if (mem.startsWith(u8, name, "ld-musl-")) return .musl;
    if (mem.startsWith(u8, name, "ld-linux") or mem.startsWith(u8, name, "ld64.so")) return .glibc;
    return .unknown;
}

/// `MAJOR.MINOR` as `MAJOR << 16 | MINOR`. A third component is ignored.
pub fn parseVersion(text: []const u8) ?u32 {
    var parts = mem.splitScalar(u8, text, '.');
    const major = parts.next() orelse return null;
    const minor = parts.next() orelse return null;
    if (parts.next()) |patch| {
        if (patch.len == 0 or parts.next() != null) return null;
        for (patch) |ch| if (!std.ascii.isDigit(ch)) return null;
    }
    for ([_][]const u8{ major, minor }) |part| {
        if (part.len == 0 or part.len > 3) return null;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return null;
    }
    const hi = std.fmt.parseUnsigned(u16, major, 10) catch return null;
    const lo = std.fmt.parseUnsigned(u16, minor, 10) catch return null;
    return if (hi == 0) null else @as(u32, hi) << 16 | lo;
}

/// The newest GLIBC_x.y version node in a shared object's SHT_GNU_verdef.
pub fn glibcVersion(bytes: []const u8) ?u32 {
    if (!elf64(bytes)) return null;
    const shoff = int(u64, bytes, 40) orelse return null;
    const size = int(u16, bytes, 58) orelse return null;
    const count = int(u16, bytes, 60) orelse return null;
    if (size < 64) return null;
    for (0..count) |i| {
        const sh = shoff +| @as(u64, i) * size;
        if ((int(u32, bytes, sh + 4) orelse return null) != 0x6ffffffd) continue;
        const offset = int(u64, bytes, sh + 24) orelse return null;
        const length = int(u64, bytes, sh + 32) orelse return null;
        const link = int(u32, bytes, sh + 40) orelse return null;
        const entries = int(u32, bytes, sh + 44) orelse return null;
        if (link >= count or offset > bytes.len or length > bytes.len - offset) return null;
        const strings = shoff +| @as(u64, link) * size;
        const str_offset = int(u64, bytes, strings + 24) orelse return null;
        const str_size = int(u64, bytes, strings + 32) orelse return null;
        if (str_offset > bytes.len or str_size > bytes.len - str_offset) return null;
        const table = bytes[@intCast(str_offset)..][0..@intCast(str_size)];
        var best: ?u32 = null;
        var at = offset;
        for (0..@min(entries, 4096)) |_| {
            if (at + 20 > offset + length) return best;
            const aux = int(u32, bytes, at + 12) orelse return best;
            const next = int(u32, bytes, at + 16) orelse return best;
            const name = int(u32, bytes, at + aux) orelse return best;
            if (name < table.len) {
                const text = mem.sliceTo(table[name..], 0);
                if (mem.startsWith(u8, text, "GLIBC_")) {
                    if (parseVersion(text["GLIBC_".len..])) |v| best = @max(best orelse 0, v);
                }
            }
            if (next == 0) break;
            at += next;
        }
        return best;
    }
    return null;
}

/// The release that libc.so.6 reports: the version string in the banner
/// glibc prints when executed, "... release version 2.31.", which is also what
/// gnu_get_libc_version returns. Releases that add no symbols define no
/// GLIBC_x.y node of their own, so the newest version node is only a floor.
pub fn glibcRelease(bytes: []const u8) ?u32 {
    const marker = "release version ";
    var best: ?u32 = null;
    var from: usize = 0;
    while (mem.findPos(u8, bytes, from, marker)) |at| {
        from = at + marker.len;
        if (mem.find(u8, bytes[at -| 160..at], "GNU C Library") == null) continue;
        var end = from;
        while (end < bytes.len and end - from < 12 and (std.ascii.isDigit(bytes[end]) or bytes[end] == '.')) end += 1;
        const text = mem.trimEnd(u8, bytes[from..end], ".");
        if (parseVersion(text)) |v| best = @max(best orelse 0, v);
    }
    const nodes = glibcVersion(bytes);
    if (best == null) return nodes;
    return @max(best.?, nodes orelse 0);
}

pub fn format(buf: []u8, version: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d}", .{ version >> 16, version & 0xffff }) catch "";
}

const testing = std.testing;

fn header(buf: []u8, phoff: u64, phnum: u16, shoff: u64, shnum: u16) void {
    @memset(buf, 0);
    @memcpy(buf[0..6], "\x7fELF\x02\x01");
    mem.writeInt(u64, buf[32..40], phoff, .little);
    mem.writeInt(u64, buf[40..48], shoff, .little);
    mem.writeInt(u16, buf[54..56], 56, .little);
    mem.writeInt(u16, buf[56..58], phnum, .little);
    mem.writeInt(u16, buf[58..60], 64, .little);
    mem.writeInt(u16, buf[60..62], shnum, .little);
}

test "the interpreter of a system program identifies the libc family" {
    var buf: [256]u8 = undefined;
    header(&buf, 64, 2, 0, 0);
    mem.writeInt(u32, buf[64..68], 1, .little); // PT_LOAD
    mem.writeInt(u32, buf[120..124], 3, .little); // PT_INTERP
    const path = "/lib/ld-musl-x86_64.so.1\x00";
    mem.writeInt(u64, buf[128..136], 180, .little);
    mem.writeInt(u64, buf[152..160], path.len, .little);
    @memcpy(buf[180..][0..path.len], path);
    try testing.expectEqualStrings("/lib/ld-musl-x86_64.so.1", interpreter(&buf).?);
    try testing.expectEqual(Family.musl, family(interpreter(&buf).?));
    try testing.expectEqual(Family.glibc, family("/lib64/ld-linux-x86-64.so.2"));
    try testing.expectEqual(Family.glibc, family("/lib/ld-linux-aarch64.so.1"));
    try testing.expectEqual(Family.unknown, family("/system/bin/linker64"));
    // Truncated, out-of-range and static executables have no interpreter.
    mem.writeInt(u64, buf[152..160], 1 << 40, .little);
    try testing.expect(interpreter(&buf) == null);
    mem.writeInt(u32, buf[120..124], 1, .little);
    try testing.expect(interpreter(&buf) == null);
    try testing.expect(interpreter(buf[0..63]) == null);
    buf[4] = 1;
    try testing.expect(interpreter(&buf) == null);
}

test "glibc's version is the newest GLIBC version node" {
    var buf: [512]u8 = undefined;
    // Sections: null, verdef at 256, strtab at 384.
    header(&buf, 0, 0, 64, 3);
    const verdef = 64 + 64;
    mem.writeInt(u32, buf[verdef + 4 ..][0..4], 0x6ffffffd, .little);
    mem.writeInt(u64, buf[verdef + 24 ..][0..8], 256, .little);
    mem.writeInt(u64, buf[verdef + 32 ..][0..8], 120, .little);
    mem.writeInt(u32, buf[verdef + 40 ..][0..4], 2, .little);
    mem.writeInt(u32, buf[verdef + 44 ..][0..4], 4, .little);
    const strtab = 64 + 128;
    const names = "\x00libc.so.6\x00GLIBC_2.2.5\x00GLIBC_2.39\x00GLIBC_PRIVATE\x00";
    mem.writeInt(u64, buf[strtab + 24 ..][0..8], 384, .little);
    mem.writeInt(u64, buf[strtab + 32 ..][0..8], names.len, .little);
    @memcpy(buf[384..][0..names.len], names);
    // Four 28-byte verdef+aux records: libc.so.6, 2.2.5, 2.39, PRIVATE.
    for ([_]u32{ 1, 11, 23, 34 }, 0..) |name, i| {
        const at = 256 + i * 28;
        mem.writeInt(u32, buf[at + 12 ..][0..4], 20, .little);
        mem.writeInt(u32, buf[at + 16 ..][0..4], if (i == 3) 0 else 28, .little);
        mem.writeInt(u32, buf[at + 20 ..][0..4], name, .little);
    }
    try testing.expectEqual(@as(u32, 2 << 16 | 39), glibcVersion(&buf).?);
    var text: [16]u8 = undefined;
    try testing.expectEqualStrings("2.39", format(&text, glibcVersion(&buf).?));
    mem.writeInt(u32, buf[verdef + 40 ..][0..4], 9, .little);
    try testing.expect(glibcVersion(&buf) == null);
    try testing.expect(glibcVersion(buf[0..100]) == null);
}

test "the glibc banner reports releases that define no version node" {
    const banner = "\x00GNU C Library (Debian GLIBC 2.31-13+deb11u14) stable release version 2.31.\nCopyright";
    try testing.expectEqual(@as(u32, 2 << 16 | 31), glibcRelease(banner).?);
    try testing.expectEqual(@as(u32, 2 << 16 | 43), glibcRelease("GNU C Library (Ubuntu GLIBC 2.43-2ubuntu2.4) stable release version 2.43.").?);
    try testing.expectEqual(@as(u32, 2 << 16 | 17), glibcRelease("GNU C Library stable release version 2.17, by Roland McGrath").?);
    try testing.expect(glibcRelease("some other release version 9.9.") == null);
    try testing.expect(glibcRelease("GNU C Library release version x") == null);
}

test "version floors are short decimal pairs" {
    try testing.expectEqual(@as(u32, 2 << 16 | 17), parseVersion("2.17").?);
    try testing.expectEqual(@as(u32, 2 << 16 | 5), parseVersion("2.5.1").?);
    try testing.expect(parseVersion("2.17").? > parseVersion("2.5").?);
    for ([_][]const u8{ "", "2", "2.", ".17", "0.1", "2.x", "2.17.", "2.1.1.1", "1000.1", "+2.1", "2. 1" }) |bad| {
        try testing.expect(parseVersion(bad) == null);
    }
}
