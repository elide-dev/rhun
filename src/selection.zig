//! Distribution selection is deterministic for a given host, flavor and
//! speed hint. Only the caller decides whether to perform an online probe.
const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");

pub fn version(value: []const u8) ?u32 {
    const dot = mem.findScalar(u8, value, '.') orelse return null;
    for (value, 0..) |ch, i| if (i != dot and !std.ascii.isDigit(ch)) return null;
    const major = std.fmt.parseUnsigned(u16, value[0..dot], 10) catch return null;
    const minor = std.fmt.parseUnsigned(u16, value[dot + 1 ..], 10) catch return null;
    return if (major == 0) null else (@as(u32, major) << 16) | minor;
}

// Windows compares the full build after the major/minor pair. Linux and
// macOS continue to compare just the pair.
pub fn minimum(requirement: []const u8) ?u64 {
    if (mem.startsWith(u8, requirement, "windows>=")) {
        const raw = requirement["windows>=".len..];
        const dot = mem.findScalarLast(u8, raw, '.') orelse return null;
        const pair = version(raw[0..dot]) orelse return null;
        const digits = raw[dot + 1 ..];
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
        const build = std.fmt.parseUnsigned(u32, digits, 10) catch return null;
        return (@as(u64, pair) << 32) | build;
    }
    if (mem.startsWith(u8, requirement, "glibc>=") or mem.startsWith(u8, requirement, "macos>="))
        return version(requirement[7..]) orelse return null;
    return null;
}

// Read the version in the host libc banner. The installer itself is statically
// linked, and probing with ldd/getconf would execute ambient PATH programs.
fn banner(bytes: []const u8) ?u32 {
    const marker = "release version ";
    const pos = mem.find(u8, bytes, marker) orelse return null;
    const tail = bytes[pos + marker.len ..];
    // A read can end in the middle of a version. Wait for its delimiter
    // in the overlapping next chunk instead of accepting a truncated minor.
    const end = mem.findNone(u8, tail, "0123456789.") orelse return null;
    return version(mem.trimEnd(u8, tail[0..end], "."));
}

pub fn hostGlibc() u32 {
    const c = @import("libc.zig");
    if (!c.isLinux()) return 0;
    const paths = [_][*:0]const u8{
        if (c.isAmd64()) "/lib/x86_64-linux-gnu/libc.so.6" else "/lib/aarch64-linux-gnu/libc.so.6",
        if (c.isAmd64()) "/usr/lib/x86_64-linux-gnu/libc.so.6" else "/usr/lib/aarch64-linux-gnu/libc.so.6",
        "/lib64/libc.so.6",
        "/lib/libc.so.6",
        "/usr/lib64/libc.so.6",
        "/usr/lib/libc.so.6",
    };
    for (paths) |path| {
        const file = c.fopen(path, "rb") orelse continue;
        defer _ = c.fclose(file);
        var buf: [32768 + 64]u8 = undefined;
        var overlap: usize = 0;
        for (0..512) |_| {
            const n = c.fread(buf[overlap..].ptr, 1, 32768, file);
            if (n == 0) break;
            const bytes = buf[0 .. overlap + n];
            if (banner(bytes)) |v| return v;
            if (n < 32768) break;
            overlap = 64;
            @memcpy(buf[0..64], bytes[bytes.len - 64 ..]);
        }
    }
    return 0;
}

// Read the product version directly. Darwin kernel releases and macOS
// marketing versions do not share a stable numbering scheme.
fn productVersion(plist: []const u8) ?u32 {
    const key = "<key>ProductVersion</key>";
    const start = mem.find(u8, plist, key) orelse return null;
    const value = mem.trimStart(u8, plist[start + key.len ..], " \t\r\n");
    if (!mem.startsWith(u8, value, "<string>")) return null;
    const end = mem.find(u8, value, "</string>") orelse return null;
    const raw = value["<string>".len..end];
    if (version(raw)) |v| return v;
    const dot = mem.findScalarLast(u8, raw, '.') orelse return null;
    const patch = raw[dot + 1 ..];
    if (patch.len == 0) return null;
    for (patch) |ch| if (!std.ascii.isDigit(ch)) return null;
    return version(raw[0..dot]);
}

