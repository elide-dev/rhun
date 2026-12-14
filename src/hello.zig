//! Parse Tern v1 hello replies before opening a surface.
const std = @import("std");
pub const apc = "\x1b_tsp;";

const Capabilities = struct {
    flow: bool = false,
    font: bool = false,
    styles: bool = false,
    col: bool = false,
    row: bool = false,
    text: bool = false,
    progress: bool = false,
    spinner: bool = false,

    fn readList(self: *Capabilities, scanner: *std.json.Scanner, comptime names: []const []const u8) !void {
        if (try scanner.next() != .array_begin) return error.InvalidReply;
        while (true) {
            const item = try scanner.next();
            if (item == .array_end) return;
            if (item != .string) return error.InvalidReply;
            inline for (names) |name| {
                if (std.mem.eql(u8, item.string, name)) @field(self, name) = true;
            }
        }
    }
};

// Track only nesting on a bounded stack. Unknown fields are skipped in place.
// Required fields must be unique and capabilities must be in the correct list.
pub fn parse(reply: []const u8, document: bool) !Capabilities {
    const prefix = apc ++ "r;";
    if (!std.mem.startsWith(u8, reply, prefix) or std.mem.findScalar(u8, reply, '\\') != null) return error.InvalidReply;
    var stack: [512]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&stack);
    var scanner = std.json.Scanner.initCompleteInput(arena.allocator(), reply[prefix.len..]);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return error.InvalidReply;

    const Field = enum { r, term, v, kinds, features, apc };
    var seen = std.EnumSet(Field).initEmpty();
    var caps = Capabilities{};
    while (true) {
        const key = try scanner.next();
        if (key == .object_end) break;
        if (key != .string) return error.InvalidReply;
        const field = std.meta.stringToEnum(Field, key.string) orelse {
            try scanner.skipValue();
            continue;
        };
        if (seen.contains(field)) return error.InvalidReply;
        seen.insert(field);
        switch (field) {
            .r, .term => {
                const value = try scanner.next();
                const required: []const u8 = if (field == .r) "hello" else "tern";
                if (value != .string or !std.mem.eql(u8, value.string, required)) return error.InvalidReply;
            },
            .v, .apc => {
                const value = try scanner.next();
                if (value != .number) return error.InvalidReply;
                const n = try std.fmt.parseUnsigned(u32, value.number, 10);
                if ((field == .v and n != 1) or (field == .apc and n < 1024)) return error.InvalidReply;
            },
            .kinds => try caps.readList(&scanner, &.{ "col", "row", "text", "progress", "spinner" }),
            .features => try caps.readList(&scanner, &.{ "flow", "font", "styles" }),
        }
    }
    if (try scanner.next() != .end_of_document or !seen.contains(.r) or !seen.contains(.term) or
        !seen.contains(.v) or !caps.flow or !caps.col or !caps.row or !caps.text or
        (!document and (!caps.progress or !caps.spinner))) return error.InvalidReply;
    return caps;
}

pub fn label(bytes: []const u8, max_len: usize) bool {
    if (bytes.len == 0 or bytes.len > max_len) return false;
    for (bytes) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', ' ', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

// Option names and descriptions are literals or descriptor tokens. Each row
// fits the minimum negotiated APC, including both JSON strings.
pub fn safeText(bytes: []const u8, max: usize) bool {
    if (bytes.len > max) return false;
    for (bytes) |b| if (b < 32 or b > 126 or b == '"' or b == '\\') return false;
    return true;
}

test "Tern v1 requires appropriate capabilities for the requested surface" {
    const doc = apc ++
        \\r;{"term":"tern", "v":1,"r":"hello","apc":1024,"features":["flow","font"],"kinds":["row","col","text"]}
    ;
    const progress = apc ++
        \\r;{"r":"hello","v":1,"term":"tern","extra":[{"v":2}],"kinds":["progress","spinner","row","col","text"],"features":["flow","styles"]}
    ;
    const help = try parse(doc, true);
    try std.testing.expect(help.font and !help.styles);
    try std.testing.expectError(error.InvalidReply, parse(doc, false));
    const animation = try parse(progress, false);
    try std.testing.expect(!animation.font and animation.styles);
    _ = try parse(progress, true);
}

test "Tern rejects ambiguous, missing, and misplaced hello capabilities" {
    const begin = apc ++ "r;{\"term\":\"tern\",\"r\":\"hello\",\"v\":1,";
    const options = "\"kinds\":[\"col\",\"row\",\"text\"],\"features\":[\"flow\"]";
    for ([_][]const u8{
        begin ++ "\"v\":2," ++ options ++ "}",
        begin ++ "\"term\":\"tern\"," ++ options ++ "}",
        begin ++ "\"apc\":1023," ++ options ++ "}",
        begin ++ "\"apc\":\"1024\"," ++ options ++ "}",
        begin ++ "\"other\":{" ++ options ++ "}}",
        begin ++ "\"features\":[\"col\",\"row\",\"text\"],\"kinds\":[\"flow\"]}",
        begin ++ "\"features\":[[\"flow\"]],\"kinds\":[\"col\",\"row\",\"text\"]}",
        begin ++ "\"features\":[\"fl\\u006fw\"],\"kinds\":[\"col\",\"row\",\"text\"]}",
        apc ++ "r;{\"term\":\"tern\",\"v\":1," ++ options ++ "}",
        apc ++ "r;{\"term\":\"tern\",\"r\":\"hello\",\"v\":2," ++ options ++ "}",
        apc ++ "q;{\"term\":\"tern\",\"r\":\"hello\",\"v\":1," ++ options ++ "}",
    }) |invalid| try std.testing.expectError(error.InvalidReply, parse(invalid, true));
}

test "Tern never accepts a truncated hello or trailing data" {
    const input = apc ++
        \\r;{"r":"hello","v":1,"term":"tern","extra":[{"a":true},null],"kinds":["row","col","text"],"features":["flow"]}
    ;
    for (0..input.len) |n| {
        if (parse(input[0..n], true)) |_| return error.TruncationAccepted else |_| {}
    }
    if (parse(input ++ "{}", true)) |_| return error.ExtraDataAccepted else |_| {}
}

test "Tern limits numeric values and unknown field nesting" {
    const prefix = apc ++ "r;{\"r\":\"hello\",\"v\":1,";
    try std.testing.expectError(error.Overflow, parse(prefix ++ "\"apc\":4294967296}", true));
    // A malicious extension can exhaust a tiny parser stack before the
    // terminal reader reaches its 8192-byte limit. Fall back without a trap.
    try std.testing.expectError(error.OutOfMemory, parse(prefix ++ "\"extra\":" ++ ("[" ** 6000), true));
}

test "Tern labels and option text stay within their unescaped wire format" {
    try std.testing.expect(label("Elide 1.7.0-rc.1", 48));
    try std.testing.expect(label("x" ** 64, 64));
    try std.testing.expect(!label("x" ** 65, 64));
    try std.testing.expect(!label("", 64));
    try std.testing.expect(safeText("", 128));
    try std.testing.expect(safeText("--require-attestation", 128));
    try std.testing.expect(!safeText("a" ** 129, 128));
    for ([_][]const u8{ "\x1b[31m", "\"", "\\", "\n", "\x00", "\x7f" }) |invalid| {
        try std.testing.expect(!label(invalid, 48));
        try std.testing.expect(!safeText(invalid, 256));
    }
}
