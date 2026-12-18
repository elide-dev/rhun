// Human-readable guidance and the machine-readable plan share selection and
// trust decisions. Only the presentation layer changes with the terminal.
const std = @import("std");
const a = @import("abi.zig");
const immutable = @import("immutable.zig");
const assetUrl = @import("fetch.zig").assetUrl;
const c = @import("libc.zig");
const options = @import("options");
const questions = @import("questions.zig");
const Str = [*c]const u8;

const Page = struct {
    term: a.Terminal,
    skin: a.Skin,
    native: bool = false,

    fn row(self: *const Page, key: Str, detail: Str) void {
        if (self.native) return a.tern_option(key, detail);
        const heading = detail[0] == 0;
        const out = c.stdout();
        _ = c.fputs(if (heading) "\n" else "  ", out);
        a.accent(out, self.term, if (heading) self.skin.color[1] else self.skin.color[2]);
        if (heading and self.term.unicode) _ = c.printf("%s ", self.skin.symbol);
        _ = c.fputs(key, out);
        if (self.term.colors != 0) _ = c.fputs("\x1b[0m", out);
        if (!heading) {
            const pad = 24 - @as(c_int, @intCast(c.strlen(key)));
            if (self.term.interactive and (self.term.width < 27 + c.strlen(detail) or pad <= 0)) {
                _ = c.fputs("\n    ", out);
            } else _ = c.printf("%*s", @as(c_int, @max(pad, 1)), "");
            _ = c.fputs(detail, out);
        }
        _ = c.putchar('\n');
    }
};

