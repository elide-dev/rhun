// The parser and descriptor validator share this namespace. A product
// variant must never silently acquire the meaning of a built-in flag.
const std = @import("std");
pub const Mode = enum { install, help, version, list, plan, preview, licenses, files, verify_only };
pub const Option = enum {
    help,
    version,
    list,
    plan,
    @"dry-run",
    preview,
    licenses,
    @"list-files",
    @"verify-only",
    telemetry,
    @"no-telemetry",
    interactive,
    noninteractive,
    yes,
    @"no-path",
    @"no-color",
    @"no-banner",
    debug,
    trace,
    libc,
    @"install-dir",
    @"install-digest",
    @"component-digest",
    @"only-base",
    @"installer-format",
    @"preserve-installer",
    @"allow-native",
    @"require-sandbox",
    @"require-attestation",
    @"release-bundle",
    @"require-release-attestation",
    @"expect-release",
    @"allow-origin",
    @"strict-ci",
    plain,
    json,
    events,
    github,
    @"github-actions",
    @"no-summary",
    @"tool-cache",
    @"add-path",
    register,
    @"no-proxy",
    skin,
    shell,
    proxy,
    prefix,
    archive,
    jobs,
    mbps,
    gui,

    pub fn action(self: Option) ?Mode {
        return switch (self) {
            .help => .help,
            .version => .version,
            .licenses => .licenses,
            .list => .list,
            .plan, .@"dry-run" => .plan,
            .@"list-files" => .files,
            .@"verify-only" => .verify_only,
            .preview => .preview,
            else => null,
        };
    }
};
pub fn lookup(name: []const u8) ?Option {
    return std.meta.stringToEnum(Option, name);
}
pub fn number(value: []const u8) ?c_int {
    var n: c_int = 0;
    for (value) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
        n = n * 10 + digit - '0';
        if (n > 10000000) return null;
    }
    return if (n > 0) n else null;
}
test "every CLI control is reserved and plan aliases agree" {
    inline for (std.meta.fields(Option)) |field| {
        try std.testing.expectEqual(@as(Option, @enumFromInt(field.value)), lookup(field.name).?);
    }
    try std.testing.expectEqual(Mode.plan, lookup("dry-run").?.action().?);
    try std.testing.expectEqual(lookup("plan").?.action(), lookup("dry-run").?.action());
    try std.testing.expect(lookup("default") == null);
    try std.testing.expect(lookup("no-telemetry").?.action() == null);
}
test "option counts and bandwidth are bounded decimal integers" {
    for ([_][]const u8{ "", "0", "-1", "+2", " 3", "10000001", "9" ** 512, "1_000" }) |value| try std.testing.expect(number(value) == null);
    try std.testing.expectEqual(10000000, number("10000000").?);
    try std.testing.expectEqual(1, number("001").?);
}
