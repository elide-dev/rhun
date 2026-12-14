//! Pure path policy for descriptor-controlled destinations. The caller reads
//! the environment; these functions only combine already-checked values.
const std = @import("std");

pub const Scope = enum(u8) { none = 0, home = 1, data = 2 };

pub const Env = struct {
    home: []const u8 = "",
    xdg_data_home: []const u8 = "",
    local_app_data: []const u8 = "",
};

/// A path is absolute for the host, accepting drive and Cosmopolitan forms on Windows.
pub fn absolute(path: []const u8, windows: bool) bool {
    if (!windows) return std.mem.startsWith(u8, path, "/");
    return path.len >= 3 and ((path[0] == '/' and std.ascii.isAlphabetic(path[1]) and path[2] == '/') or
        (std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\')));
}

/// `home`: `$HOME/NAME`. `data`: `${XDG_DATA_HOME:-$HOME/.local/share}/NAME` on
/// Unix, `%LOCALAPPDATA%\NAME` on Windows with the same home fallback.
pub fn defaultDestination(buf: []u8, scope: Scope, name: []const u8, env: Env, windows: bool) ?[:0]u8 {
    const sep: []const u8 = if (windows) "\\" else "/";
    const share: []const u8 = if (windows) "\\.local\\share" else "/.local/share";
    const home = std.mem.trimEnd(u8, env.home, "/\\");
    return switch (scope) {
        .none => null,
        .home => if (home.len == 0) null else std.fmt.bufPrintZ(buf, "{s}{s}{s}", .{ home, sep, name }) catch null,
        .data => data: {
            const preferred = if (windows) env.local_app_data else env.xdg_data_home;
            // XDG requires an absolute path and says to ignore a relative one.
            if (preferred.len != 0 and absolute(preferred, windows)) {
                const base = std.mem.trimEnd(u8, preferred, "/\\");
                break :data std.fmt.bufPrintZ(buf, "{s}{s}{s}", .{ base, sep, name }) catch null;
            }
            if (home.len == 0) break :data null;
            break :data std.fmt.bufPrintZ(buf, "{s}{s}{s}{s}", .{ home, share, sep, name }) catch null;
        },
    };
}

/// Whether a colon-separated PATH names `dir`, ignoring trailing slashes.
pub fn onPath(path: []const u8, dir: []const u8) bool {
    const want = std.mem.trimEnd(u8, dir, "/");
    if (want.len == 0) return false;
    var entries = std.mem.splitScalar(u8, path, ':');
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, entry, "/"), want)) return true;
    }
    return false;
}

/// Environment variable names a descriptor may declare for an override.
pub fn envName(name: []const u8) bool {
    if (name.len == 0 or name.len > 63 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!std.ascii.isUpper(ch) and !std.ascii.isDigit(ch) and ch != '_') return false;
    return true;
}

const testing = std.testing;
test "descriptor destinations follow XDG and ignore relative overrides" {
    var buf: [256]u8 = undefined;
    const unix = Env{ .home = "/home/u/", .xdg_data_home = "/data/share/" };
    try testing.expectEqualStrings("/data/share/elide", defaultDestination(&buf, .data, "elide", unix, false).?);
    try testing.expectEqualStrings("/home/u/.local/share/elide", defaultDestination(&buf, .data, "elide", .{ .home = "/home/u", .xdg_data_home = "rel/share" }, false).?);
    try testing.expectEqualStrings("/home/u/.local/share/elide", defaultDestination(&buf, .data, "elide", .{ .home = "/home/u" }, false).?);
    try testing.expectEqualStrings("/home/u/.elide", defaultDestination(&buf, .home, ".elide", unix, false).?);
    try testing.expectEqualStrings("/elide", defaultDestination(&buf, .data, "elide", .{ .xdg_data_home = "/" }, false).?);
    try testing.expect(defaultDestination(&buf, .data, "elide", .{}, false) == null);
    try testing.expect(defaultDestination(&buf, .home, "elide", .{ .xdg_data_home = "/x" }, false) == null);
    try testing.expect(defaultDestination(&buf, .none, "elide", unix, false) == null);
    var small: [8]u8 = undefined;
    try testing.expect(defaultDestination(&small, .data, "elide", unix, false) == null);
}

test "Windows destinations prefer LOCALAPPDATA, then the home share" {
    var buf: [256]u8 = undefined;
    const env = Env{ .home = "C:\\Users\\u", .local_app_data = "C:\\Users\\u\\AppData\\Local", .xdg_data_home = "/ignored" };
    try testing.expectEqualStrings("C:\\Users\\u\\AppData\\Local\\elide", defaultDestination(&buf, .data, "elide", env, true).?);
    try testing.expectEqualStrings("C:\\Users\\u\\.local\\share\\elide", defaultDestination(&buf, .data, "elide", .{ .home = "C:\\Users\\u", .local_app_data = "AppData" }, true).?);
    try testing.expectEqualStrings("C:\\Users\\u\\.elide", defaultDestination(&buf, .home, ".elide", env, true).?);
    try testing.expect(absolute("/c/Users", true) and absolute("D:/x", true) and !absolute("x:", true) and !absolute("C:\\", false));
}

test "PATH membership is exact apart from trailing slashes" {
    try testing.expect(onPath("/usr/bin:/home/u/.local/bin/:/bin", "/home/u/.local/bin"));
    try testing.expect(onPath("/home/u/.local/bin", "/home/u/.local/bin/"));
    for ([_][]const u8{ "", ":", "/home/u/.local", "/home/u/.local/bin2", "~/.local/bin", ".local/bin", "/home/u/.local/bin/x" }) |path| {
        try testing.expect(!onPath(path, "/home/u/.local/bin"));
    }
    try testing.expect(!onPath("/", "/"));
}

test "override variables are portable uppercase identifiers" {
    for ([_][]const u8{ "ELIDE_HOME", "_X", "A1" }) |ok| try testing.expect(envName(ok));
    for ([_][]const u8{ "", "1A", "elide_home", "A-B", "A B", "A=B", "X" ** 64 }) |bad| try testing.expect(!envName(bad));
}