export fn help(app: a.Presentation) void {
    const r: *const a.Release = app.release;
    const assets = r.assets[0..r.count];
    var native = false;
    var portable = false;
    for (assets) |*asset| {
        if (a.native_asset(asset)) native = true else portable = true;
    }
    var p = Page{
        .skin = a.choose_skin(app),
        .term = if (app.plain) std.mem.zeroes(a.Terminal) else a.terminal_detect(2),
    };
    if (p.term.interactive and p.term.width >= 40) {
        p.native = a.tern_help(&r.name, &r.version, &p.skin.color);
    }
    var title: [128]u8 = undefined;
    _ = c.snprintf(&title, title.len, "%s %s  |  Installer", &r.name, &r.version);
    if (p.native) {
        a.tern_option(&title, "");
    } else {
        if (p.term.emoji) _ = c.printf("%s ", p.skin.emoji);
        a.accent(c.stdout(), p.term, p.skin.color[0]);
        _ = c.fputs(&title, c.stdout());
        _ = c.puts(if (p.term.colors != 0) "\x1b[0m" else "");
    }

    p.row("Usage", "installer [variant] [options]");
    if (portable) p.row("Archive installs", if (r.manifest[0] != 0) "Update managed files and preserve other files." else "Install into a new directory.");
    if (native) p.row("Native installers", "Require explicit approval. Review --plan first.");
    p.row("Inspect", "");
    p.row("-h, --help", "Show this guide.");
    if (options.macos) p.row("--gui", "Open the graphical installer. Use this option alone.");
    p.row("--version", "Show product and version.");
    p.row("--list", "List all builds for this release.");
    p.row("--plan, --dry-run", "Show the selection and changes offline.");
    p.row("--require-sandbox", "Require Landlock and seccomp for a Linux plan.");
    p.row("--plan --json", "Write a machine-readable plan to stdout.");
    if (portable) {
        p.row("--events=jsonl", "Stream local installation events to stdout.");
        p.row("--events=jsonl-v2", "Include archive selection, transport and proof status.");
        p.row("--github-actions", "Group logs and append a GitHub step summary.");
        p.row("--no-summary", "Let the calling action own its summary.");
        p.row("--tool-cache", "Reuse verified archives in RUNNER_TOOL_CACHE.");
    }
    p.row("--github", "Prefer GitHub release assets when supplied.");
    p.row("--verify-only", if (native) "Verify payload and any native publisher without launching." else "Fetch and check the archive without installing.");
    if (portable) p.row("--list-files", "Verify the archive and list type, bytes and path.");
    p.row("--licenses", "Print embedded dependency licenses.");
    p.row("Release variants", "");
    variants: for (assets, 0..) |*asset, i| {
        if (asset.component[0] != 0) continue;
        for (assets[0..i]) |*previous| if (previous.component[0] == 0 and c.eq(&asset.flavor, &previous.flavor)) continue :variants;
        var flag: [40]u8 = undefined;
        _ = c.snprintf(&flag, flag.len, "--%s", &asset.flavor);
        p.row(&flag, if (c.eq(&asset.flavor, "default")) "Selected unless overridden." else "Select this distribution.");
    }

    for (assets) |*asset| {
        if (asset.requirement[0] == 0 or !c.eq(&asset.os, "linux")) continue;
        p.row("--libc=glibc|musl", "Select Linux libc and enforce its minimum version.");
        for (assets) |*other| if (c.eq(&other.requirement, "musl")) {
            p.row("--musl", "Select the static musl build.");
            break;
        };
        break;
    }
    components: for (assets, 0..) |*asset, i| {
        if (asset.component[0] == 0) continue;
        for (assets[0..i]) |*previous| if (c.eq(&asset.component, &previous.component)) continue :components;
        var flag: [48]u8 = undefined;
        _ = c.snprintf(&flag, flag.len, "--with-%s[=FILE]", &asset.component);
        p.row(&flag, "Install a component. Supply FILE with --archive.");
    }
    for (r.rules[0..r.rule_count]) |*rule| {
        const name = std.mem.sliceTo(rule, ' ');
        if (@import("components.zig").concrete(r, name)) continue;
        var flag: [48]u8 = undefined;
        const label = std.fmt.bufPrintZ(&flag, "--with-{s}", .{name}) catch unreachable;
        p.row(label.ptr, "Install this group and its requirements.");
    }
    if (r.manifest[0] != 0) p.row("--only-base", "Drop previously installed components.");
    p.row("Install", "");
    p.row("-y, --yes, --noninteractive", "Run without questions (default).");
    p.row("--install-digest HASH", "Pin the base archive by SHA-256 or blake3:HEX.");
    if (portable) p.row("--component-digest PIN", "Pin each --with-NAME by NAME:sha256:HEX or NAME:blake3:HEX.");
    if (native) p.row("--allow-native", "Open the verified GUI. Admin approval may follow.");
    p.row("--archive FILE", "Use a local copy with the expected digest.");
    p.row("--require-attestation", "Require signed stage and upstream proof.");
    p.row("--release-bundle FILE", "Verify a local GitHub release bundle offline.");
    p.row("--require-release-attestation", "Require GitHub release proof for every selection.");
    p.row("--expect-release OWNER/REPO@TAG", "Require a signed stage and this exact GitHub release.");
    p.row("--strict-ci", "Portable, direct and noninteractive. No PATH, registry or telemetry.");
    if (r.interactive) p.row("--interactive", "Review choices and confirm in a human terminal.");
    if (portable) {
        if (native) p.row("Archive installs", "");
        p.row("--prefix, --install-dir DIR", "Override the destination.");
        p.row("--installer-format FMT", "Select a published tzst, txz, tgz, zip or store archive.");
        p.row("--preserve-installer", "Keep verified downloads in the current directory.");
        p.row("--no-path", "Skip PATH and launcher changes.");
        p.row("--add-path", if (r.launcher[0] != 0) "Link into ~/.local/bin on Unix (default)." else "Append bin to your user PATH.");
        p.row("--shell SHELL", "With --add-path on Unix: bash, zsh, fish or sh.");
        p.row("--register", "Register App Paths for this Windows user.");
    }
    p.row("Network  /  TLS 1.3", "");
    p.row("--allow-origin https://HOST[:PORT]", "Restrict downloads and redirects. Repeat for each origin.");
    p.row("--jobs N", "Use 1 to 16 workers for transfers and extraction.");
    if (portable) p.row("--mbps N", "Estimate transfer and decoding at this speed in Mb/s.");
    p.row("--proxy URL", "Override environment routing with HTTP or HTTPS.");
    p.row("--no-proxy", "Ignore HTTPS_PROXY, ALL_PROXY and NO_PROXY.");
    if (r.endpoint[0] != 0) {
        p.row("Install reporting", "");
        p.row("--telemetry", "Share outcome, version, OS and coarse timings.");
        p.row("--no-telemetry", "Disable reports and questions about sending them.");
        p.row("INSTALLER_TELEMETRY=0", "Disable reporting for this process.");
        p.row("Default", if (r.opt_out) "On unless disabled. Review with --plan." else "Off unless enabled. Review with --plan.");
    }
    p.row("Display", "");
    p.row("--preview", "Simulate progress offline without installing.");
    p.row("--skin NAME", "Choose aurora, ember or tide.");
    p.row("--no-banner", "Omit the startup banner.");
    p.row("--debug, --trace", "Show selection and per-archive diagnostics.");
    p.row("--plain, --no-color", "Disable color, animation and native surfaces.");
    p.row("Examples", "");
    p.row("installer --plan", "Review the proposed action and trust checks.");
    if (native) p.row("installer --verify-only", "Check the selected file before opening it.");
    if (portable) p.row("installer --list-files", "Read the archive inventory before installing.");
    if (p.native) a.tern_end_help();
}

