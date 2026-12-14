const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const terminal = @import("terminal.zig");
const Str = [*c]const u8;

pub fn nativeAction(asset: *const a.Asset) Str {
    if (c.eq(&asset.format, "msi")) return "Open Windows Installer with automatic restart disabled";
    if (c.eq(&asset.format, "exe")) return "Run the signed Windows installer without arguments";
    if (c.eq(&asset.format, "pkg")) return "Open the package in macOS Installer";
    return "Mount read-only, verify and open the named installer, then eject";
}

const selection = @import("selection.zig");
const hostlibc = @import("hostlibc.zig");

/// Whether any row states a libc requirement, which enables host detection.
pub fn libcRelease(r: *const a.Release) bool {
    for (r.assets[0..r.count]) |*asset| if (asset.libc[0] != 0) return true;
    return false;
}

pub fn requirement(asset: *const a.Asset, buf: *[32]u8) ?[]const u8 {
    if (asset.libc[0] == 0) return null;
    if (asset.glibc == 0) return c.span(&asset.libc);
    var version: [16]u8 = undefined;
    return std.fmt.bufPrint(buf, "glibc {s}", .{hostlibc.format(&version, asset.glibc)}) catch null;
}

pub fn hostVersion(plan: *const a.Plan, buf: *[16]u8) ?[]const u8 {
    return if (plan.host_glibc == 0) null else hostlibc.format(buf, plan.host_glibc);
}

/// One line for plans and review: the selected row's requirement, the host
/// libc and whether the variant was chosen for it.
pub fn libcText(plan: *const a.Plan, buf: *[256]u8) Str {
    const asset: *const a.Asset = plan.app.asset;
    var need: [32]u8 = undefined;
    var have: [16]u8 = undefined;
    var host: [48]u8 = undefined;
    const family = if (plan.host_libc == null) "unidentified" else c.span(plan.host_libc);
    const version = hostVersion(plan, &have) orelse "";
    const h = std.fmt.bufPrint(&host, "{s}{s}{s}", .{ family, if (version.len == 0) "" else " ", version }) catch "";
    const fits = selection.libcFits(asset, .{
        .family = if (plan.host_libc == null) .unknown else if (c.eq(plan.host_libc, "musl")) .musl else .glibc,
        .glibc = if (plan.host_glibc == 0) null else plan.host_glibc,
    });
    _ = std.fmt.bufPrintZ(buf, "{s} | host {s}{s}{s}", .{
        requirement(asset, &need) orelse "no requirement", h,
        if (plan.auto_variant) " | selected --" else "",   if (plan.auto_variant) c.span(&asset.flavor) else if (fits) "" else " | this build may not run here",
    }) catch return "";
    if (plan.auto_variant) {
        const n = c.strlen(buf);
        _ = c.snprintf(buf[n..].ptr, buf.len - n, " automatically");
    }
    return buf;
}

var origin_text: [96]u8 = undefined;
/// Where a destination came from when the user did not pass --prefix.
pub fn origin(plan: *const a.Plan) Str {
    if (plan.origin == null or c.eq(plan.origin, "prefix") or c.eq(plan.origin, "default")) return "";
    if (c.eq(plan.origin, "release")) return " (release default)";
    _ = c.snprintf(&origin_text, origin_text.len, " (from %s)", plan.origin);
    return &origin_text;
}

/// How an upgrade-enabled install treats the destination, for plans and review.
pub fn upgradeText(plan: *const a.Plan, buf: *[1024]u8) Str {
    const r: *const a.Release = plan.app.release;
    if (!plan.replaces) {
        _ = c.snprintf(buf, buf.len, "New installation. Records owned files in %s", &r.manifest);
    } else if (plan.owned == 0 and !hasManifest(plan)) {
        _ = c.snprintf(buf, buf.len, "Replaces an empty directory. Records owned files in %s", &r.manifest);
    } else {
        _ = c.snprintf(buf, buf.len, "Replaces the previous installation. Only the %u files listed in %s are replaced or removed. Other files are kept", plan.owned, &r.manifest);
    }
    return buf;
}

fn hasManifest(plan: *const a.Plan) bool {
    const r: *const a.Release = plan.app.release;
    var path: [1100]u8 = undefined;
    _ = c.snprintf(&path, path.len, "%s/%s", plan.prefix, &r.manifest);
    var st: os.Stat = undefined;
    return os.os_lstat(&path, &st);
}

