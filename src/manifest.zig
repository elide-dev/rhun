//! Owned-file manifests: one `/`-separated relative path per line, the format
//! Elide's own installer and updater read. Paths use the archive member rules.
const std = @import("std");
const mem = std.mem;
const archivePath = @import("path.zig").archivePath;

/// Large enough for 30,000 maximal paths, the archive entry limit.
pub const max_bytes = 32 << 20;

/// Count the lines that can hold a path, as an allocation bound for `parse`.
pub fn bound(text: []const u8) usize {
    return mem.count(u8, text, "\n") + 1;
}

/// Validate every line and return the sorted, duplicate-free paths. Empty lines
/// and CR line endings are accepted. Anything else that is not a portable
/// relative member path, including the manifest itself, rejects the manifest.
pub fn parse(text: []const u8, name: []const u8, out: [][]const u8) ?[][]const u8 {
    var n: usize = 0;
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line.len >= 1024 or !archivePath(line) or mem.eql(u8, line, name) or n == out.len) return null;
        out[n] = line;
        n += 1;
    }
    sort(out[0..n]);
    var unique: usize = 0;
    for (out[0..n]) |path| {
        if (unique != 0 and mem.eql(u8, out[unique - 1], path)) continue;
        out[unique] = path;
        unique += 1;
    }
    return out[0..unique];
}

fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
    return mem.order(u8, lhs, rhs) == .lt;
}

/// Byte order, the same as `LC_ALL=C sort`.
pub fn sort(paths: [][]const u8) void {
    mem.sort([]const u8, paths, {}, less);
}

pub fn contains(sorted: []const []const u8, path: []const u8) bool {
    var lo: usize = 0;
    var hi = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (mem.order(u8, sorted[mid], path)) {
            .eq => return true,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return false;
}

/// A manifest name is one portable component that cannot be confused with
/// Rhun's guided-install receipt.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 63 or mem.findScalar(u8, name, '/') != null or !archivePath(name)) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    return !mem.eql(u8, name, ".install-receipt");
}

const testing = std.testing;
test "manifests are validated, sorted and deduplicated" {
    var out: [8][]const u8 = undefined;
    const text = "lib/b.so\r\nbin/elide\n\nREADME.txt\nbin/elide\n";
    try testing.expectEqual(6, bound(text));
    const paths = parse(text, ".elide-manifest", &out).?;
    try testing.expectEqual(3, paths.len);
    try testing.expectEqualStrings("README.txt", paths[0]);
    try testing.expectEqualStrings("bin/elide", paths[1]);
    try testing.expectEqualStrings("lib/b.so", paths[2]);
    try testing.expect(contains(paths, "bin/elide") and contains(paths, "lib/b.so") and contains(paths, "README.txt"));
    try testing.expect(!contains(paths, "bin") and !contains(paths, "lib/b") and !contains(paths, "zzz") and !contains(paths, ""));
    try testing.expectEqual(0, parse("", "m", &out).?.len);
    try testing.expectEqual(0, parse("\n\r\n", "m", &out).?.len);
}

test "manifest lines cannot escape, name the manifest or exceed the bound" {
    var out: [2][]const u8 = undefined;
    for ([_][]const u8{ "../x", "/etc/passwd", "a/../b", "a\\b", "a//b", "a/", "C:/x", "aux", "a\x00b", ".elide-manifest", " x\t" }) |bad| {
        try testing.expect(parse(bad, ".elide-manifest", &out) == null);
    }
    try testing.expect(parse("a\nb\nc\n", "m", &out) == null);
    try testing.expect(parse("x" ** 1024, "m", &out) == null);
    try testing.expect(validName(".elide-manifest") and validName(".install-manifest") and validName("MANIFEST"));
    for ([_][]const u8{ "", ".", "..", "a/b", ".install-receipt", "con", "a b", "x" ** 64 }) |bad| try testing.expect(!validName(bad));
}
