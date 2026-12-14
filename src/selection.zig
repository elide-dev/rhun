//! Distribution selection is deterministic for a given host, flavor and
//! speed hint. Only the caller decides whether to perform an online probe.
const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");
const hostlibc = @import("hostlibc.zig");

pub const Host = struct { family: hostlibc.Family = .unknown, glibc: ?u32 = null };

/// A row without a requirement, a musl row (built to need no glibc) and a
/// glibc row on an unidentified host all fit. Unknown versions are trusted.
pub fn libcFits(asset: *const a.Asset, host: Host) bool {
    const libc = mem.sliceTo(&asset.libc, 0);
    if (!mem.eql(u8, libc, "glibc")) return true;
    return switch (host.family) {
        .unknown => true,
        .musl => false,
        .glibc => if (host.glibc) |v| v >= asset.glibc else true,
    };
}

/// The row that would be used for `variant`, ignoring CPU and format.
pub fn first(assets: []a.Asset, os: []const u8, arch: []const u8, variant: []const u8) ?*a.Asset {
    for (assets) |*asset| {
        if (mem.eql(u8, os, mem.sliceTo(&asset.os, 0)) and mem.eql(u8, arch, mem.sliceTo(&asset.arch, 0)) and
            mem.eql(u8, variant, mem.sliceTo(&asset.flavor, 0))) return asset;
    }
    return null;
}

/// When the host cannot run the default variant's glibc build, the first musl
/// row for the same OS and architecture supplies the variant instead.
pub fn libcFallback(assets: []a.Asset, os: []const u8, arch: []const u8, variant: []const u8, host: Host) ?*a.Asset {
    const chosen = first(assets, os, arch, variant) orelse return null;
    if (libcFits(chosen, host)) return null;
    for (assets) |*asset| {
        if (mem.eql(u8, os, mem.sliceTo(&asset.os, 0)) and mem.eql(u8, arch, mem.sliceTo(&asset.arch, 0)) and
            mem.eql(u8, mem.sliceTo(&asset.libc, 0), "musl")) return asset;
    }
    return null;
}

pub const Candidates = struct {
    compressed: ?*a.Asset = null,
    stored: ?*a.Asset = null,
    tuned: bool = false,

    pub fn match(assets: []a.Asset, os: []const u8, arch: []const u8, variant: []const u8, avx2: bool) Candidates {
        var result = Candidates{};
        for (assets) |*asset| {
            if (!mem.eql(u8, os, mem.sliceTo(&asset.os, 0)) or !mem.eql(u8, arch, mem.sliceTo(&asset.arch, 0)) or
                !mem.eql(u8, variant, mem.sliceTo(&asset.flavor, 0))) continue;
            const cpu = mem.sliceTo(&asset.cpu, 0);
            const optimized = mem.eql(u8, cpu, "avx2");
            if (optimized and !avx2) continue;
            if (!optimized and (result.tuned or !mem.eql(u8, cpu, "base"))) continue;
            if (!result.tuned and optimized) result = .{ .tuned = true };
            if (mem.eql(u8, mem.sliceTo(&asset.format, 0), "store")) result.stored = asset else result.compressed = asset;
        }
        return result;
    }
    pub fn pick(self: Candidates, mbps: f64, jobs: c_int) ?*a.Asset {
        const zip = self.compressed orelse return self.stored;
        const stored = self.stored orelse return zip;
        // Estimate sequential network and decode costs using per-core MB/s.
        const threads: f64 = @floatFromInt(jobs);
        const decode = @as(f64, @floatFromInt(zip.size)) * (8.0 / mbps + 1.0 / (threads * 100));
        const copy = @as(f64, @floatFromInt(stored.size)) * (8.0 / mbps + 1.0 / (threads * 1500));
        return if (copy < decode) stored else zip;
    }
};
test "a musl row replaces a glibc default only when the host needs it" {
    var assets = std.mem.zeroes([3]a.Asset);
    for (&assets, [_][]const u8{ "default", "musl", "default" }, [_][]const u8{ "glibc", "musl", "" }, [_][]const u8{ "linux", "linux", "macos" }) |*asset, flavor, libc, os| {
        @memcpy(asset.os[0..os.len], os);
        @memcpy(asset.arch[0..5], "amd64");
        @memcpy(asset.flavor[0..flavor.len], flavor);
        @memcpy(asset.libc[0..libc.len], libc);
    }
    assets[0].glibc = 2 << 16 | 17;
    const v = hostlibc.parseVersion;
    const t = std.testing;
    try t.expect(libcFallback(&assets, "linux", "amd64", "default", .{ .family = .musl }).? == &assets[1]);
    try t.expect(libcFallback(&assets, "linux", "amd64", "default", .{ .family = .glibc, .glibc = v("2.12") }).? == &assets[1]);
    try t.expect(libcFallback(&assets, "linux", "amd64", "default", .{ .family = .glibc, .glibc = v("2.17") }) == null);
    try t.expect(libcFallback(&assets, "linux", "amd64", "default", .{ .family = .glibc, .glibc = v("2.39") }) == null);
    try t.expect(libcFallback(&assets, "linux", "amd64", "default", .{ .family = .glibc }) == null);
    try t.expect(libcFallback(&assets, "linux", "amd64", "default", .{}) == null);
    try t.expect(libcFallback(&assets, "linux", "arm64", "default", .{ .family = .musl }) == null);
    try t.expect(libcFallback(&assets, "macos", "amd64", "default", .{ .family = .musl }) == null);
    // Without a musl row the default stays, and an unannotated default always fits.
    @memset(&assets[1].libc, 0);
    try t.expect(libcFallback(&assets, "linux", "amd64", "default", .{ .family = .musl }) == null);
    @memset(&assets[0].libc, 0);
    try t.expect(libcFits(&assets[0], .{ .family = .musl }));
}

test "CPU selection precedes transfer estimate and ignores order" {
    var assets = std.mem.zeroes([4]a.Asset);
    for (&assets, 0..) |*asset, i| {
        @memcpy(asset.os[0..5], "linux");
        @memcpy(asset.arch[0..5], "amd64");
        @memcpy(asset.flavor[0..4], "mini");
        @memcpy(asset.cpu[0..4], if (i < 2) "avx2" else "base");
        if (i % 2 == 0) {
            asset.size = 900;
            @memcpy(asset.format[0..3], "zip");
        } else {
            asset.size = 1000;
            @memcpy(asset.format[0..5], "store");
        }
    }
    const fast = Candidates.match(&assets, "linux", "amd64", "mini", true);
    const base = Candidates.match(&assets, "linux", "amd64", "mini", false);
    try std.testing.expect(fast.pick(10, 4).? == &assets[0]);
    try std.testing.expect(fast.pick(10000, 4).? == &assets[1]);
    try std.testing.expect(base.pick(10, 4).? == &assets[2]);
    try std.testing.expect(base.pick(10000, 4).? == &assets[3]);
    try std.testing.expect(Candidates.match(&assets, "linux", "arm64", "mini", true).pick(10, 1) == null);
    try std.testing.expect(Candidates.match(&assets, "macos", "amd64", "mini", true).pick(10, 1) == null);
    try std.testing.expect(Candidates.match(&assets, "linux", "amd64", "default", true).pick(10, 1) == null);
}