pub fn publisherType(asset: *const a.Asset) Str {
    return if (c.eq(&asset.os, "windows")) "Authenticode certificate SHA-256" else "Apple Team ID";
}

extern fn ui_executable(path: Str) bool;
extern fn ui_opendir(path: Str) ?*anyopaque;
extern fn ui_readdir(dir: *anyopaque) Str;
extern fn ui_closedir(dir: *anyopaque) void;

var term: a.Terminal = undefined;
var skin: a.Skin = undefined;

export fn prompt_supported(plan: *const a.Plan) bool {
    term = terminal.terminal_detect(2);
    if (plan.app.plain or !term.interactive or term.width < 40 or term.height < 8 or
        c.isatty(0) == 0 or !terminal.ui_tty(true)) return false;
    skin = a.choose_skin(plan.app);
    return true;
}

export fn check_terminal(plan: *const a.Plan) void {
    const r: *const a.Release = plan.app.release;
    if (!r.interactive or r.questions[a.CONFIRM][0] == 0) a.die("this release was built without interactive installation");
    if (!prompt_supported(plan)) a.die("--interactive requires a supported human terminal");
}

fn heading(message: Str) void {
    a.accent(c.stderr(), term, skin.color[1]);
    const symbol: Str = if (term.unicode) skin.symbol else ">";
    _ = c.fprintf(c.stderr(), "\n%s %s\x1b[0m\n", symbol, message);
}

// Only accept an entire canonical line. An overlong or truncated answer
// must never commit an installation or opt into error reporting.
fn choice(label: Str, max: usize, default: usize) ?usize {
    const eq = std.ascii.eqlIgnoreCase;
    while (true) {
        _ = c.fprintf(c.stderr(), "  %s ", label);
        _ = c.fflush(c.stderr());
        var line: [30]u8 = undefined;
        var used: usize = 0;
        while (true) {
            const b = c.fgetc(c.stdin());
            if (b == '\n') break;
            if (b <= 0 or used == line.len) return null;
            line[used] = @intCast(b);
            used += 1;
        }
        const answer = std.mem.trimEnd(u8, line[0..used], "\r");
        if (eq(answer, "q") or eq(answer, "quit")) return null;
        if (answer.len == 0) return default;
        if (max == 0) {
            if (eq(answer, "y") or eq(answer, "yes")) return 1;
            if (eq(answer, "n") or eq(answer, "no")) return 0;
        } else if (answer.len == 1 and std.ascii.isDigit(answer[0]) and answer[0] - '0' <= max) {
            return answer[0] - '0';
        }
        _ = c.fputs("  Invalid choice. Enter q to cancel.\n", c.stderr());
    }
}

export fn report_consent(plan: *const a.Plan, category: Str) bool {
    const r: *const a.Release = plan.app.release;
    if (!r.interactive or r.questions[a.REPORT][0] == 0 or !prompt_supported(plan)) return false;
    heading(&r.questions[a.REPORT]);
    _ = c.fprintf(c.stderr(), "  Send error category '%s', version %s, OS and coarse timings to\n  " ++
        "%s? The server can see your IP address.\n", category, &r.version, &r.endpoint);
    return choice("Send [y/N]", 0, 0) == 1;
}

fn absolute(path: []const u8, windows: bool) bool {
    return std.mem.startsWith(u8, path, "/") or
        (windows and path.len > 2 and path[1] == ':' and (path[2] == '/' or path[2] == '\\'));
}

fn printable(bytes: []const u8) bool {
    for (bytes) |byte| if (byte < 32 or byte == 127) return false;
    return true;
}

// Inspect executable paths only. Running discovered programs could execute
// an untrusted wrapper even if the user declines installation.
fn discover(tool: []const u8, show: bool) bool {
    const windows = c.isWindows();
    const extension: []const u8 = if (windows) ".exe" else "";
    var paths = std.mem.splitScalar(u8, terminal.env("PATH"), if (windows) ';' else ':');
    var found: usize = 0;
    while (paths.next()) |dir| {
        if (!absolute(dir, windows) or !printable(dir)) continue;
        var buf: [1024]u8 = undefined;
        const file = std.fmt.bufPrintZ(&buf, "{s}/{s}{s}", .{ dir, tool, extension }) catch continue;
        if (!ui_executable(file.ptr)) continue;
        if (!show) return true;
        if (found == 0) heading("Already on PATH");
        _ = c.fprintf(c.stderr(), "  %s\n", file.ptr);
        found += 1;
        if (found == 8) break;
    }
    if (found != 0) _ = c.fputs("  Earlier PATH entries take precedence. Cleanup only moves selected installations.\n", c.stderr());
    return found != 0;
}

