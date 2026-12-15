//! HTTPS authorities accepted by caller policy. Limit the grammar to
//! unambiguous, ASCII hosts and decimal ports before libcurl sees a URL.
const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;
const Origin = @This();

host: Bytes,
port: u16 = 443,

fn validHost(host: Bytes) bool {
    if (host.len == 0 or host.len > 253) return false;
    if (host[0] == '[' and host[host.len - 1] == ']') {
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return false;
        return true;
    }
    var labels = mem.splitScalar(u8, host, '.');
    var numeric = true;
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
        const hex = std.ascii.startsWithIgnoreCase(label, "0x");
        numeric = numeric and (if (hex) mem.findNone(u8, label[2..], "0123456789abcdefABCDEF") == null else mem.findNone(u8, label, "0123456789") == null);
    }
    // Reject compact, octal and hexadecimal spellings of IPv4 addresses.
    if (numeric) _ = std.Io.net.Ip4Address.parse(host, 0) catch return false;
    return true;
}

fn parse(text: Bytes, origin_only: bool) ?Origin {
    const scheme = "https://";
    if (!std.ascii.startsWithIgnoreCase(text, scheme)) return null;
    const rest = text[scheme.len..];
    const end = mem.findAny(u8, rest, "/?#") orelse rest.len;
    if (end == 0 or (origin_only and end != rest.len)) return null;
    const authority = rest[0..end];
    const host_end = if (authority[0] == '[')
        (mem.findScalar(u8, authority, ']') orelse return null) + 1
    else
        mem.findScalar(u8, authority, ':') orelse authority.len;
    var result = Origin{ .host = authority[0..host_end] };
    if (!validHost(result.host)) return null;
    if (host_end < authority.len) {
        if (authority[host_end] != ':') return null;
        const port = authority[host_end + 1 ..];
        if (port.len == 0 or port.len > 5 or port[0] == '0' or mem.findNone(u8, port, "0123456789") != null) return null;
        result.port = std.fmt.parseUnsigned(u16, port, 10) catch return null;
    }
    return result;
}

pub fn fromUrl(url: Bytes) ?Origin {
    return parse(url, false);
}

pub const Allowed = struct {
    entries: [64]Origin = undefined,
    count: usize = 0,

    pub fn add(self: *Allowed, text: Bytes) bool {
        const origin = parse(text, true) orelse return false;
        if (self.count == self.entries.len) return false;
        self.entries[self.count] = origin;
        self.count += 1;
        return true;
    }

    pub fn accepts(self: *const Allowed, url: Bytes) bool {
        if (self.count == 0) return true;
        const origin = fromUrl(url) orelse return false;
        for (self.entries[0..self.count]) |item| {
            if (item.port == origin.port and std.ascii.eqlIgnoreCase(item.host, origin.host)) return true;
        }
        return false;
    }
};

test "HTTPS origin policy compares complete hosts and effective ports" {
    const expect = std.testing.expect;
    var allowed = Allowed{};
    try expect(allowed.add("https://dl.example.org"));
    try expect(allowed.add("https://[::1]:8443"));
    try expect(allowed.accepts("https://DL.EXAMPLE.org:443/tool.zip?download=1"));
    try expect(allowed.accepts("https://[::1]:8443/tool.zip"));
    for ([_]Bytes{ "https://dl.example.org.evil", "https://dl.example.org:1443", "https://[::1]" }) |url| try expect(!allowed.accepts(url));
    for ([_]Bytes{
        "http://dl.example.org",    "https://",                     "https://dl.example.org:",
        "https://dl.example.org:0", "https://dl.example.org:65536", "https://dl.example.org:0443",
        "https://x@dl.example.org", "https://dl.example.org@evil",  "https://dl.example.org\\@evil",
        "https://dl%2eexample.org", "https://*.example.org",        "https://dl.example.org.",
        "https://127.1",            "https://0x7f000001",           "https://0177.0.0.1",
    }) |url| {
        try expect(!allowed.add(url));
        try expect(!allowed.accepts(url));
    }
    for ([_]Bytes{ "/", "/path", "?query", "#fragment" }) |suffix| {
        var buf: [64]u8 = undefined;
        try expect(!allowed.add(try std.fmt.bufPrint(&buf, "https://dl.example.org{s}", .{suffix})));
    }
}
