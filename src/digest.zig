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