export fn distributions(r: *const a.Release) void {
    _ = c.printf("%s %s | %u distributions\n", &r.name, &r.version, r.count);
    for (r.assets[0..r.count]) |*asset| {
        if (asset.component[0] != 0) _ = c.printf("--with-%s  ", &asset.component);
        if (asset.requirement[0] != 0) _ = c.printf("%s  ", &asset.requirement);
        _ = c.printf("%s-%s %-4s  --%-12s %-5s %10llu bytes  %s\n", &asset.os, &asset.arch, &asset.cpu, &asset.flavor, &asset.format, asset.size, assetUrl(asset));
    }
}

fn optional(text: Str) ?[]const u8 {
    return if (text == null) null else c.span(text);
}

// Keep JSON streaming, including unbounded external archive path arguments.
fn writeStdout(bytes: []const u8) !void {
    if (bytes.len != 0 and c.fwrite(bytes.ptr, 1, bytes.len, c.stdout()) != bytes.len) return error.WriteFailed;
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    try writeStdout(w.buffered());
    w.end = 0;
    for (data[0 .. data.len - 1]) |bytes| try writeStdout(bytes);
    for (0..splat) |_| try writeStdout(data[data.len - 1]);
    return std.Io.Writer.countSplat(data, splat);
}

fn fields(json: *std.json.Stringify, object: anytype) !void {
    inline for (std.meta.fields(@TypeOf(object))) |field| {
        try json.objectField(field.name);
        try json.write(@field(object, field.name));
    }
}

