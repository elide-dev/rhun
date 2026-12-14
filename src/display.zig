// Capability detection is shared by previews, help, and interactive prompts.
// A PTY alone is insufficient evidence that a human is reading the output.
const std = @import("std");
const a = @import("abi.zig");
const is = std.ascii.eqlIgnoreCase;
const has = std.ascii.findIgnoreCase;
const truecolor = 1 << 24;

// Preserve the distinction between missing and explicitly empty variables
// for opt-outs such as NO_COLOR and NO_EMOJI.
fn read(env: anytype, key: [:0]const u8) []const u8 {
    return env.get(key) orelse "";
}

fn oneOf(value: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (is(value, choice)) return true;
    return false;
}

// Some agents allocate real PTYs. Never send them a capability query. Avoid
// generic editor markers also present in ordinary interactive terminals.
fn automated(env: anytype) bool {
    const markers = [_][:0]const u8{
        "CI",                             "GITHUB_ACTIONS", "GITLAB_CI",       "BUILDKITE",        "JENKINS_URL",
        "RHUN_AGENT",                     "ELIDE_AGENT",    "AI_AGENT",        "AGENT",            "CLAUDECODE",
        "CLAUDE_CODE_ENTRYPOINT",         "CODEX_CI",       "CODEX_THREAD_ID", "CODEX_SESSION_ID", "CODEX_SANDBOX",
        "CODEX_SANDBOX_NETWORK_DISABLED", "CURSOR_AGENT",   "GEMINI_CLI",      "COPILOT_CLI",      "OPENCODE",
        "CLINE_ACTIVE",                   "AMP_THREAD_ID",
    };
    for (markers) |marker| {
        const value = read(env, marker);
        if (value.len != 0 and !oneOf(value, &.{ "0", "false", "off", "no" })) return true;
    }
    return false;
}

fn dimension(input: []const u8, fallback: c_int) c_int {
    const text = std.mem.trimStart(u8, input, &std.ascii.whitespace);
    const digits = if (std.mem.startsWith(u8, text, "+")) text[1..] else text;
    var value: c_int = 0;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return fallback;
        value = value * 10 + (digit - '0');
        if (value > 65535) return fallback;
    }
    return if (value == 0) fallback else value;
}

fn multiplexer(term: []const u8) bool {
    return std.mem.startsWith(u8, term, "screen") or std.mem.startsWith(u8, term, "tmux");
}

fn depth(env: anytype, term: []const u8, modern: bool, mux: bool) c_int {
    const color = read(env, "RHUN_COLOR");
    if (is(color, "16")) return 16;
    if (is(color, "256")) return 256;
    if (is(color, "truecolor")) return truecolor;
    if (color.len != 0 and !is(color, "auto")) return 0;
    if (is(term, "linux")) return 16;
    if (oneOf(read(env, "COLORTERM"), &.{ "truecolor", "24bit" }) or
        has(term, "-direct") != null or (modern and !mux)) return truecolor;
    if (has(term, "256color") != null) return 256;
    if (oneOf(term, &.{ "ansi", "screen", "tmux" }) or std.mem.startsWith(u8, term, "xterm") or
        std.mem.startsWith(u8, term, "rxvt") or has(term, "color") != null) return 16;
    return 0;
}

pub fn detect(env: anytype, tty: bool) a.Terminal {
    var t = std.mem.zeroes(a.Terminal);
    t.width = 80;
    t.height = 24;
    const term = read(env, "TERM");
    if (oneOf(read(env, "RHUN_MOTION"), &.{ "off", "0" }) or
        !tty or env.get("NO_COLOR") != null or
        is(read(env, "CLICOLOR"), "0") or is(read(env, "FORCE_COLOR"), "0") or
        oneOf(term, &.{ "dumb", "unknown", "vt100", "vt220", "vt52" }) or
        has(term, "mono") != null or automated(env)) return t;

    const program = read(env, "TERM_PROGRAM");
    const windows_terminal = read(env, "WT_SESSION").len != 0;
    const modern = oneOf(program, &.{ "iTerm.app", "WezTerm", "ghostty", "tern" }) or
        oneOf(term, &.{ "xterm-ghostty", "xterm-kitty" }) or windows_terminal;
    const mux = read(env, "TMUX").len != 0 or read(env, "STY").len != 0 or read(env, "ZELLIJ").len != 0 or multiplexer(term);
    t.colors = depth(env, term, modern, mux);
    if (t.colors == 0) return t;
    t.interactive = true;
    t.width = dimension(read(env, "COLUMNS"), 80);
    t.height = dimension(read(env, "LINES"), 24);

    // Encoding and font coverage are independent of color depth. Explicit
    // locales outrank the implied UTF-8 of Windows Terminal.
    const glyphs = read(env, "RHUN_GLYPHS");
    if (glyphs.len == 0 or is(glyphs, "auto")) {
        var locale = read(env, "LC_ALL");
        if (locale.len == 0) locale = read(env, "LC_CTYPE");
        if (locale.len == 0) locale = read(env, "LANG");
        t.unicode = !is(term, "linux") and (has(locale, "utf-8") != null or
            has(locale, "utf8") != null or (locale.len == 0 and windows_terminal));
        t.emoji = t.unicode and !mux and (modern or is(program, "Apple_Terminal"));
    } else {
        t.unicode = oneOf(glyphs, &.{ "unicode", "emoji" });
        t.emoji = is(glyphs, "emoji");
    }
    if (env.get("NO_EMOJI") != null) t.emoji = false;
    return t;
}

