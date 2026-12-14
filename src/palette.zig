//! Convert release colors to RGB and the palettes of older terminals.
const std = @import("std");
const a = @import("abi.zig");

const skins = [_]a.Skin{
    .{ .name = "aurora", .symbol = "✦", .emoji = "💫", .color = .{ 0xa58aff, 0x28bbff, 0x4eebcd } },
    .{ .name = "ember", .symbol = "◆", .emoji = "🔥", .color = .{ 0xff537a, 0xff934a, 0xffdb72 } },
    .{ .name = "tide", .symbol = "≈", .emoji = "🌊", .color = .{ 0x4e8dff, 0x16dad6, 0xacf38b } },
};
const ansi = [_]u32{
    0x000000, 0xa00000, 0x008000, 0x808000, 0x0000b0, 0x800080, 0x008080, 0xc0c0c0,
    0x808080, 0xff4040, 0x50ff50, 0xffff40, 0x5050ff, 0xff50ff, 0x40ffff, 0xffffff,
};

fn xterm(index: u32) u32 {
    if (index < 16) return ansi[index];
    if (index >= 232) return (8 + (index - 232) * 10) * 0x010101;
    const n = index - 16;
    const levels = [_]u32{ 0, 95, 135, 175, 215, 255 };
    return levels[n / 36] << 16 | levels[n / 6 % 6] << 8 | levels[n % 6];
}

pub fn choose(app: a.Presentation) a.Skin {
    const release: *const a.Release = app.release;
    const name: [*c]const u8 = if (app.skin != null) app.skin else &release.skin;
    var selected = skins[0];
    for (&skins) |*skin| {
        if (std.mem.eql(u8, std.mem.span(name), std.mem.span(skin.name))) {
            selected = skin.*;
            break;
        }
    }
    if (app.skin == null) {
        if (release.palette) {
            selected.color = release.rgb;
        } else {
            selected.color[1] = xterm(release.color);
        }
    }
    return selected;
}

fn number(value: anytype) f64 {
    return @floatFromInt(value);
}

pub fn mix(left: u32, right: u32, t: f64) u32 {
    var rgb: u32 = 0;
    inline for (.{ 0, 8, 16 }) |shift| {
        const l = number((left >> shift) & 255);
        const r = number((right >> shift) & 255);
        rgb |= @as(u32, @intFromFloat(l * (1 - t) + r * t + 0.5)) << shift;
    }
    return rgb;
}

pub fn gradient(skin: a.Skin, t: f64) u32 {
    const rgb = skin.color;
    if (t <= 0) return rgb[0];
    if (t >= 1) return rgb[2];
    return if (t < 0.5) mix(rgb[0], rgb[1], 2 * t) else mix(rgb[1], rgb[2], 2 * t - 1);
}

fn nearest(n: u32) u32 {
    for ([_]u32{ 48, 115, 155, 195, 235 }, 0..) |limit, i| {
        if (n < limit) return @intCast(i);
    }
    return 5;
}

fn nearestAnsi(rgb: u32) u32 {
    var best: u32 = 0;
    var delta: i32 = std.math.maxInt(i32);
    for (ansi, 0..) |color, i| {
        var distance: i32 = 0;
        inline for (.{ 0, 8, 16 }) |shift| {
            const d = @as(i32, @intCast((rgb >> shift) & 255)) - @as(i32, @intCast((color >> shift) & 255));
            distance += d * d;
        }
        if (distance < delta) {
            delta = distance;
            best = @intCast(i);
        }
    }
    return best;
}

pub fn indexFor(depth: c_int, rgb: u32) u32 {
    return switch (depth) {
        16 => nearestAnsi(rgb),
        256 => 16 + 36 * nearest(rgb >> 16) + 6 * nearest(rgb >> 8 & 255) + nearest(rgb & 255),
        else => rgb,
    };
}
test "ANSI, xterm cube, and truecolor have stable indices" {
    for (0..16) |i| try std.testing.expectEqual(i, indexFor(16, xterm(@intCast(i))));
    for (16..232) |i| try std.testing.expectEqual(i, indexFor(256, xterm(@intCast(i))));
    try std.testing.expectEqual(0x080808, xterm(232));
    try std.testing.expectEqual(0xeeeeee, xterm(255));
    try std.testing.expectEqual(0x40acff, indexFor(1 << 24, 0x40acff));
}

test "release palette and explicit skin overrides do not bleed into one another" {
    var r = std.mem.zeroes(a.Release);
    r.skin[0..4].* = "tide".*;
    r.color = 39;
    var app = std.mem.zeroes(a.Presentation);
    app.release = &r;
    const indexed = choose(app);
    try std.testing.expectEqualStrings("tide", std.mem.span(indexed.name));
    try std.testing.expectEqual(xterm(39), indexed.color[1]);
    r.palette = true;
    r.rgb = .{ 0xff0000, 0x00ff00, 0x0000ff };
    try std.testing.expectEqual(r.rgb, choose(app).color);
    app.skin = "ember";
    try std.testing.expectEqual(skins[1].color, choose(app).color);
    app.skin = null;
    try std.testing.expectEqual(r.rgb, choose(app).color);
}

test "gradient clamps at endpoints and interpolates each channel" {
    var skin = skins[0];
    skin.color = .{ 0xff0000, 0x00ff00, 0x0000ff };
    try std.testing.expectEqual(0xff0000, gradient(skin, -1));
    try std.testing.expectEqual(0x808000, gradient(skin, 0.25));
    try std.testing.expectEqual(0x00ff00, gradient(skin, 0.5));
    try std.testing.expectEqual(0x008080, gradient(skin, 0.75));
    try std.testing.expectEqual(0x0000ff, gradient(skin, 2));
}
