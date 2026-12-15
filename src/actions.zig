// Render serialized installer events as GitHub workflow commands. Only fixed
// text goes into command properties. Display identifiers are also constrained
// at the descriptor boundary, but never pass free text through either format.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const events = @import("events.zig");
const Str = []const u8;
const File = ?*anyopaque;

fn identifier(s: Str) Str {
    for (s) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => {},
        else => return "?",
    };
    return s;
}

fn print(file: File, comptime fmt: Str, args: anytype) void {
    var buf: [3072]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = c.fwrite(line.ptr, 1, line.len, file);
}

const Group = enum {
    download,
    read,
    verify,
    install,

    fn of(phase: events.Phase) Group {
        return switch (phase) {
            .download => .download,
            .read => .read,
            .verify => .verify,
            .extract, .overlay, .install, .stage, .publish, .cleanup => .install,
        };
    }

    fn title(g: Group) Str {
        return switch (g) {
            .download => "📦 Download",
            .read => "📦 Read archives",
            .verify => "🔏 Verify",
            .install => "⚡ Install",
        };
    }
};

// Each selected archive may transfer, verify, extract and overlay once,
// followed by four final operations for the installation.
const Row = struct {
    phase: events.Phase,
    component: [32]u8,
    duration_ms: u64,
    bytes: usize,
    failure: ?events.Category,

    fn log(row: *const Row) void {
        const what = std.mem.sliceTo(&row.component, 0);
        const status: Str = if (row.failure == .cancelled) "cancelled" else if (row.failure != null) "failed" else "complete";
        print(events.output(), "{s}{s}{s} · {s} · {d} ms", .{
            @tagName(row.phase), if (what.len > 0) " " else "", what, status, row.duration_ms,
        });
        if (row.bytes != 0) print(events.output(), " · {d} bytes", .{row.bytes});
        _ = c.fputs("\n", events.output());
    }
};

var rows: [4 * a.MAX_ARCHIVES + 4]Row = undefined;
var count: usize = 0;
var current: ?Group = null;
var write_summary = false;
var identity: [2400]u8 = undefined;
var label: Str = "Installer";
var archives: usize = 0;
var digests: Str = "SHA-256";
var verified: usize = 0;
var signature: Str = "Not checked";
var provenance: Str = "Not checked";
var release_verified = false;

pub fn configure(summary: bool) void {
    write_summary = summary;
}

pub fn init(plan: *const a.Plan, summary: bool) void {
    configure(summary);
    const release: *const a.Release = plan.app.release;
    const asset: *const a.Asset = plan.app.asset;
    digests = @import("digest.zig").algorithms(plan);
    archives = 1 + plan.component_count;
    signature = if (plan.app.signed_stage) "OpenPGP verified" else "Unsigned";
    release_verified = release.release_repository[0] != 0;
    provenance = if (plan.app.signed_stage and release.attested) "GitHub attestation verified" else "Not verified";
    var out = std.Io.Writer.fixed(&identity);
    out.print("{s} {s} · {s}-{s} · base", .{
        identifier(c.span(&release.name)), identifier(c.span(&release.version)),
        identifier(c.span(&asset.os)),     identifier(c.span(&asset.arch)),
    }) catch return;
    for (plan.components[0..plan.component_count]) |component| {
        const extra: *const a.Asset = component;
        out.print(", {s}", .{identifier(c.span(&extra.component))}) catch return;
    }
    label = out.buffered();
}

fn closeGroup() void {
    if (current != null) _ = c.fputs("::endgroup::\n", events.output());
    current = null;
}

fn openGroup(group: Group) void {
    if (current == group) return;
    closeGroup();
    print(events.output(), "::group::{s}\n", .{group.title()});
    current = group;
}

fn advice(category: events.Category) Str {
    return switch (category) {
        .setup => "Check installer options and the target platform with --plan.",
        .read => "Check the archive path, length and read permissions.",
        .download => "Check network access and release availability, then retry.",
        .verify => if (std.mem.eql(u8, digests, "SHA-256")) "Archive SHA-256 verification failed. Replace the affected archive with a trusted copy." else "Archive digest verification failed. Replace the affected archive with a trusted copy.",
        .extract => "Check archive contents and available disk space.",
        .overlay => "Check for conflicting files in the selected components.",
        .install => "Check the installation directory and its permissions.",
        .integration => "Check PATH settings and permissions or retry with --no-path.",
        .cancelled => "Installation cancelled. Retry when the runner is ready.",
    };
}

