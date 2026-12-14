// Only canonical asset endpoints are eligible for GitHub request headers.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
pub const Kind = enum { browser, api };

fn segment(s: Str) bool {
    if (s.len == 0 or mem.eql(u8, s, ".") or mem.eql(u8, s, "..")) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and mem.findScalar(u8, ".-_+", ch) == null) return false;
    return true;
}
pub fn kind(url: Str) ?Kind {
    const api = "https://api.github.com/repos/";
    const web = "https://github.com/";
    const rest = if (mem.startsWith(u8, url, api)) url[api.len..] else if (mem.startsWith(u8, url, web)) url[web.len..] else return null;
    var parts = mem.splitScalar(u8, rest, '/');
    if (!segment(parts.next() orelse return null) or !segment(parts.next() orelse return null) or
        !mem.eql(u8, parts.next() orelse return null, "releases")) return null;
    const route = parts.next() orelse return null;
    const id = parts.next() orelse return null;
    if (mem.startsWith(u8, url, api)) {
        if (!mem.eql(u8, route, "assets") or parts.next() != null or id.len == 0 or id.len > 20) return null;
        for (id) |ch| if (!std.ascii.isDigit(ch)) return null;
        return .api;
    }
    if (!mem.eql(u8, route, "download") or !segment(id) or !segment(parts.next() orelse return null) or parts.next() != null) return null;
    return .browser;
}

test "GitHub authentication is scoped to release asset API requests" {
    const expect = std.testing.expect;
    try expect(kind("https://github.com/owner/project/releases/download/v1/tool.txz") == .browser);
    try expect(kind("https://api.github.com/repos/a/b/releases/assets/125") == .api);
    for ([_]Str{ "https://api.github.com.evil/repos/a/b/releases/assets/3", "https://api.github.com@evil/repos/a/b/releases/assets/3", "https://api.github.com/repos/../b/releases/assets/3", "https://api.github.com/repos/a/b/releases/assets/3?query", "https://api.github.com/repos/a/b/releases/assets/3/redirect", "https://github.com/a/b/releases/assets/3", "http://api.github.com/repos/a/b/releases/assets/3" }) |u| try expect(kind(u) == null);
}
