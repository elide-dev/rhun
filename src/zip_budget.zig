//! ZIP block output is only one consumer of memory. Leave room for the
//! mapped archive, filesystem cache, other install phases and the caller.
const std = @import("std");
const mem = std.mem;
const c = @import("libc.zig");

extern fn archive_physical_memory() u64;

const ceiling = 384;
const unknown = std.math.maxInt(u64);
pub const Budget = struct {
    mib: usize,
    source: enum { override, cgroup, physical, fallback },
};

fn number(value: []const u8) ?u64 {
    for (value) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseUnsigned(u64, value, 10) catch null;
}

fn automatic(physical: u64, limit: u64) Budget {
    const ram = if (physical == 0) unknown else physical;
    const available = @min(ram, limit);
    if (available == unknown) return .{ .mib = ceiling, .source = .fallback };
    return .{
        .mib = @min(ceiling, available >> 25), // 1/32 of memory, in whole MiB
        .source = if (limit < ram) .cgroup else .physical,
    };
}

fn read(path: [:0]const u8, buf: []u8) []const u8 {
    const file = c.fopen(path.ptr, "r") orelse return "";
    defer _ = c.fclose(file);
    const n = c.fread(buf.ptr, 1, buf.len, file);
    if (n == buf.len or c.ferror(file) != 0) return "";
    return mem.trimEnd(u8, buf[0..n], "\r\n");
}

// Standard Linux mounts. A container may see its own group at the mount
// root, while a systemd service may inherit a tighter limit from a parent.
fn membership(groups: []const u8, v2: bool) []const u8 {
    var lines = mem.splitScalar(u8, groups, '\n');
    while (lines.next()) |line| {
        var fields = mem.splitScalar(u8, line, ':');
        _ = fields.next();
        const controllers = fields.next() orelse continue;
        if (v2) {
            if (controllers.len != 0) continue;
        } else {
            var names = mem.splitScalar(u8, controllers, ',');
            while (names.next()) |name| {
                if (mem.eql(u8, name, "memory")) break;
            } else continue;
        }
        const path = fields.rest();
        if (path.len == 0 or path[0] != '/') continue;
        var parts = mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (mem.eql(u8, part, "..") or mem.eql(u8, part, ".")) return "";
        }
        return mem.trimEnd(u8, path, "/");
    }
    return "";
}

fn linuxLimit(groups: []const u8, comptime readFile: anytype) u64 {
    var limit: u64 = unknown;
    var buf: [64]u8 = undefined;
    var path: [4096]u8 = undefined;
    for ([_]bool{ true, false }) |v2| {
        const root = if (v2) "/sys/fs/cgroup" else "/sys/fs/cgroup/memory";
        const file = if (v2) "/memory.max" else "/memory.limit_in_bytes";
        var group = membership(groups, v2);
        while (true) {
            if (std.fmt.bufPrintZ(&path, "{s}{s}{s}", .{ root, group, file })) |name| {
                const value = readFile(name, &buf);
                if (number(value)) |bytes| limit = @min(limit, bytes);
            } else |_| {}
            if (group.len == 0) break;
            group = group[0..mem.findScalarLast(u8, group, '/').?];
        }
    }
    return limit;
}

pub fn detect() Budget {
    if (number(c.span(c.getenv("RHUN_ZIP_BUFFER_MIB")))) |mib|
        return .{ .mib = @min(ceiling, mib), .source = .override };
    return host();
}

pub fn host() Budget {
    var groups: [4096]u8 = undefined;
    const limit = if (c.isLinux()) linuxLimit(read("/proc/self/cgroup", &groups), read) else unknown;
    return automatic(archive_physical_memory(), limit);
}

test "smallest memory constraint sets ZIP block budget" {
    try std.testing.expectEqual(16, automatic(16 << 30, 512 << 20).mib);
    try std.testing.expectEqual(32, automatic(1 << 30, unknown).mib);
    try std.testing.expectEqual(64, automatic(0, 2 << 30).mib);
    try std.testing.expectEqual(384, automatic(32 << 30, unknown).mib);
    try std.testing.expectEqual(384, automatic(0, unknown).mib);
    try std.testing.expectEqual(0, automatic(1 << 30, 0).mib);
    for ([_][]const u8{ "", "max", "-1", "1_2", "18446744073709551616" }) |bad|
        try std.testing.expect(number(bad) == null);
}

test "Linux cgroup limits include parents and ignore unlimited or unsafe paths" {
    const fixture = struct {
        fn get(path: [:0]const u8, _: []u8) []const u8 {
            if (mem.eql(u8, path, "/sys/fs/cgroup/job/step/memory.max")) return "max";
            if (mem.eql(u8, path, "/sys/fs/cgroup/job/memory.max")) return "536870912";
            if (mem.eql(u8, path, "/sys/fs/cgroup/memory/runner/memory.limit_in_bytes")) return "268435456";
            if (mem.eql(u8, path, "/sys/fs/cgroup/memory.max")) return "1073741824";
            return "";
        }
    };
    try std.testing.expectEqual(512 << 20, linuxLimit("0::/job/step", fixture.get));
    try std.testing.expectEqual(256 << 20, linuxLimit("2:cpu,memory:/runner\n0::/job", fixture.get));
    try std.testing.expectEqual(1 << 30, linuxLimit("0::/", fixture.get));
    try std.testing.expectEqualStrings("", membership("0::/../../job", true));
}
