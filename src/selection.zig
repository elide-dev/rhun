//! Distribution selection is deterministic for a given host, flavor and
//! speed hint. Only the caller decides whether to perform an online probe.
const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");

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
