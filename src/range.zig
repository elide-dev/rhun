// Each worker may fill only its slice. Range offsets refer to the full
// release asset, even for the initial throughput probe.
const std = @import("std");
const a = @import("abi.zig");
const Part = @This();

asset: *const a.Asset,
bytes: []u8,
start: usize,
written: usize = 0,
full: bool = false,
range: enum { missing, valid, invalid } = .missing,
ok: bool = false,

pub fn last(self: *const Part) usize {
    return self.start + self.bytes.len - 1;
}

pub fn header(self: *Part, line: []const u8) void {
    if (std.mem.startsWith(u8, line, "HTTP/")) {
        // A redirect or interim response must not authorize the next body.
        self.range = .missing;
    } else if (std.ascii.startsWithIgnoreCase(line, "Content-Range:")) {
        // Require exactly one match. A second header must never overwrite
        // an earlier contradictory range, including one sent as a trailer.
        if (self.range != .missing) {
            self.range = .invalid;
            return;
        }
        self.range = .invalid;
        var buffer: [128]u8 = undefined;
        const expected = std.fmt.bufPrint(&buffer, "Content-Range: bytes {d}-{d}/{d}\r\n", .{
            self.start, self.last(), self.asset.size,
        }) catch return;
        if (std.ascii.eqlIgnoreCase(line, expected)) self.range = .valid;
    }
}

pub fn append(self: *Part, data: []const u8) bool {
    if (!self.full and self.range != .valid) return false;
    const remaining = self.bytes[self.written..];
    if (data.len > remaining.len) return false;
    @memcpy(remaining[0..data.len], data);
    self.written += data.len;
    return true;
}

pub fn complete(self: *const Part, status: c_long) bool {
    if (self.written != self.bytes.len) return false;
    return if (self.full) status == 200 else status == 206 and self.range == .valid;
}

test "a single matching range on the final response is mandatory" {
    const expect = std.testing.expect;
    var asset = std.mem.zeroes(a.Asset);
    asset.size = 12;
    var bytes: [4]u8 = undefined;
    var part = Part{ .asset = &asset, .bytes = &bytes, .start = 4 };
    const valid = "content-RANGE: bytes 4-7/12\r\n";
    const invalid = [_][]const u8{
        "Content-Range: bytes 3-7/12\r\n",     "Content-Range: bytes 4-8/12\r\n",
        "Content-Range: bytes 4-7/11\r\n",     "Content-Range: bytes 4-7/*\r\n",
        "Content-Range: bytes 4-7/12\x00\r\n", "Content-Range: bytes 4-7/12\r\nextra",
    };
    for (invalid) |line| {
        part.header("HTTP/1.1 206 Partial Content\r\n");
        part.header(line);
        try expect(!part.append("data"));
        part.header(valid);
        try expect(!part.append("data"));
    }
    part.header("HTTP/1.1 302 Found\r\n");
    part.header(valid);
    part.header("HTTP/1.1 206 Partial Content\r\n");
    try expect(!part.append("data"));
    part.header(valid);
    try expect(part.append("data"));
    try expect(!part.complete(200));
    try expect(part.complete(206));
    part.header(valid);
    try expect(!part.complete(206));
}

test "arbitrary chunk boundaries cannot overflow an adjacent worker's slice" {
    const expect = std.testing.expect;
    var asset = std.mem.zeroes(a.Asset);
    asset.size = 258;
    const input = "x" ** 256;
    for (0..input.len + 1) |split| {
        var out = [_]u8{'-'} ** 258;
        var part = Part{ .asset = &asset, .bytes = out[1..257], .start = 1 };
        part.header("Content-Range: bytes 1-256/258\r\n");
        try expect(part.append(input[0..split]));
        try expect(part.complete(206) == (split == input.len));
        try expect(!part.append((input ++ "x")[split..]));
        try expect(part.append(input[split..]));
        try expect(part.complete(206));
        try std.testing.expectEqualStrings("-" ++ input ++ "-", &out);
    }
}

test "a full GET requires a 200 with exactly the requested body size" {
    const expect = std.testing.expect;
    var asset = std.mem.zeroes(a.Asset);
    asset.size = 4;
    var bytes: [4]u8 = undefined;
    var part = Part{ .asset = &asset, .bytes = &bytes, .start = 0, .full = true };
    try expect(part.append("dat"));
    try expect(!part.complete(200));
    try expect(!part.append("aa"));
    try expect(part.append("a"));
    try expect(part.complete(200));
    try expect(!part.complete(206));
    try std.testing.expectEqualStrings("data", &bytes);
}
