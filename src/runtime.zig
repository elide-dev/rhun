const std = @import("std");
const c = @import("libc.zig");
const options = @import("options");

pub const panic = std.debug.FullPanic(unexpected);
fn unexpected(_: []const u8, _: ?usize) noreturn {
    @trap();
}

export fn die(reason: [*c]const u8) noreturn {
    _ = c.fprintf(c.stderr(), if (options.builder) "rhun: %s\n" else "installer: %s\n", reason);
    c.exit(1);
}