pub fn hostMacOS() u32 {
    const c = @import("libc.zig");
    const file = c.fopen("/System/Library/CoreServices/SystemVersion.plist", "rb") orelse return 0;
    defer _ = c.fclose(file);
    var buf: [16384]u8 = undefined;
    const n = c.fread(&buf, 1, buf.len, file);
    return productVersion(buf[0..n]) orelse 0;
}

pub const Request = struct {
    component: []const u8 = "",
    format: []const u8 = "",
    digest: []const u8 = "",
    libc: []const u8 = "",
    host_version: u64 = 0,
};

// Normalize both descriptor/CLI names and the suffixes used by publishers.
pub fn archiveFormat(value: []const u8) ?[]const u8 {
    const name = if (mem.startsWith(u8, value, ".")) value[1..] else value;
    inline for (.{ "zip", "store", "tgz", "txz", "tzst" }) |fmt| {
        if (std.ascii.eqlIgnoreCase(name, fmt)) return fmt;
    }
    if (std.ascii.eqlIgnoreCase(name, "tar.gz")) return "tgz";
    if (std.ascii.eqlIgnoreCase(name, "tar.xz")) return "txz";
    inline for (.{ "tar.zst", "tar.zstd", "tzstd", "zst", "zstd" }) |ext| {
        if (std.ascii.eqlIgnoreCase(name, ext)) return "tzst";
    }
    return null;
}
pub fn suffix(path: []const u8) ?[]const u8 {
    const file = path[(if (mem.findLastAny(u8, path, "/\\")) |last| last + 1 else 0)..];
    var dots = mem.splitScalar(u8, file, '.');
    _ = dots.next();
    while (dots.peek() != null) {
        if (archiveFormat(dots.rest())) |fmt| return fmt;
        _ = dots.next();
    }
    return null;
}