fn cancel() bool {
    _ = c.fputs("Cancelled. No changes made.\n", c.stderr());
    return false;
}

// A manager can select a different artifact. Offer instructions separately,
// never execute tools discovered through PATH or silently drop ZIP policy.
fn method(plan: *const a.Plan) bool {
    const r: *const a.Release = plan.app.release;
    if (r.questions[a.METHOD][0] == 0) return true;
    const asset: *const a.Asset = plan.app.asset;
    heading(&r.questions[a.METHOD]);
    const source: Str = if (plan.archive != null) "local ZIP" else if (std.mem.startsWith(u8, c.span(&asset.url), "https://github.com/")) "GitHub ZIP" else "HTTPS ZIP";
    _ = c.fprintf(c.stderr(), "  1  Install %s  [%s]\n", &r.name, source);
    var count: usize = 1;
    var mise: ?usize = null;
    var apt: ?usize = null;
    if (c.eq(&r.name, "Elide") and plan.archive == null and !plan.require_attestation and plan.home != null) {
        if (discover("mise", false)) {
            count += 1;
            mise = count;
            _ = c.fprintf(c.stderr(), "  %zu  Show mise instructions and exit\n", count);
        }
        if (c.isLinux() and discover("apt-get", false)) {
            count += 1;
            apt = count;
            _ = c.fprintf(c.stderr(), "  %zu  Show apt-get instructions and exit\n", count);
        }
    }
    const selected = choice("Choose [1] or q to cancel", count, 0) orelse return cancel();
    if (selected == mise) {
        _ = c.printf("mise use -g github:elide-dev/elide@%s\n", &r.version);
    } else if (selected == apt) {
        _ = c.puts("Configure the Elide repository from https://elide.help/docs/installation/packages\napt-get install elide");
    } else return true;
    _ = c.puts("The package manager controls version selection and verification. No changes made.");
    return false;
}

fn enabled(plan: *const a.Plan) bool {
    const home = c.span(plan.home);
    const r: *const a.Release = plan.app.release;
    return plan.interactive and plan.prefix != null and absolute(home, c.isWindows()) and
        printable(home) and r.questions[a.CLEANUP][0] != 0;
}

fn base(path: Str) []const u8 {
    const bytes = c.span(path);
    const separator = if (c.isWindows()) std.mem.findLastAny(u8, bytes, "/\\") else std.mem.findScalarLast(u8, bytes, '/');
    return if (separator) |i| bytes[i + 1 ..] else bytes;
}

const marker = ".install-receipt";
fn receiptText(plan: *const a.Plan, path: Str, buf: *[256]u8) ?[]const u8 {
    const release: *const a.Release = plan.app.release;
    return std.fmt.bufPrint(buf, "Receipt 1\n{s}\n{s}\n", .{ c.span(&release.name), base(path) }) catch null;
}

export fn record_install(plan: *const a.Plan, root: Str) bool {
    if (!enabled(plan)) return true;
    var buf: [1200]u8 = undefined;
    const path = std.fmt.bufPrintZ(&buf, "{s}/" ++ marker, .{c.span(root)}) catch return false;
    var data: [256]u8 = undefined;
    const receipt = receiptText(plan, plan.prefix, &data) orelse return false;
    const fd = os.os_create_exclusive(path.ptr, 0o600);
    if (fd < 0) return false;
    const written = c.write(fd, receipt.ptr, receipt.len);
    return c.close(fd) == 0 and written == receipt.len;
}

fn sameFile(lhs: os.Stat, rhs: os.Stat) bool {
    return lhs.device == rhs.device and lhs.inode == rhs.inode;
}

// Manage only a direct child of HOME created by an earlier guided install.
// Pin the parent directory and compare the opened marker with its lstat.
fn inspect(plan: *const a.Plan, path: Str) ?os.Stat {
    var data: [256]u8 = undefined;
    const expected = receiptText(plan, path, &data) orelse return null;
    const dir = os.os_open_dir(-1, path);
    if (dir < 0) return null;
    defer _ = c.close(dir);
    var parent: os.Stat = undefined;
    if (!os.os_fstat(dir, &parent) or !parent.directory or !parent.owner) return null;
    var entry: os.Stat = undefined;
    if (!os.os_lstatat(dir, marker, &entry) or !entry.regular or !entry.owner or
        entry.links != 1 or entry.size != expected.len) return null;

    const fd = os.os_open_profile(dir, marker, false, 0);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var opened: os.Stat = undefined;
    if (!os.os_fstat(fd, &opened) or !sameFile(entry, opened) or !opened.regular or
        !opened.owner or opened.links != 1 or opened.size != expected.len) return null;
    var bytes: [256]u8 = undefined;
    if (c.read(fd, &bytes, bytes.len) != expected.len or !std.mem.eql(u8, bytes[0..expected.len], expected)) return null;
    return parent;
}

