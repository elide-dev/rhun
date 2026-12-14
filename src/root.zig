const options = @import("options");
pub const panic = @import("runtime.zig").panic;

comptime {
    if (options.gui) {
        _ = @import("skin.zig");
        _ = @import("release.zig");
    } else if (options.registry) {
        _ = @import("integration.zig");
    } else if (options.landlock) {
        _ = @import("sandbox.zig");
    } else if (options.crash) {
        _ = @import("report.zig");
        _ = @import("integration.zig");
        _ = @import("questions.zig");
        _ = @import("skin.zig");
        _ = @import("terminal.zig");
        _ = @import("release.zig");
    } else {
        _ = @import("release.zig");
        _ = @import("seal.zig");
        _ = @import("provenance.zig");
        if (options.builder or options.signed_stage) _ = @import("pgp.zig");
        if (options.builder) {
            _ = @import("builder.zig");
        } else {
            _ = @import("unpack.zig");
            _ = @import("skin.zig");
            _ = @import("terminal.zig");
            _ = @import("ui.zig");
            _ = @import("tern.zig");
            if (!options.host) {
                _ = @import("guide.zig");
                _ = @import("questions.zig");
                _ = @import("integration.zig");
                _ = @import("sandbox.zig");
                _ = @import("report.zig");
                _ = @import("stage.zig");
                _ = @import("fetch.zig");
                if (options.signed_stage) _ = @import("native.zig");
            }
        }
    }
}

// Exercise both compilers' views of the C boundary whenever the instrumented
// harness starts. Fail before a fixture can cross an incompatible ABI.
comptime {
    if (options.host) @export(&layoutMatches, .{ .name = "rhun_layout_matches" });
}
fn layoutMatches(actual: [*]const usize, n: usize) callconv(.c) bool {
    const a = @import("abi.zig");
    const expected = [_]usize{
        @sizeOf(a.Config),             @offsetOf(a.Config, "key"),     @sizeOf(a.Envelope),
        @sizeOf(a.Release),            @offsetOf(a.Release, "assets"), @sizeOf(a.Asset),
        @offsetOf(a.Asset, "size"),    @offsetOf(a.Asset, "expanded"), @sizeOf(a.Presentation),
        @sizeOf(a.Skin),               @sizeOf(a.Terminal),            @sizeOf(a.Frame),
        @offsetOf(a.Frame, "elapsed"), @sizeOf(a.Plan),                @offsetOf(a.Plan, "previous"),
        @offsetOf(a.Plan, "device"),   @sizeOf(a.Integration),
    };
    return n == expected.len and @import("std").mem.eql(usize, actual[0..n], &expected);
}