pub const Candidates = struct {
    // The parser permits one row per codec at a given ABI and CPU level.
    assets: [5]*a.Asset = undefined,
    count: usize = 0,
    accelerated: bool = false,
    tuned: bool = false,
    preferred: bool = false,
    // A row satisfying every other constraint was blocked by its ABI floor.
    required_version: u64 = 0,

    pub fn match(assets: []a.Asset, os: []const u8, arch: []const u8, variant: []const u8, avx2: bool, request: Request) Candidates {
        var result = Candidates{};
        for (assets) |*asset| {
            if (!mem.eql(u8, os, mem.sliceTo(&asset.os, 0)) or !mem.eql(u8, arch, mem.sliceTo(&asset.arch, 0)) or
                !mem.eql(u8, variant, mem.sliceTo(&asset.flavor, 0)) or
                !mem.eql(u8, request.component, mem.sliceTo(&asset.component, 0))) continue;
            const requirement = mem.sliceTo(&asset.requirement, 0);
            const glibc = mem.startsWith(u8, requirement, "glibc>=");
            if (request.libc.len != 0) {
                if (!mem.eql(u8, request.libc, if (glibc) "glibc" else requirement)) continue;
            }
            const optimized = mem.eql(u8, mem.sliceTo(&asset.cpu, 0), "avx2");
            if (optimized and !avx2) continue;
            const format = mem.sliceTo(&asset.format, 0);
            const allowed = (request.format.len == 0 or mem.eql(u8, request.format, format)) and
                (request.digest.len == 0 or @import("digest.zig").matches(asset, request.digest));
            if (requirement.len != 0 and !mem.eql(u8, requirement, "musl")) {
                const floor = minimum(requirement) orelse continue;
                if (request.host_version < floor) {
                    if (allowed) result.required_version = floor;
                    continue;
                }
            }
            // Choose the compatible ABI first, even for a local file. Never
            // silently switch ABI to satisfy a format or a digest constraint.
            if (!glibc and result.preferred) continue;
            if (glibc and !result.preferred) result = .{ .preferred = true };
            if (!allowed) continue;
            if (!optimized and result.tuned) continue;
            if (optimized and !result.tuned) result = .{ .tuned = true, .preferred = glibc };
            result.assets[result.count] = asset;
            result.count += 1;
            result.accelerated = avx2 or mem.eql(u8, arch, "arm64");
        }
        return result;
    }

    // Compare sequential wire and decode times, in microseconds. These are
    // conservative throughput estimates, not a claim about a particular CPU.
    // Count parallel ZIP workers only up to the number of published entries.
    // A plain tar stream may have just one frame, even on a many-core host.
    fn cost(self: *const Candidates, asset: *const a.Asset, mbps: f64, jobs: c_int) f64 {
        const fmt = mem.sliceTo(&asset.format, 0);
        const wire: f64 = @floatFromInt(asset.size);
        // Competing formats unpack the same tree. Avoid rewarding a small
        // archive twice when publishers omit the contents directive.
        var fallback: u64 = 0;
        for (self.assets[0..self.count]) |other| fallback = @max(fallback, other.expanded, other.size);
        const expanded: f64 = @floatFromInt(if (asset.expanded > 0) asset.expanded else fallback);
        const workers: f64 = @floatFromInt(@min(@as(u32, @intCast(jobs)), if (asset.entries > 0) asset.entries else 8, 8));
        const cpu: f64 = if (self.accelerated) 1.15 else 1.0;
        // Two-worker Elide extraction measured ~99 MB/s expanded on
        // arm64. For missing inventories use the smaller wire-size proxy
        // (~28 MB/s on the two-worker Linux CI run in #39).
        const xz_rate: f64 = if (jobs >= 8) 135 else if (asset.expanded > 0) 90 else 30;
        const rate: f64 = if (mem.eql(u8, fmt, "store")) 1800 * workers else if (mem.eql(u8, fmt, "zip")) 300 * workers * cpu else if (mem.eql(u8, fmt, "tgz")) 225 else if (mem.eql(u8, fmt, "tzst")) 750 * cpu else xz_rate;
        return wire * 8 / @max(mbps, 0.01) + expanded / rate;
    }
    fn preference(asset: *const a.Asset, jobs: c_int) u8 {
        const fmt = mem.sliceTo(&asset.format, 0);
        if (mem.eql(u8, fmt, "tzst")) return 0;
        if (mem.eql(u8, fmt, "txz")) return if (jobs >= 8) 1 else 4;
        if (mem.eql(u8, fmt, "tgz")) return 2;
        return 3; // Stored and compressed ZIPs compete on estimated time.
    }

    fn pickByTime(self: *const Candidates, times: []const f64, jobs: c_int) ?*a.Asset {
        if (self.count == 0) return null;
        // Anchor the inclusive 15% window to the global minimum. Comparing
        // each candidate to the last winner would make row order matter.
        const limit = mem.min(f64, times) * 115;
        var best: ?usize = null;
        for (self.assets[0..self.count], times, 0..) |asset, time, i| {
            if (time * 100 > limit) continue;
            if (best) |j| {
                const prior = self.assets[j];
                const rank = preference(asset, jobs);
                const previous = preference(prior, jobs);
                if (rank > previous) continue;
                if (rank == previous and (time > times[j] or
                    (time == times[j] and mem.order(u8, &asset.format, &prior.format) != .lt))) continue;
            }
            best = i;
        }
        return self.assets[best.?];
    }

    pub fn pick(self: *const Candidates, mbps: f64, jobs: c_int) ?*a.Asset {
        var times: [5]f64 = undefined;
        for (self.assets[0..self.count], 0..) |asset, i| times[i] = self.cost(asset, mbps, jobs);
        return self.pickByTime(times[0..self.count], jobs);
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
    const fast = Candidates.match(&assets, "linux", "amd64", "mini", true, .{});
    const base = Candidates.match(&assets, "linux", "amd64", "mini", false, .{});
    try std.testing.expect(fast.pick(10, 4).? == &assets[0]);
    try std.testing.expect(fast.pick(10000, 4).? == &assets[1]);
    try std.testing.expect(base.pick(10, 4).? == &assets[2]);
    try std.testing.expect(base.pick(10000, 4).? == &assets[3]);
    try std.testing.expect(Candidates.match(&assets, "linux", "arm64", "mini", true, .{}).pick(10, 1) == null);
    try std.testing.expect(Candidates.match(&assets, "macos", "amd64", "mini", true, .{}).pick(10, 1) == null);
    try std.testing.expect(Candidates.match(&assets, "linux", "amd64", "default", true, .{}).pick(10, 1) == null);
}

test "glibc version comparison and musl fallback are independent of row order" {
    const expect = std.testing.expect;
    try expect(banner("GNU C Library (Debian GLIBC 2.36-9) stable release version 2.36.\n").? == version("2.36").?);
    try expect(banner("stable release version 2.1") == null);
    try expect(version("2.9").? < version("2.17").?);
    for ([_][]const u8{ "0.0", ".2", "2.", "2.1.7", "+2.4", "2.1_7", "2.65536" }) |bad| try expect(version(bad) == null);
    var assets = mem.zeroes([3]a.Asset);
    for (&assets, 0..) |*asset, i| {
        @memcpy(asset.os[0..5], "linux");
        @memcpy(asset.arch[0..5], "amd64");
        @memcpy(asset.flavor[0..7], "default");
        @memcpy(asset.cpu[0..4], "base");
        @memcpy(asset.format[0..3], if (i == 2) "txz" else "zip");
        if (i == 1) @memcpy(asset.requirement[0..4], "musl") else @memcpy(asset.requirement[0..11], "glibc>=2.17");
        asset.size = if (i == 0) 30 else 20;
    }
    for (0..2) |_| {
        for ([_]Request{ .{}, .{ .host_version = version("2.16").? }, .{ .host_version = version("2.17").? }, .{ .libc = "glibc", .host_version = version("2.17").?, .format = "zip" }, .{ .libc = "musl", .host_version = version("3.0").? } }, [_]usize{ 1, 1, 0, 0, 1 }) |request, index| {
            const choice = Candidates.match(&assets, "linux", "amd64", "default", false, request).pick(100, 1);
            try expect(choice == &assets[if (assets[0].size == 30) index else 2 - index]);
        }
        for ([_]u32{ 0, version("2.16").? }) |host| {
            const blocked = Candidates.match(&assets, "linux", "amd64", "default", false, .{ .libc = "glibc", .host_version = host });
            try expect(blocked.count == 0 and blocked.required_version == version("2.17").?);
            const missing = Candidates.match(&assets, "linux", "amd64", "default", false, .{ .format = "tgz", .host_version = host });
            try expect(missing.count == 0 and missing.required_version == 0);
        }
        mem.reverse(a.Asset, &assets);
    }
}

test "suffix aliases and bandwidth, CPU budget and inventory guide decoding" {
    for ([_][]const u8{ "a.TXZ", "a.tar.xz", "dir.xz/a.b.TAR.XZ" }) |s| try std.testing.expectEqualStrings("txz", suffix(s).?);
    for ([_][]const u8{ "a.tzst", "a.tar.zst", "a.tar.zstd", "a.ZST" }) |s| try std.testing.expectEqualStrings("tzst", suffix(s).?);
    try std.testing.expectEqualStrings("tgz", suffix("a.tar.gz").?);
    try std.testing.expect(suffix("dir.tgz/a") == null);
    var assets = mem.zeroes([3]a.Asset);
    for (&assets, [_][]const u8{ "txz", "tzst", "zip" }, [_]u64{ 45, 65, 80 }) |*asset, fmt, size| {
        @memcpy(asset.format[0..fmt.len], fmt);
        asset.size = size * 1000000;
        asset.expanded = 220000000;
        asset.entries = 1000;
    }
    for (0..2) |_| {
        const set = Candidates.match(&assets, "", "", "", true, .{});
        try std.testing.expectEqualStrings("txz", mem.sliceTo(&set.pick(10, 8).?.format, 0));
        try std.testing.expectEqualStrings("tzst", mem.sliceTo(&set.pick(10000, 1).?.format, 0));
        try std.testing.expectEqualStrings("zip", mem.sliceTo(&set.pick(10000, 8).?.format, 0));
        mem.reverse(a.Asset, &assets);
    }
}

test "codec preference is bounded by 115 percent of the fastest estimate" {
    var assets = mem.zeroes([5]a.Asset);
    for (&assets, [_][]const u8{ "zip", "tgz", "txz", "tzst", "store" }) |*asset, name| {
        @memcpy(asset.format[0..name.len], name);
    }
    const set = Candidates.match(&assets, "", "", "", false, .{});
    const expect = std.testing.expect;
    try expect(set.pickByTime(&.{ 100, 105, 110, 115, 105 }, 8).? == &assets[3]);
    try expect(set.pickByTime(&.{ 100, 105, 110, 115.01, 105 }, 8).? == &assets[2]);
    try expect(set.pickByTime(&.{ 100, 110, 120, 130, 105 }, 8).? == &assets[1]);
    try expect(set.pickByTime(&.{ 100, 116, 120, 130, 105 }, 8).? == &assets[0]);
    try expect(set.pickByTime(&.{ 101, 116, 120, 130, 100 }, 8).? == &assets[4]);
}

test "Elide without expanded sizes favors fast decode on small runners" {
    var assets = mem.zeroes([3]a.Asset);
    var set = Candidates{ .count = 3 };
    for (&assets, [_][]const u8{ "txz", "tgz", "zip" }, [_]u64{ 472, 670, 672 }, 0..) |*asset, name, size, i| {
        @memcpy(asset.format[0..3], name);
        asset.size = size * 1000000;
        set.assets[i] = asset;
    }
    for (1..8) |n| {
        try std.testing.expect(set.pick(1000, @intCast(n)).? != &assets[0]);
        try std.testing.expect(set.pick(10, @intCast(n)).? == &assets[0]);
    }
    try std.testing.expect(set.pickByTime(&.{ 100, 105, 108 }, 2).? == &assets[1]);
    try std.testing.expect(set.pickByTime(&.{ 100, 105, 108 }, 8).? == &assets[0]);
}

test "macOS product versions and deployment minimums" {
    const key = "<key>ProductVersion</key>\n\t<string>";
    try std.testing.expectEqual(version("12.3"), productVersion(key ++ "12.3.1</string>"));
    try std.testing.expectEqual(version("26.0"), productVersion(key ++ "26.0</string>"));
    try std.testing.expect(productVersion(key ++ "13.0.x</string>") == null);
    try std.testing.expect(productVersion("<key>ProductBuildVersion</key><string>24.0</string>") == null);
    var assets = mem.zeroes([1]a.Asset);
    @memcpy(assets[0].os[0..5], "macos");
    @memcpy(assets[0].requirement[0..11], "macos>=12.3");
    for ([_]u32{ 0, version("12.2").?, version("12.3").?, version("13.0").? }) |host| {
        const choices = Candidates.match(&assets, "macos", "", "", false, .{ .host_version = host });
        try std.testing.expectEqual(host >= version("12.3").?, choices.count == 1);
    }
}

test "Windows compares numeric build, minor and major and rejects missing detection" {
    const floor = minimum("windows>=10.0.22000").?;
    try std.testing.expect(minimum("windows>=10.0.9999").? < floor);
    try std.testing.expect(minimum("windows>=10.1.1").? > floor);
    try std.testing.expect(minimum("windows>=11.0.1").? > floor);
    for ([_][]const u8{ "10.0", "10.0.", "10.0.1.2", "10.0.2_1", "10.0.-1", "10.0.4294967296", "0.1.2" }) |bad| {
        var buf: [64]u8 = undefined;
        try std.testing.expect(minimum(try std.fmt.bufPrint(&buf, "windows>={s}", .{bad})) == null);
    }
    var assets = mem.zeroes([1]a.Asset);
    @memcpy(assets[0].os[0..7], "windows");
    const requirement = "windows>=10.0.22000";
    @memcpy(assets[0].requirement[0..requirement.len], requirement);
    for ([_]u64{ 0, floor - 1, floor, floor + 1 }) |host| {
        const choices = Candidates.match(&assets, "windows", "", "", false, .{ .host_version = host });
        try std.testing.expectEqual(host >= floor, choices.count == 1);
        try std.testing.expectEqual(if (host < floor) floor else 0, choices.required_version);
    }
}