fn writePlan(plan: *const a.Plan, route: Str, native: bool) !void {
    const app = plan.app;
    const r: *const a.Release = app.release;
    const asset: *const a.Asset = app.asset;
    const integration = &plan.integration;
    for ([_]Str{ plan.prefix, plan.archive, &integration.summary }) |path| {
        if (!std.unicode.utf8ValidateSlice(c.span(path))) a.die("JSON plans require UTF-8 paths");
    }

    var buffer: [2048]u8 = undefined;
    var stdout = std.Io.Writer{ .vtable = &.{ .drain = drain }, .buffer = &buffer };
    var json = std.json.Stringify{ .writer = &stdout };
    try json.beginObject();
    try fields(&json, .{
        .name = c.span(&r.name),
        .version = c.span(&r.version),
        .os = c.span(&asset.os),
        .arch = c.span(&asset.arch),
        .cpu = c.span(&asset.cpu),
        .variant = c.span(&asset.flavor),
        .format = c.span(&asset.format),
        .libc = if (asset.requirement[0] == 0 or !c.eq(&asset.os, "linux")) null else c.span(&asset.requirement),
        .manifest = if (native or r.manifest[0] == 0) null else c.span(&r.manifest),
        .preserve_installer = plan.preserve,
        .jobs = app.jobs,
        .bytes = asset.size,
        .signed = app.signed_stage,
        .attested = r.attested,
        .trusted_attestation = app.signed_stage and r.attested,
        .verified_release = immutable.identity(r),
        .release_subject = immutable.subject(asset),
        .source = if (r.attested) c.span(&r.source) else null,
        .ref = if (r.attested) c.span(&r.publishing_ref) else null,
        .commit = if (r.attested) c.span(&r.commit) else null,
        .url = c.span(assetUrl(asset)),
        .archive = optional(plan.archive),
        .destination = optional(plan.prefix),
        .sandbox = optional(plan.sandbox),
        .transport = c.span(route),
        .add_path = integration.add_path,
        .register = integration.reg,
        .integration = if (native) null else c.span(&integration.summary),
    });
    if (asset.requirement[0] != 0 and !c.eq(&asset.os, "linux")) {
        const windows = c.eq(&asset.os, "windows");
        try json.objectField(if (windows) "windows_minimum" else "macos_minimum");
        try json.write(c.span(&asset.requirement)[if (windows) "windows>=".len else "macos>=".len..]);
    }
    try json.objectField(if (asset.blake3) "blake3" else "sha256");
    try json.write(c.span(&asset.sha));
    try json.objectField("components");
    try json.beginArray();
    for (plan.components[0..plan.component_count], 0..) |ptr, i| {
        const component: *const a.Asset = ptr;
        const archive = plan.component_archives[i];
        if (!std.unicode.utf8ValidateSlice(c.span(archive))) a.die("JSON plans require UTF-8 paths");
        try json.beginObject();
        try json.objectField(if (component.blake3) "blake3" else "sha256");
        try json.write(c.span(&component.sha));
        try fields(&json, .{
            .name = c.span(&component.component),
            .requested = plan.requested[i],
            .keeping = plan.keeping[i],
            .format = c.span(&component.format),
            .bytes = component.size,
            .release_subject = immutable.subject(component),
            .url = c.span(assetUrl(component)),
            .archive = optional(archive),
        });
        try json.endObject();
    }
    try json.endArray();
    if (native) {
        try json.objectField("native");
        try json.write(.{
            .action = c.span(questions.nativeAction(asset)),
            .publisher_type = c.span(questions.publisherType(asset)),
            .publisher = c.span(&asset.publisher),
            .member = if (asset.member[0] != 0) c.span(&asset.member) else null,
            .requires_flag = "--allow-native",
            .may_request_elevation = true,
        });
    }
    try json.objectField("telemetry");
    if (r.endpoint[0] == 0) {
        try json.write(null);
    } else {
        try json.write(.{
            .mode = if (r.opt_out) "opt-out" else "opt-in",
            .success = plan.report_success,
            .failure = c.span(a.failure_policy(plan)),
            .endpoint = c.span(&r.endpoint),
        });
    }
    try json.objectField("inventory");
    if (asset.entries == 0) {
        try json.write(null);
    } else {
        try json.beginObject();
        try fields(&json, .{ .entries = asset.entries, .expanded_bytes = asset.expanded });
        try json.objectField("roots");
        try json.beginArray();
        var roots = std.mem.splitScalar(u8, c.span(&asset.roots), ',');
        while (roots.next()) |root| try json.write(root);
        try json.endArray();
        try json.endObject();
    }
    try json.endObject();
    try stdout.writeByte('\n');
    try stdout.flush();
    if (c.fflush(c.stdout()) != 0) return error.WriteFailed;
}

