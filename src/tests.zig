//! Native unit tests. No SDK, C compiler, network, or release assets required.
test {
    _ = @import("cli.zig");
    _ = @import("display.zig");
    _ = @import("hello.zig");
    _ = @import("palette.zig");
    _ = @import("range.zig");
    _ = @import("zip.zig");
    _ = @import("zip_budget.zig");
    _ = @import("selection.zig");
    _ = @import("release.zig");
    _ = @import("pgp.zig");
    _ = @import("provenance.zig");
    _ = @import("immutable.zig");
}