fn appendSummary(event: events.Event) void {
    const path = c.getenv("GITHUB_STEP_SUMMARY");
    if (path == null or path[0] == 0) return;
    const os = @import("os.zig");
    var info: os.Stat = undefined;
    if (os.os_lstat(path, &info) and !info.regular) return;
    const file = c.fopen(path, "ab") orelse return;
    defer _ = c.fclose(file);
    const status: Str = if (event.category == null) "✅ Installed" else "❌ Installation failed";
    print(file, "\n\n### {s} `{s}` · {d} ms\n\n", .{ status, label, event.elapsed_ms });
    if (event.category) |category| print(file, "**{s}** — {s}\n\n", .{ @tagName(category), advice(category) });
    _ = c.fputs("<details>\n<summary>Timing and verification</summary>\n\n", file);
    print(file, "- Installer signature — {s}\n- Upstream provenance — {s}\n", .{ signature, provenance });
    if (release_verified) _ = c.fputs("- GitHub immutable release — Verified\n", file);
    if (archives == 0) {
        _ = c.fputs("- Archive SHA-256 — Not checked\n", file);
    } else {
        print(file, "- Archive {s} — {d} of {d} verified\n", .{ digests, verified, archives });
    }
    if (count > 0) {
        _ = c.fputs("\n| Operation | Component | Duration | Status |\n| --- | --- | ---: | --- |\n", file);
        for (rows[0..count]) |*row| {
            const name = std.mem.sliceTo(&row.component, 0);
            const result: Str = if (row.failure == .cancelled) "Cancelled" else if (row.failure != null) "Failed" else "OK";
            print(file, "| {s} | `{s}` | {d} ms | {s} |\n", .{
                @tagName(row.phase), if (name.len != 0) name else "all", row.duration_ms, result,
            });
        }
    }
    _ = c.fputs("\n</details>\n\n", file);
}

fn finish(event: events.Event) void {
    // Transfers can overlap verification and extraction. Stream transfers
    // live, then render the other phases together without nesting groups.
    const log = events.output();
    if (archives > 0) {
        openGroup(.verify);
        print(log, "Installer signature — {s}\nUpstream provenance — {s}\nArchive {s} — {d} of {d} verified\n", .{
            signature, provenance, digests, verified, archives,
        });
        if (release_verified) _ = c.fputs("GitHub immutable release — Verified\n", log);
        for (rows[0..count]) |*row| if (row.phase == .verify) row.log();
        for (rows[0..count]) |*row| {
            if (Group.of(row.phase) != .install) continue;
            openGroup(.install);
            row.log();
        }
    }
    closeGroup();
    if (event.category) |category| {
        var note: [64]u8 = undefined;
        const detail: Str = for (rows[0..count]) |*row| {
            if (row.failure != category or row.component[0] == 0 or category == .cancelled) continue;
            break std.fmt.bufPrint(&note, "Component {s} failed. ", .{std.mem.sliceTo(&row.component, 0)}) catch "";
        } else "";
        print(log, "::error title=Installation failed ({s})::{s} · {d} ms. {s}{s}\n", .{
            @tagName(category), label, event.elapsed_ms, detail, advice(category),
        });
    } else {
        print(log, "✅ Installed {s} · {d} ms\n", .{ label, event.elapsed_ms });
    }
    if (write_summary) appendSummary(event);
}

pub fn onEvent(event: events.Event) void {
    const group = Group.of(event.phase);
    switch (event.kind) {
        .selection, .progress => return,
        .start => if (group == .download or group == .read) {
            openGroup(group);
        },
        .complete, .failure => {
            if (count == rows.len) return;
            const row = &rows[count];
            count += 1;
            row.* = .{
                .phase = event.phase,
                .component = @splat(0),
                .duration_ms = event.duration_ms,
                .bytes = event.bytes,
                .failure = event.category,
            };
            const component = identifier(event.component);
            if (component.len < row.component.len) @memcpy(row.component[0..component.len], component);
            if (event.phase == .verify and row.failure == null) verified += 1;
            if (group == .download or group == .read) {
                openGroup(group);
                row.log();
            }
        },
        .result => finish(event),
    }
}