fn previous(plan: *a.Plan) bool {
    if (!enabled(plan)) return true;
    const r: *const a.Release = plan.app.release;
    var buf: [40]u8 = undefined;
    const start = std.fmt.bufPrint(&buf, ".{s}-", .{c.span(&r.name)}) catch return false;
    var paths: [9][1024]u8 = undefined;
    var identities: [paths.len]os.Stat = undefined;
    var count: usize = 0;
    {
        const dir = ui_opendir(plan.home) orelse return true;
        defer ui_closedir(dir);
        while (count < paths.len) {
            const entry = ui_readdir(dir);
            if (entry == null) break;
            const name = c.span(entry);
            if (!std.mem.startsWith(u8, name, start) or !a.token(entry) or
                std.ascii.eqlIgnoreCase(name, base(plan.prefix))) continue;
            const path = std.fmt.bufPrintZ(&paths[count], "{s}/{s}", .{ c.span(plan.home), name }) catch continue;
            var st: os.Stat = undefined;
            if (!os.os_lstat(path.ptr, &st) or !st.directory) continue;
            if (inspect(plan, path.ptr)) |identity| {
                identities[count] = identity;
                count += 1;
            } else {
                _ = c.fprintf(c.stderr(), "  Leaving unmanaged directory in place: %s\n", path.ptr);
            }
        }
    }
    if (count == 0) return true;
    heading(&r.questions[a.CLEANUP]);
    for (paths[0..count], 1..) |*path, index| {
        _ = c.fprintf(c.stderr(), "  %zu  %s\n", index, path);
    }
    _ = c.fputs("  Move one directory to a private backup in your home after installation.\n", c.stderr());
    const index = choice("Archive [0 to keep all]", count, 0) orelse return false;
    if (index == 0) return true;
    const selected = c.span(&paths[index - 1]);
    @memcpy(plan.previous[0..selected.len], selected);
    plan.previous[selected.len] = 0;
    const st = inspect(plan, &plan.previous) orelse a.die("previous installation changed");
    if (!sameFile(st, identities[index - 1])) a.die("previous installation changed");
    plan.device = st.device;
    plan.inode = st.inode;
    return true;
}

fn archive(plan: *const a.Plan) !void {
    const r: *const a.Release = plan.app.release;
    const path = &plan.previous;
    const st = inspect(plan, path) orelse return error.Changed;
    if (st.device != plan.device or st.inode != plan.inode) return error.Changed;
    var backup: [1024]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&backup, "{s}/.{s}-backup-XXXXXX", .{ c.span(plan.home), c.span(&r.name) });
    if (c.mkdtemp(dir.ptr) == null) return error.CannotCreate;
    errdefer _ = c.rmdir(dir.ptr);
    var target: [1300]u8 = undefined;
    const dest = try std.fmt.bufPrintZ(&target, "{s}/{s}", .{ dir, base(path) });
    var current: os.Stat = undefined;
    if (!os.os_lstat(path, &current) or !sameFile(st, current) or !current.directory) return error.Changed;
    if (c.rename(path, dest.ptr) != 0) return error.CannotMove;
    _ = c.printf("Previous installation moved to %s\n", dest.ptr);
}

export fn archive_previous(plan: *const a.Plan) bool {
    if (plan.previous[0] == 0) return true;
    archive(plan) catch {
        _ = c.fprintf(c.stderr(), "Could not archive %s\n", &plan.previous);
        return false;
    };
    return true;
}

// The complete source and digest remain visible for review on narrow screens.
fn detail(key: Str, value: Str) void {
    const out = c.stderr();
    a.accent(out, term, skin.color[2]);
    _ = c.fprintf(out, "  %-12s\x1b[0m", key);
    if (14 + c.strlen(value) > term.width) _ = c.fputs("\n    ", out);
    _ = c.fprintf(out, "%s\n", value);
}

fn mib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1048576.0;
}

