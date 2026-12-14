//! Fast, native development loop. The release build uses the same modules
//! with the C backend, Cosmopolitan and the Apple SDK via make.
const std = @import("std");
pub fn build(b: *std.Build) void {
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = b.graph.host,
        .optimize = b.standardOptimizeOption(.{}),
    }) });
    const run = b.addRunArtifact(tests);
    if (b.args) |args| run.addArgs(args);
    const step = b.step("test", "Run the native Zig unit tests");
    step.dependOn(&run.step);
    b.default_step = step;
}