export fn describe(plan: *const a.Plan, json: bool) void {
    const app = plan.app;
    const r: *const a.Release = app.release;
    const asset: *const a.Asset = app.asset;
    const native = a.native_asset(asset);
    const route: Str = if (plan.archive != null) "Offline archive" else a.transport_policy();
    if (json) return writePlan(plan, route, native) catch a.die("cannot write JSON plan");

    _ = c.printf("%s %s | %s-%s %s | %s %s | %d workers\n", &r.name, &r.version, &asset.os, &asset.arch, &asset.cpu, &asset.flavor, &asset.format, app.jobs);
    _ = c.printf("%s\n%llu bytes | %s %s\n", assetUrl(asset), asset.size, @import("digest.zig").label(asset), &asset.sha);
    if (plan.archive != null) {
        const format: Str = if (c.eq(&asset.format, "zip")) "ZIP" else &asset.format;
        _ = c.printf("Local %s: %s\n", format, plan.archive);
    } else _ = c.printf("TLS 1.3 | %s\n", route);
    if (asset.requirement[0] != 0) {
        if (c.eq(&asset.os, "windows")) {
            _ = c.printf("Minimum Windows: %s\n", asset.requirement["windows>=".len..].ptr);
        } else if (c.eq(&asset.os, "macos")) {
            _ = c.printf("Minimum macOS: %s\n", asset.requirement["macos>=".len..].ptr);
        } else _ = c.printf("Linux libc: %s\n", &asset.requirement);
    }
    for (plan.components[0..plan.component_count], 0..) |ptr, i| {
        const part: *const a.Asset = ptr;
        if (plan.keeping[i]) _ = c.printf("Keeping component %s\n", &part.component);
        _ = c.printf("Component %s: %s (%llu bytes)\n%s\n%s %s\n", &part.component, &part.format, part.size, plan.component_archives[i] orelse assetUrl(part), @import("digest.zig").label(part), &part.sha);
    }
    if (plan.preserve) _ = c.puts("Keep verified downloads in the current directory.");
    if (!native and r.manifest[0] != 0) _ = c.printf("Replace files listed in %s and preserve other files.\n", &r.manifest);
    if (plan.sandbox != null) _ = c.printf("Plan sandbox: %s\n", plan.sandbox);
    _ = c.puts(if (app.signed_stage) "Installer: OpenPGP signature verified" else "Installer: unsigned development build");
    if (r.attested) {
        const trust: Str = if (app.signed_stage) "" else " (untrusted keys)";
        _ = c.printf("GitHub provenance: %s @ %s (%s)%s\n", &r.source, &r.commit, &r.publishing_ref, trust);
    } else _ = c.puts("Upstream provenance: absent");
    if (r.release_repository[0] != 0) {
        _ = c.printf("Verified GitHub release %s @ %s\n", &r.release_repository, &r.release_tag);
    }
    if (native) {
        _ = c.printf("Required %s: %s\n", questions.publisherType(asset), &asset.publisher);
        _ = c.printf("Native handoff: %s\n", questions.nativeAction(asset));
        if (asset.member[0] != 0) _ = c.printf("Installer in image: %s\n", &asset.member);
        _ = c.puts("Requires --allow-native. The graphical installer chooses the destination and may request administrator approval.");
    } else if (asset.entries != 0) {
        _ = c.printf("Contents: %u entries, %llu bytes expanded\nTop level: %s\n", asset.entries, asset.expanded, &asset.roots);
    } else _ = c.puts("Contents: use --list-files to inspect verified archives");
    if (r.endpoint[0] != 0) {
        const mode: Str = if (r.opt_out) "opt-out" else "opt-in";
        const success: Str = if (plan.report_success) "send" else "off";
        _ = c.printf("Reporting: %s | success %s | failure %s | %s\n", mode, success, a.failure_policy(plan), &r.endpoint);
    }
    if (!native) _ = c.printf("Destination: %s\n%s\n", plan.prefix, &plan.integration.summary);
    _ = c.fflush(c.stdout());
}