fn review(plan: *const a.Plan) void {
    const r: *const a.Release = plan.app.release;
    const asset: *const a.Asset = plan.app.asset;
    const native = a.native_asset(asset);
    var line: [512]u8 = undefined;
    heading("Review installation");
    _ = c.snprintf(&line, line.len, "%s %s  /  %s-%s %s  /  %s %s", &r.name, &r.version, &asset.os, &asset.arch, &asset.cpu, &asset.flavor, &asset.format);
    detail("Build", &line);
    if (asset.entries != 0) {
        _ = c.snprintf(&line, line.len, "%.1f MiB ZIP  /  %.1f MiB expanded  /  %u entries", mib(asset.size), mib(asset.expanded), asset.entries);
    } else {
        const format: Str = if (native) &asset.format else "ZIP";
        _ = c.snprintf(&line, line.len, "%.1f MiB %s", mib(asset.size), format);
    }
    detail("Size", &line);
    if (asset.entries != 0) detail("Contents", &asset.roots);
    if (plan.archive != null) {
        detail("Local file", plan.archive);
    } else {
        detail("Download", &asset.url);
        _ = c.snprintf(&line, line.len, "TLS 1.3  /  %s", a.transport_policy());
        detail("Network", &line);
    }
    detail("SHA-256", &asset.sha);
    detail("Installer", if (plan.app.signed_stage) "OpenPGP signature verified" else "Unsigned development build");
    if (r.attested) {
        const trust: Str = if (plan.app.signed_stage) "" else " (untrusted keys)";
        _ = c.snprintf(&line, line.len, "%s @ %s%s", &r.source, &r.commit, trust);
        detail("Provenance", &line);
    } else detail("Provenance", "No upstream proof");
    if (native) {
        detail(publisherType(asset), &asset.publisher);
        if (asset.member[0] != 0) detail("Member", &asset.member);
        detail("Handoff", nativeAction(asset));
        detail("Approval", "The graphical installer may request administrator approval.");
    } else {
        var place: [1024]u8 = undefined;
        const parents: Str = if (plan.parents) " | creates missing parents" else "";
        _ = c.snprintf(&place, place.len, "%s%s%s", plan.prefix, origin(plan), parents);
        detail("Destination", &place);
        if (r.upgrade) detail("Upgrade", upgradeText(plan, &place));
        if (libcRelease(r)) {
            var line_text: [256]u8 = undefined;
            detail("C library", libcText(plan, &line_text));
        }
        detail("Integration", &plan.integration.summary);
    }
    if (r.endpoint[0] != 0) {
        detail("Reporting", if (plan.report_success) &r.endpoint else if (plan.ask_failure) "Ask on failure only" else "Off");
    }
    if (enabled(plan)) detail("Receipt", ".install-receipt for future cleanup");
    if (plan.previous[0] != 0) detail("Archive", &plan.previous);
}

export fn questions(plan: *a.Plan) bool {
    const r: *const a.Release = plan.app.release;
    a.accent(c.stderr(), term, skin.color[0]);
    const symbol: Str = if (term.emoji) skin.emoji else if (term.unicode) skin.symbol else ">";
    _ = c.fprintf(c.stderr(), "\n%s %s %s\x1b[0m  |  q to cancel\n", symbol, &r.name, &r.version);
    if (!a.native_asset(plan.app.asset)) {
        if (r.questions[a.CLEANUP][0] != 0 and c.eq(&r.name, "Elide")) _ = discover("elide", true);
        if (!method(plan)) return false;
        var target: os.Stat = undefined;
        if (!r.upgrade and (os.os_lstat(plan.prefix, &target) or os.os_errno() != os.ENOENT)) {
            _ = c.fprintf(c.stderr(), "installer: destination must be new: %s already exists. Choose another --prefix.\n", plan.prefix);
            c.exit(1);
        }
        // An explicit --add-path or --no-path is final. A release default can be declined.
        if (r.questions[a.PATH_CHANGE][0] != 0 and !plan.path_declined and (!plan.integration.add_path or plan.path_implied)) {
            heading(&r.questions[a.PATH_CHANGE]);
            const implied = plan.path_implied;
            const selected = choice(if (implied) "[Y/n]" else "[y/N]", 0, @intFromBool(implied)) orelse return cancel();
            plan.integration.add_path = selected == 1;
        }
        if (!a.integration_plan(&plan.integration, plan.prefix, &r.name)) c.exit(1);
        if (!previous(plan)) return cancel();
    }
    review(plan);
    heading(&r.questions[a.CONFIRM]);
    return choice("[y/N]", 0, 0) == 1 or cancel();
}
