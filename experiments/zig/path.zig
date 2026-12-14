// Standalone policy trial. The C ABI caller owns the buffer for this call.
const std = @import("std");

pub const panic = std.debug.FullPanic(fail);
fn fail(_: []const u8, _: ?usize) noreturn {
    @trap();
}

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

export fn zig_archive_path(ptr: [*]const u8, len: usize) bool {
    const path = ptr[0..len];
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
