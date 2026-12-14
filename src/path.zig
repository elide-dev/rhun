// Portable member and relative link policy. All components must be valid.
const std = @import("std");

fn valid(part: []const u8) bool {
    if (part.len == 0) return false;
    switch (part[part.len - 1]) {
        '.', ' ' => return false,
        else => {},
    }

    var stem: [4]u8 = undefined;
    var n: usize = 0;
    for (part) |c| {
        if (c == '.' or n == stem.len) break;
        stem[n] = std.ascii.toLower(c);
        n += 1;
    }
    if (n == 3 and (part.len == 3 or part[3] == '.')) {
        for ([_][]const u8{ "con", "aux", "prn", "nul" }) |name| {
            if (std.mem.eql(u8, stem[0..3], name)) return false;
        }
    }
    if (n == 4 and (part.len == 4 or part[4] == '.') and std.ascii.isDigit(stem[3])) {
        if (std.mem.eql(u8, stem[0..3], "com") or std.mem.eql(u8, stem[0..3], "lpt")) return false;
    }
    return true;
}

pub fn archivePath(path: []const u8) bool {
    var start: usize = 0;
    for (path, 0..) |c, i| {
        switch (c) {
            '/' => {
                if (!valid(path[start..i])) return false;
                start = i + 1;
            },
            'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '+', ' ', '(', ')' => {},
            else => return false,
        }
    }
    return valid(path[start..]);
}
test "portable member names and 100000 seeded component combinations" {
    const parts = [_][]const u8{ "a", "bin", "doc.tar", ".file", "New folder (2)", "C++", "com10", "console", "lptx.log", "A_b-3", "", "nul", "com0", "AUX.x", "pRn", "cOn.txt", "lPt9.log", "..", "end.", "space ", "x:y" };
    var path: [512]u8 = @splat('a');
    try std.testing.expect(archivePath(&path));
    for (parts, 0..) |part, i| try std.testing.expectEqual(i < 10, archivePath(part));
    var state: u32 = 2026;
    for (0..100000) |i| {
        var n: usize = 0;
        var ok = true;
        for (0..1 + i % 8) |j| {
            state = state *% 1664525 +% 1013904223;
            const k = state % parts.len;
            const part = parts[k];
            if (j > 0) {
                path[n] = '/';
                n += 1;
            }
            @memcpy(path[n .. n + part.len], part);
            n += part.len;
            ok = ok and k < 10;
        }
        try std.testing.expectEqual(ok, archivePath(path[0..n]));
    }
}
