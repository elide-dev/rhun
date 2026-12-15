// The signed descriptor chooses exactly one algorithm. Bare hex is always SHA-256.
const std = @import("std");
const a = @import("abi.zig");

pub const Pin = struct {
    blake3: bool,
    hex: []const u8,
};

pub fn parse(value: []const u8) ?Pin {
    const blake3 = std.mem.startsWith(u8, value, "blake3:");
    const hex = if (blake3 or std.mem.startsWith(u8, value, "sha256:")) value[7..] else value;
    if (hex.len != 64) return null;
    for (hex) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return .{ .blake3 = blake3, .hex = hex };
}

pub fn matches(asset: *const a.Asset, value: []const u8) bool {
    const pin = parse(value) orelse return false;
    return asset.blake3 == pin.blake3 and std.mem.eql(u8, std.mem.sliceTo(&asset.sha, 0), pin.hex);
}

pub fn label(asset: *const a.Asset) [*:0]const u8 {
    return if (asset.blake3) "BLAKE3" else "SHA-256";
}

pub fn algorithms(plan: *const a.Plan) [:0]const u8 {
    const base: *const a.Asset = plan.app.asset;
    for (plan.components[0..plan.component_count]) |component| {
        if (component.*.blake3 != base.blake3) return "SHA-256 and BLAKE3";
    }
    return std.mem.span(label(base));
}

// Pins constrain the exact component set. They never select components or
// add candidates. Bind by name so flag order cannot change overlay order.
pub const ComponentPins = struct {
    const Entry = struct { name: []const u8, value: []const u8 };
    entries: [a.MAX_COMPONENTS]Entry = undefined,
    count: usize = 0,

    pub fn get(self: *const ComponentPins, name: []const u8) ?[]const u8 {
        for (self.entries[0..self.count]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }

    pub fn add(self: *ComponentPins, text: []const u8) bool {
        const colon = std.mem.findScalar(u8, text, ':') orelse return false;
        const name = text[0..colon];
        const value = text[colon + 1 ..];
        if (name.len == 0 or self.count == self.entries.len or self.get(name) != null) return false;
        if (value.len == 64 or parse(value) == null) return false;
        self.entries[self.count] = .{ .name = name, .value = value };
        self.count += 1;
        return true;
    }

    pub fn covers(self: *const ComponentPins, components: []const []const u8) bool {
        if (self.count != components.len) return false;
        for (components) |name| if (self.get(name) == null) return false;
        return true;
    }
};

test "pins bind by component name, never position or digest alone" {
    var pins = ComponentPins{};
    const hash = "3" ** 64;
    const expect = std.testing.expect;
    for ([_][]const u8{ "abc", "python:" ++ hash, "python:sha256:xx", "python:sha512:" ++ hash, ":sha256:" ++ hash }) |bad|
        try expect(!pins.add(bad));
    try expect(pins.add("python:sha256:" ++ hash));
    try expect(!pins.add("python:blake3:" ++ hash));
    try expect(!pins.add("python:sha256:" ++ hash));
    try expect(!pins.covers(&.{ "python", "tools" }));
    try expect(pins.add("tools:blake3:" ++ hash));
    try expect(!pins.covers(&.{ "other", "python" }));
    try expect(pins.covers(&.{ "tools", "python" }));
    var asset = std.mem.zeroes(a.Asset);
    @memcpy(asset.sha[0..64], hash);
    try expect(matches(&asset, pins.get("python").?));
    try expect(!matches(&asset, pins.get("tools").?));
}
