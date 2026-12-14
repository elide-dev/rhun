// Bind the capability policy to the host environment and live terminal.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const display = @import("display.zig");

pub extern fn ui_tty(prompt: bool) bool;
extern fn ui_winsize(fd: c_int, width: *c_int, height: *c_int) bool;

pub fn size(fd: c_int, t: *a.Terminal) bool {
    return ui_winsize(fd, &t.width, &t.height);
}

pub fn env(key: [*:0]const u8) []const u8 {
    const value = c.getenv(key);
    return if (value == null) "" else std.mem.span(value);
}

const Environment = struct {
    pub fn get(_: Environment, key: [:0]const u8) ?[]const u8 {
        const value = c.getenv(key.ptr);
        return if (value == null) null else std.mem.span(value);
    }
};

pub fn canProbeTern() bool {
    return display.canProbeTern(Environment{});
}

pub export fn terminal_detect(fd: c_int) a.Terminal {
    var t = display.detect(Environment{}, c.isatty(fd) != 0 and c.isatty(1) != 0);
    if (t.interactive) {
        var actual = t;
        _ = size(fd, &actual);
        if (actual.width != 0) t.width = actual.width;
        if (actual.height != 0) t.height = actual.height;
    }
    return t;
}
