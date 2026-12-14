const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");

extern fn sin(f64) f64;
extern fn fmod(f64, f64) f64;

const palette = @import("palette.zig");

pub export fn choose_skin(app: a.Presentation) a.Skin {
    return palette.choose(app);
}

fn number(value: anytype) f64 {
    return @floatFromInt(value);
}

// Assemble a frame before printing it. Track terminal columns independently
// from UTF-8 byte lengths and zero-width SGR control sequences.
const Canvas = struct {
    data: [16384]u8 = undefined,
    used: usize = 0,
    col: usize = 0,
    width: usize = 0,
    depth: c_int,
    last: ?u32 = null,
    unicode: bool = false,

    fn add(self: *Canvas, cols: usize, bytes: []const u8) void {
        if (bytes.len > self.data.len - self.used) return;
        @memcpy(self.data[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        self.col += cols;
    }

    fn format(self: *Canvas, cols: usize, comptime fmt: []const u8, args: anytype) void {
        const bytes = std.fmt.bufPrint(self.data[self.used..], fmt, args) catch return;
        self.used += bytes.len;
        self.col += cols;
    }

    fn text(self: *Canvas, bytes: []const u8) void {
        self.add(bytes.len, bytes);
    }

    fn glyph(self: *Canvas, symbol: []const u8, ascii: []const u8) void {
        self.add(1, if (self.unicode) symbol else ascii);
    }

    fn spaces(self: *Canvas, n: usize) void {
        if (n > self.data.len - self.used) return;
        @memset(self.data[self.used..][0..n], ' ');
        self.used += n;
        self.col += n;
    }

    fn reset(self: *Canvas) void {
        self.add(0, "\x1b[0m");
        self.last = null;
    }

    fn row(self: *Canvas) void {
        self.reset();
        self.add(0, "\r\n\x1b[2K");
        self.col = 0;
    }

    fn ink(self: *Canvas, rgb: u32) void {
        const r = rgb >> 16;
        const g = rgb >> 8 & 255;
        const b = rgb & 255;
        const index = palette.indexFor(self.depth, rgb);
        if (self.last == index) return;
        self.last = index;
        switch (self.depth) {
            16 => self.format(0, "\x1b[{d}m", .{if (index < 8) 30 + index else 90 + index - 8}),
            256 => self.format(0, "\x1b[38;5;{d}m", .{index}),
            else => self.format(0, "\x1b[38;2;{d};{d};{d}m", .{ r, g, b }),
        }
    }

    fn flush(self: *const Canvas, out: ?*a.FILE) void {
        _ = c.fwrite(&self.data, 1, self.used, out);
    }
};

pub export fn accent(out: ?*a.FILE, term: a.Terminal, rgb: c_uint) void {
    if (!term.interactive) return;
    var canvas = Canvas{ .depth = term.colors };
    canvas.ink(rgb);
    canvas.flush(out);
}

// A pair of 2×4 dot curves per cell, encoded as UTF-8 braille.
fn aurora(canvas: *Canvas, x: usize, y: usize, width: usize, t: f64, u: f64, strength: f64, color: u32) void {
    const dots = [_]u8{ 1, 2, 4, 64, 8, 16, 32, 128 };
    var mask: u8 = 0;
    for (0..2) |side| {
        const q = 8 * u + number(side) * 4.0 / number(width - 1);
        for (0..3) |k| {
            const wave = sin(q - t * 1.8 + number(k) * 0.62) + 0.38 * sin(q * 1.9 + t - number(k) * 0.45);
            const dy: usize = @intFromFloat(6 + 3.9 * strength * wave);
            if (dy / 4 == y) mask |= dots[side * 4 + dy % 4];
        }
    }
    const star = (x + 11 * y) % 19 == 4 and sin(t * 2 + number(x)) > 0.2;
    if (mask != 0 or star) canvas.ink(color);
    if (mask != 0) {
        const pixel = [_]u8{ 0xe2, 0xa0 | (mask >> 6), 0x80 | (mask & 63) };
        canvas.glyph(&pixel, if (y == 1) "=" else "~");
    } else if (star) {
        canvas.glyph("✧", "*");
    } else canvas.spaces(1);
}

// Ember stacks rising sparks. Tide uses eighth-cell height blocks.
fn landscape(canvas: *Canvas, frame: *const a.Frame, y: usize, width: usize) void {
    const blocks = [_][]const u8{ " ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };
    const skin = frame.skin;
    const t = frame.elapsed;
    const is_aurora = c.eq(skin.name, "aurora");
    const is_ember = c.eq(skin.name, "ember");
    for (0..width) |x| {
        const u = number(x) / number(width - 1);
        const strength = sin(3.14159 * u);
        const color = palette.gradient(skin, 0.5 + 0.48 * sin(4 * u - 0.7 * t - 0.35 * number(y)));
        if (is_aurora) {
            aurora(canvas, x, y, width, t, u, strength, color);
            continue;
        }
        const v = sin(8 * u - 2.5 * t) + 0.5 * sin(16 * u + t * 1.5);
        const baseline: i32 = @intCast((2 - y) * 8);
        if (is_ember) {
            const noise = 0.5 + 0.5 * sin(number(x) * 12.43 + sin(t * 4 + number(x)) * 2.0 + t * 1.7);
            const h = @as(i32, @intFromFloat(strength * (12 + 4 * v + 6 * noise))) - baseline;
            const spark = noise > 0.86 and strength > 0.2;
            if (h > 0 or spark) canvas.ink(palette.gradient(skin, 0.26 * number(y) + 0.42 * noise));
            switch (h) {
                8...std.math.maxInt(i32) => canvas.glyph("▓", "#"),
                5...7 => canvas.glyph("▒", "+"),
                1...4 => canvas.glyph("░", "."),
                else => if (spark) canvas.glyph("·", ".") else canvas.spaces(1),
            }
        } else {
            const h = @as(i32, @intFromFloat(strength * (13 + 6 * v))) - baseline;
            if (h > -3) canvas.ink(color);
            if (h > 0) {
                canvas.glyph(blocks[@intCast(@min(h, 8))], if (h > 7) "#" else "~");
            } else if (h > -3) canvas.glyph("·", ".") else canvas.spaces(1);
        }
    }
}

fn heading(canvas: *Canvas, frame: *const a.Frame) void {
    const skin = frame.skin;
    const app = frame.app;
    const release: *const a.Release = app.release;
    const asset: *const a.Asset = app.asset;
    var title: [120]u8 = undefined;
    var host: [96]u8 = undefined;
    const labels = [_][]const u8{
        std.fmt.bufPrint(&title, "{s}  {s}", .{ c.span(&release.name), c.span(&release.version) }) catch unreachable,
        std.fmt.bufPrint(&host, "{s}-{s}  /  {s}", .{ c.span(&asset.os), c.span(&asset.arch), c.span(&asset.flavor) }) catch unreachable,
        if (app.preview) "PREVIEW   /   simulated" else if (app.signed_stage) "OpenPGP verified" else "Unsigned development build",
    };
    var art = @min(canvas.width - 34, 38);
    for (labels) |label| art = @min(art, canvas.width -| (label.len + 6));
    if (art < 16) art = 0;
    for (labels, 0..) |label, y| {
        if (y == 0) {
            canvas.ink(skin.color[1]);
            if (frame.term.emoji) {
                canvas.add(2, c.span(skin.emoji));
            } else {
                canvas.glyph(c.span(skin.symbol), "*");
                canvas.spaces(1);
            }
            canvas.spaces(2);
            canvas.add(0, "\x1b[1m");
        } else {
            canvas.row();
            canvas.spaces(4);
            if (y == 2) canvas.ink(if (app.preview or !app.signed_stage) skin.color[0] else skin.color[2]);
        }
        if (label.len > canvas.width - 4) {
            canvas.text(label[0 .. canvas.width - 7]);
            canvas.text("...");
        } else canvas.text(label);
        canvas.reset();
        if (art != 0) {
            canvas.spaces(canvas.width - art - canvas.col);
            landscape(canvas, frame, y, art);
        }
    }
}

fn tracker(canvas: *Canvas, frame: *const a.Frame) void {
    const all = [_][]const u8{ if (frame.local) "Read" else "Download", "Verify", "Extract", "Install" };
    const count: usize = if (a.native_asset(frame.app.asset)) 2 else 4;
    const labels = all[0..count];
    const active = frame.phase -| 1;
    var extra = canvas.width - 2 * count;
    for (labels) |label| extra -= label.len;
    for (labels, 0..) |label, i| {
        if (i != 0) {
            const gap = extra / (count - 1) + @intFromBool(i <= extra % (count - 1));
            canvas.spaces(1);
            if (i <= active) canvas.ink(frame.skin.color[2]) else canvas.add(0, "\x1b[2m");
            for (2..gap) |_| canvas.glyph("─", "-");
            canvas.reset();
            canvas.spaces(1);
        }
        if (i < active or frame.complete) {
            canvas.ink(frame.skin.color[2]);
            canvas.glyph("✓", "+");
        } else if (i == active) {
            canvas.ink(frame.skin.color[1]);
            canvas.add(0, "\x1b[1m");
            canvas.glyph("●", ">");
        } else {
            canvas.add(0, "\x1b[2m");
            canvas.glyph("○", "o");
        }
        canvas.spaces(1);
        canvas.text(label);
        canvas.reset();
    }
}

fn meter(canvas: *Canvas, frame: *const a.Frame) void {
    const fractions = [_][]const u8{ " ", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };
    const p = if (frame.total > 0) number(@min(frame.done, frame.total)) / number(frame.total) else 0;
    const width = canvas.width -| (canvas.col + 6);
    const glint = fmod(frame.elapsed * 0.55, 1.35) - 0.15;
    const ember = c.eq(frame.skin.name, "ember");
    const tide = c.eq(frame.skin.name, "tide");
    var empty = false;
    for (0..width) |i| {
        const u = (number(i) + 0.5) / number(width);
        const fill: i32 = @intFromFloat((p * number(width) - number(i)) * 8);
        if (fill <= 0) {
            if (!empty) {
                canvas.reset();
                canvas.add(0, "\x1b[2m");
                empty = true;
            }
            canvas.glyph("─", "-");
        } else {
            var rgb = palette.gradient(frame.skin, u);
            const d = @abs(u - glint);
            if (!frame.complete and d < 0.10) rgb = palette.mix(rgb, 0xffffff, 0.55 * (1 - 10 * d));
            canvas.ink(rgb);
            if (fill < 8) {
                canvas.glyph(fractions[@intCast(fill)], ">");
            } else if (ember) {
                canvas.glyph("▰", "#");
            } else if (tide) {
                canvas.glyph("━", "=");
            } else canvas.glyph("█", "#");
        }
    }
    canvas.reset();
    canvas.ink(frame.skin.color[2]);
    canvas.format(6, "  {d:>3}%", .{@as(u32, @intFromFloat(p * 100))});
    canvas.reset();
}

fn stats(canvas: *Canvas, frame: *const a.Frame) void {
    var left: [96]u8 = undefined;
    var right: [80]u8 = undefined;
    switch (frame.phase) {
        a.INSTALL => canvas.text(if (frame.complete) "Complete" else "Publishing files"),
        a.EXTRACT => {
            _ = c.snprintf(&left, left.len, "%zu / %zu entries", frame.done, frame.total);
            canvas.text(c.span(&left));
        },
        else => {
            if (frame.phase == a.VERIFY) canvas.text("SHA-256  ");
            if (frame.total < 100000) {
                _ = c.snprintf(&left, left.len, "%zu / %zu B", frame.done, frame.total);
            } else {
                _ = c.snprintf(&left, left.len, "%.1f / %.1f MB", number(frame.done) / 1e6, number(frame.total) / 1e6);
            }
            canvas.text(c.span(&left));
        },
    }
    if (frame.phase == a.DOWNLOAD and frame.retry) {
        _ = c.snprintf(&right, right.len, "Retrying with one request");
    } else if (frame.phase == a.DOWNLOAD and frame.phase_time > 0.25 and frame.done > 0) {
        const speed = number(frame.done) / frame.phase_time;
        const remaining = number(frame.total -| frame.done) / speed;
        if (remaining < 1.0) {
            _ = c.snprintf(&right, right.len, "%.1f MB/s  <1s left", speed / 1e6);
        } else {
            _ = c.snprintf(&right, right.len, "%.1f MB/s  ~%.0fs left", speed / 1e6, remaining);
        }
    } else {
        const suffix: [*c]const u8 = if (frame.app.jobs == 1) "" else "s";
        _ = c.snprintf(&right, right.len, "%d worker%s  /  %.1fs", frame.app.jobs, suffix, frame.elapsed);
    }
    const value = c.span(&right);
    if (value.len + 2 + canvas.col <= canvas.width) {
        canvas.spaces(canvas.width - value.len - canvas.col);
        canvas.text(value);
    }
}

pub export fn paint(frame: *const a.Frame, previous: c_int) c_int {
    var canvas = Canvas{
        .width = @intCast(@min(96, @max(0, frame.term.width -| 2))),
        .depth = frame.term.colors,
        .unicode = frame.term.unicode,
    };
    const compact = canvas.width < 52 or frame.term.height < 9;
    canvas.add(0, "\r");
    if (previous > 1) canvas.format(0, "\x1b[{d}A", .{@as(u32, @intCast(previous - 1))});
    canvas.add(0, "\x1b[2K");
    if (compact) {
        const names = [_][]const u8{ "Download", "Read", "Verify", "Extract", "Install" };
        canvas.ink(frame.skin.color[1]);
        if (frame.app.preview) canvas.text("~");
        canvas.text(names[frame.phase]);
        canvas.spaces(1);
        meter(&canvas, frame);
    } else {
        heading(&canvas, frame);
        canvas.row();
        canvas.row();
        tracker(&canvas, frame);
        canvas.row();
        meter(&canvas, frame);
        canvas.row();
        stats(&canvas, frame);
    }
    canvas.reset();
    canvas.flush(c.stderr());
    return if (compact) 1 else 7;
}