// The caller has already applied ordinary terminal eligibility, including
// agent and CI detection. Never negotiate through known multiplexers.
pub fn canProbeTern(env: anytype) bool {
    const tsp = read(env, "TERN_TSP");
    if (is(tsp, "0") or env.get("TMUX") != null or env.get("STY") != null or
        env.get("ZELLIJ") != null or multiplexer(read(env, "TERM"))) return false;
    return is(read(env, "TERM_PROGRAM"), "tern") or is(tsp, "1");
}

const Fixture = struct {
    rows: []const [2][]const u8,

    fn get(self: Fixture, key: [:0]const u8) ?[]const u8 {
        for (self.rows) |row| {
            if (std.mem.eql(u8, row[0], key)) return row[1];
        }
        return null;
    }
};

test "plain mode takes precedence over explicit rich output on a PTY" {
    const rich = [_][2][]const u8{
        .{ "TERM_PROGRAM", "tern" }, .{ "RHUN_COLOR", "truecolor" }, .{ "RHUN_GLYPHS", "emoji" },
    };
    const env = Fixture{ .rows = &rich };
    try std.testing.expect(!detect(env, false).interactive);
    try std.testing.expect(detect(env, true).emoji);
    for ([_][2][]const u8{
        .{ "RHUN_MOTION", "off" },      .{ "NO_COLOR", "" },  .{ "CLICOLOR", "0" },
        .{ "FORCE_COLOR", "0" },        .{ "TERM", "vt220" }, .{ "TERM", "xterm-MONO" },
        .{ "CODEX_SESSION_ID", "abc" }, .{ "AI_AGENT", "1" }, .{ "CI", "True" },
    }) |condition| {
        const rows = rich ++ [_][2][]const u8{condition};
        const term = detect(Fixture{ .rows = &rows }, true);
        try std.testing.expect(!term.interactive and !term.unicode and !term.emoji);
        try std.testing.expectEqual(0, term.colors);
    }
    for ([_][]const u8{ "0", "FALSE", "off", "no", "" }) |disabled| {
        const rows = rich ++ [_][2][]const u8{.{ "CI", disabled }};
        try std.testing.expect(detect(Fixture{ .rows = &rows }, true).interactive);
    }
}

test "color depth, locale and glyph coverage fall back independently" {
    const unknown = detect(Fixture{ .rows = &.{.{ "TERM", "unknown-device" }} }, true);
    try std.testing.expectEqual(0, unknown.colors);
    const console = detect(Fixture{ .rows = &.{ .{ "TERM", "linux" }, .{ "LANG", "en_US.UTF-8" }, .{ "COLORTERM", "24bit" } } }, true);
    try std.testing.expectEqual(16, console.colors);
    try std.testing.expect(!console.unicode and !console.emoji);
    const mux = detect(Fixture{ .rows = &.{ .{ "TERM_PROGRAM", "WezTerm" }, .{ "TERM", "screen-256color" }, .{ "LANG", "fr_FR.utf8" } } }, true);
    try std.testing.expectEqual(256, mux.colors);
    try std.testing.expect(mux.unicode and !mux.emoji);
    const modern = detect(Fixture{ .rows = &.{.{ "WT_SESSION", "abc" }} }, true);
    try std.testing.expectEqual(truecolor, modern.colors);
    try std.testing.expect(modern.emoji);
    const ascii = detect(Fixture{ .rows = &.{ .{ "WT_SESSION", "abc" }, .{ "LC_ALL", "C" }, .{ "LC_CTYPE", "en_US.UTF-8" } } }, true);
    try std.testing.expectEqual(truecolor, ascii.colors);
    try std.testing.expect(!ascii.unicode and !ascii.emoji);
    const opt_out = detect(Fixture{ .rows = &.{ .{ "TERM", "xterm-direct" }, .{ "RHUN_GLYPHS", "emoji" }, .{ "NO_EMOJI", "" } } }, true);
    try std.testing.expect(opt_out.unicode and !opt_out.emoji);
}

test "terminal dimensions are bounded positive decimal numbers" {
    for ([_][]const u8{ "", "0", "-2", "1_000", "256 ", "65536", "9" ** 512 }) |invalid| {
        try std.testing.expectEqual(80, dimension(invalid, 80));
    }
    try std.testing.expectEqual(65535, dimension(" +65535", 80));
    const term = detect(Fixture{ .rows = &.{ .{ "TERM", "ansi" }, .{ "COLUMNS", "99" }, .{ "LINES", "12" } } }, true);
    try std.testing.expectEqual(99, term.width);
    try std.testing.expectEqual(12, term.height);
}

test "Tern opt-in never overrides a multiplexer or explicit opt-out" {
    try std.testing.expect(!canProbeTern(Fixture{ .rows = &.{} }));
    try std.testing.expect(canProbeTern(Fixture{ .rows = &.{.{ "TERM_PROGRAM", "TeRn" }} }));
    try std.testing.expect(canProbeTern(Fixture{ .rows = &.{.{ "TERN_TSP", "1" }} }));
    try std.testing.expect(!canProbeTern(Fixture{ .rows = &.{ .{ "TERM_PROGRAM", "tern" }, .{ "TERN_TSP", "0" } } }));
    for ([_][2][]const u8{ .{ "TMUX", "" }, .{ "STY", "screen" }, .{ "ZELLIJ", "0" }, .{ "TERM", "tmux-256color" }, .{ "TERM", "screen" } }) |mux| {
        try std.testing.expect(!canProbeTern(Fixture{ .rows = &.{ .{ "TERN_TSP", "1" }, mux } }));
    }
}
