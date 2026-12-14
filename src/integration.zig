// Per-user integration is explicitly requested and planned before publishing.
// An archive cannot supply commands, registry keys or shell code.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const options = @import("options");
const Str = [*c]const u8;
const format = std.fmt.bufPrintZ;
const max_profile = 1 << 20;
const places = @import("places.zig");

fn fail(reason: Str) bool {
    _ = c.fprintf(c.stderr(), "installer: %s\n", reason);
    return false;
}

fn valid(text: []const u8, excluded: []const u8) bool {
    for (text) |ch| if (std.ascii.isControl(ch)) return false;
    return std.mem.findAny(u8, text, excluded) == null;
}

fn binPlan(o: *a.Integration, prefix: []const u8) bool {
    var cwd: [1024]u8 = undefined;
    const base = if (std.mem.startsWith(u8, prefix, "/"))
        ""
    else if (c.getcwd(&cwd, cwd.len) != null)
        c.span(&cwd)
    else
        return fail("cannot resolve working directory");
    const unsafe = "unsafe PATH entry (control character, colon or excessive length)";
    const bin = format(&o.bin, "{s}{s}{s}/bin", .{ base, if (base.len > 0) "/" else "", prefix }) catch return fail(unsafe);
    if (!valid(bin, ":")) return fail(unsafe);
    return true;
}

fn profilePlan(o: *a.Integration) bool {
    if (o.shell == null) {
        const shell = c.span(c.getenv("SHELL"));
        const start = if (std.mem.findScalarLast(u8, shell, '/')) |i| i + 1 else 0;
        o.shell = if (shell.len != 0) shell[start..].ptr else "sh";
    }
    var dir = c.span(c.getenv("HOME"));
    const file: []const u8 = if (c.eq(o.shell, "bash"))
        ".bashrc"
    else if (c.eq(o.shell, "zsh")) zsh: {
        const dot = c.span(c.getenv("ZDOTDIR"));
        if (dot.len > 0) dir = dot;
        break :zsh ".zshrc";
    } else if (c.eq(o.shell, "fish")) fish: {
        const config = c.span(c.getenv("XDG_CONFIG_HOME"));
        if (config.len == 0) break :fish ".config/fish/config.fish";
        dir = config;
        break :fish "fish/config.fish";
    } else if (c.eq(o.shell, "sh"))
        ".profile"
    else
        return fail("choose --shell bash, zsh, fish or sh");

    const invalid_dir = "a valid absolute shell configuration directory is required";
    if (dir.len == 0 or dir[0] != '/' or !valid(dir, "")) return fail(invalid_dir);
    while (dir.len > 1 and dir[dir.len - 1] == '/') dir = dir[0 .. dir.len - 1];
    o.home_len = dir.len;
    const path = format(&o.profile, "{s}/{s}", .{ dir, file }) catch return fail(invalid_dir);
    _ = format(&o.summary, "Append {s} to PATH in {s}", .{ c.span(&o.bin), path }) catch return fail("unsafe PATH entry (control character, colon or excessive length)");
    return true;
}

fn owned(info: os.Stat) bool {
    return info.owner and info.mode & 0o022 == 0;
}

fn safeFile(info: os.Stat) bool {
    return info.regular and owned(info) and info.links == 1 and info.size <= max_profile;
}

// Follow system aliases like macOS /tmp in the parent of HOME. From the
// configured directory onward, open one component at a time without following
// symlinks. A null descriptor means a missing file during read-only planning.
fn profileFd(o: *const a.Integration, apply: bool) error{Unsafe}!?c_int {
    var full = o.profile;
    full[o.home_len] = 0;
    var dir = os.os_open_dir(-1, &full);
    if (dir < 0) return error.Unsafe;
    defer _ = c.close(dir);
    var part = full[o.home_len + 1 ..];
    var info: os.Stat = undefined;
    while (true) {
        if (!os.os_fstat(dir, &info) or !owned(info)) return error.Unsafe;
        const slash = std.mem.findScalar(u8, c.span(part.ptr), '/') orelse break;
        part[slash] = 0;
        var next = os.os_open_dir(dir, part.ptr);
        if (next < 0 and os.os_errno() == os.ENOENT) {
            if (!apply) return null;
            if (os.os_mkdirat(dir, part.ptr, 0o700) != 0) return error.Unsafe;
            next = os.os_open_dir(dir, part.ptr);
        }
        if (next < 0) return error.Unsafe;
        _ = c.close(dir);
        dir = next;
        part = part[slash + 1 ..];
    }
    if (os.os_lstatat(dir, part.ptr, &info)) {
        if (!safeFile(info)) return error.Unsafe;
    } else {
        if (os.os_errno() != os.ENOENT) return error.Unsafe;
        if (!apply) return null;
    }
    const fd = os.os_open_profile(dir, part.ptr, apply, 0o600);
    if (fd < 0) return error.Unsafe;
    return fd;
}

extern fn ftruncate(c_int, i64) c_int;

fn appendProfile(o: *const a.Integration, apply: bool, fd: c_int, size: usize) bool {
    const fish = c.eq(o.shell, "fish");
    var quoted: [4 * @sizeOf(@TypeOf(o.bin)) + 2]u8 = undefined;
    var q = std.Io.Writer.fixed(&quoted);
    q.writeByte('\'') catch return false;
    for (c.span(&o.bin)) |ch| {
        if (fish and (ch == '\'' or ch == '\\'))
            q.writeByte('\\') catch return false
        else if (ch == '\'')
            q.writeAll("'\\'") catch return false;
        q.writeByte(ch) catch return false;
    }
    q.writeByte('\'') catch return false;

    // Preserve existing PATH priority, including previously installed Java.
    var buffer: [2 * quoted.len + 128]u8 = undefined;
    const args = .{ q.buffered(), q.buffered() };
    const line = if (fish)
        std.fmt.bufPrint(&buffer, "\n\ncontains -- {s} $PATH; or set -gx PATH $PATH {s} # User PATH\n", args) catch return false
    else
        std.fmt.bufPrint(&buffer, "\n\ncase \":${{PATH-}}:\" in *:{s}:*) ;; *) export PATH=\"${{PATH:+$PATH:}}\"{s} ;; esac # User PATH\n", args) catch return false;
    const raw = c.malloc(size + 1) orelse return false;
    defer c.free(raw);
    const old = @as([*]u8, @ptrCast(raw))[0..size];
    if (c.read(fd, raw, size) != size or std.mem.findScalar(u8, old, 0) != null) return false;
    if (std.mem.find(u8, old, line[1..]) != null) return true;
    if (size + line.len > max_profile) return false;
    if (!apply) return true;

    const written = c.write(fd, line.ptr, line.len);
    if (written == line.len and c.fsync(fd) == 0) return true;
    // Only roll back bytes we can account for. Do not truncate a subsequent
    // append from another process that ignored the advisory lock.
    var info: os.Stat = undefined;
    if (written > 0 and os.os_fstat(fd, &info) and info.size == size + @as(usize, @intCast(written)))
        _ = ftruncate(fd, @intCast(size));
    return false;
}

fn unsafeProfile(o: *const a.Integration) bool {
    _ = c.fprintf(c.stderr(), "installer: refusing unsafe, inaccessible, locked or oversized profile %s\n", &o.profile);
    return false;
}

fn profile(o: *const a.Integration, apply: bool) bool {
    const fd = (profileFd(o, apply) catch return unsafeProfile(o)) orelse return true;
    var info: os.Stat = undefined;
    if (os.os_lock(fd, apply) != 0 or !os.os_fstat(fd, &info) or !safeFile(info)) {
        _ = c.close(fd);
        return unsafeProfile(o);
    }
    const ok = appendProfile(o, apply, fd, info.size);
    if (c.close(fd) != 0 or !ok) return fail("could not safely update shell profile");
    if (apply) _ = c.printf("PATH configured in %s. Start a new shell.\n", &o.profile);
    return true;
}

// Prefer a link in ~/.local/bin when that directory is already on PATH, so
// the launcher works without a new shell. Open HOME, then each component
// without following symlinks, and require private, owned directories.
fn linkDir() ?c_int {
    const home = c.span(c.getenv("HOME"));
    if (home.len == 0 or home[0] != '/' or !valid(home, "")) return null;
    var buf: [1100]u8 = undefined;
    const path = format(&buf, "{s}", .{home}) catch return null;
    var dir = os.os_open_dir(-1, path.ptr);
    if (dir < 0) return null;
    var info: os.Stat = undefined;
    if (!os.os_fstat(dir, &info) or !owned(info)) {
        _ = c.close(dir);
        return null;
    }
    for ([_]Str{ ".local", "bin" }) |part| {
        const next = os.os_open_dir(dir, part);
        _ = c.close(dir);
        if (next < 0) return null;
        dir = next;
        if (!os.os_fstat(dir, &info) or !owned(info)) {
            _ = c.close(dir);
            return null;
        }
    }
    return dir;
}

const Link = enum { create, keep, replace, conflict };

fn linkState(dir: c_int, o: *const a.Integration, target: []const u8, previous: *[1024]u8) Link {
    var info: os.Stat = undefined;
    if (!os.os_lstatat(dir, &o.launcher, &info)) return if (os.os_errno() == os.ENOENT) .create else .conflict;
    const n = os.os_readlinkat(dir, &o.launcher, previous, previous.len - 1);
    if (n < 0 or info.directory or info.regular or !info.owner) return .conflict;
    previous[@intCast(n)] = 0;
    const old = previous[0..@intCast(n)];
    if (std.mem.eql(u8, old, target)) return .keep;
    // Replace only a link to the same launcher name inside some bin directory.
    var suffix: [64]u8 = undefined;
    const tail = format(&suffix, "/bin/{s}", .{c.span(&o.launcher)}) catch return .conflict;
    return if (old.len > 0 and old[0] == '/' and std.mem.endsWith(u8, old, tail)) .replace else .conflict;
}

fn linkPlan(o: *a.Integration, product: []const u8) error{Conflict}!bool {
    const launcher = format(&o.launcher, "{s}", .{product}) catch return false;
    for (launcher) |*ch| ch.* = std.ascii.toLower(ch.*);
    const home = std.mem.trimEnd(u8, c.span(c.getenv("HOME")), "/");
    var want: [1100]u8 = undefined;
    const dir_path = format(&want, "{s}/.local/bin", .{home}) catch return false;
    if (!places.onPath(c.span(c.getenv("PATH")), dir_path)) return false;
    const dir = linkDir() orelse return false;
    defer _ = c.close(dir);
    var target: [2100]u8 = undefined;
    const to = format(&target, "{s}/{s}", .{ c.span(&o.bin), launcher }) catch return false;
    var previous: [1024]u8 = undefined;
    const state = linkState(dir, o, to, &previous);
    if (state == .conflict) {
        _ = c.fprintf(c.stderr(), "installer: refusing to replace %s/%s. Remove it or pass --no-path\n", dir_path.ptr, launcher.ptr);
        return error.Conflict;
    }
    _ = format(&o.link, "{s}/{s}", .{ dir_path, launcher }) catch return false;
    _ = switch (state) {
        .create => format(&o.summary, "Link {s} to {s}", .{ c.span(&o.link), to }),
        .keep => format(&o.summary, "Keep the existing link {s} to {s}", .{ c.span(&o.link), to }),
        else => format(&o.summary, "Replace the link {s} to {s} with one to {s}", .{ c.span(&o.link), c.span(&previous), to }),
    } catch return false;
    return true;
}

fn linkApply(o: *const a.Integration) bool {
    var target: [2100]u8 = undefined;
    const to = format(&target, "{s}/{s}", .{ c.span(&o.bin), c.span(&o.launcher) }) catch return false;
    var info: os.Stat = undefined;
    if (!os.os_lstat(to.ptr, &info) or info.directory)
        return fail("PATH link requires the launcher in the package bin directory");
    const dir = linkDir() orelse return fail("~/.local/bin changed or became unsafe");
    defer _ = c.close(dir);
    var previous: [1024]u8 = undefined;
    switch (linkState(dir, o, to, &previous)) {
        .keep => {},
        .create => if (os.os_symlinkat(to.ptr, dir, &o.launcher) != 0) return fail("cannot create the PATH link"),
        .replace => {
            // Swap the link in one rename so the command never disappears.
            var temp: [64]u8 = undefined;
            const name = format(&temp, ".{s}.install-link", .{c.span(&o.launcher)}) catch return false;
            if (os.os_symlinkat(to.ptr, dir, name.ptr) != 0) return fail("cannot create the PATH link");
            if (os.os_renameat(dir, name.ptr, dir, &o.launcher) != 0) {
                _ = os.os_unlinkat(dir, name.ptr, false);
                return fail("cannot replace the PATH link");
            }
        },
        .conflict => return fail("~/.local/bin gained a conflicting launcher"),
    }
    _ = c.printf("Linked %s to %s.\n", &o.link, to.ptr);
    return true;
}

// Use Cosmopolitan's UTF-16 NT thunks. Keep all keys below HKCU and preserve
// the type and unexpanded UTF-16 text of unrelated PATH entries.
const app_paths = "Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\";
const hkcu: i64 = @as(i32, @bitCast(@as(u32, 0x80000001)));
const query_value = 1;
const set_value = 2;
const reg_sz = 1;
const reg_expand_sz = 2;
const not_found = 2;
const no_memory = 8;
const invalid_data = 13;
const already_exists = 183;
const more_data = 234;
const Wide = [*c]const u16;

extern fn GetFullPathName(Wide, u32, [*c]u16, [*c][*c]u16) u32;
extern fn RegCreateKeyEx(i64, Wide, u32, [*c]i16, u32, c_int, ?*const anyopaque, *i64, ?*u32) c_int;
extern fn RegOpenKeyEx(i64, Wide, u32, c_int, *i64) c_int;
extern fn RegQueryValueEx(i64, Wide, ?*u32, *c_int, [*c]u8, *u32) c_int;
extern fn RegSetValueEx(i64, Wide, u32, c_int, Str, u32) c_int;
extern fn RegCloseKey(i64) c_int;
extern fn towlower(u32) u32;

fn windowsPlan(o: *a.Integration, prefix: []const u8, product: []const u8) bool {
    if (o.shell != null) return fail("--shell only applies on Unix");
    if (!valid(prefix, ";%\"")) return fail("invalid character in Windows integration path");
    var buffer: [1024]u8 = undefined;
    const path = format(&buffer, "{s}\\bin", .{prefix}) catch return fail("prefix too long");
    if (path[0] == '/' and std.ascii.isAlphabetic(path[1]) and path[2] == '/') {
        path[0] = path[1];
        path[1] = ':';
    }
    const invalid = "integration requires an absolute local Windows path";
    const input = os.os_utf8to16(path.ptr, path.len, null);
    if (input == null) return fail(invalid);
    defer c.free(input);
    var native: [2048]u16 = undefined;
    const n = GetFullPathName(input, native.len, &native, null);
    if (n == 0 or n >= native.len) return fail(invalid);
    const raw = os.os_utf16to8(&native, n, null);
    if (raw == null) return fail(invalid);
    defer c.free(raw);
    const bin = c.span(raw);
    if (bin.len < 3 or !std.ascii.isAlphabetic(bin[0]) or bin[1] != ':' or bin[2] != '\\' or
        !valid(bin, ";%\"")) return fail(invalid);
    _ = format(&o.bin, "{s}", .{bin}) catch return fail(invalid);
    const launcher = format(&o.launcher, "{s}.exe", .{product}) catch return fail("product name too long");
    for (launcher) |*ch| ch.* = std.ascii.toLower(ch.*);
    _ = format(&o.summary, "{s}{s}{s}{s}{s}", .{
        if (o.add_path) "Append to HKCU\\Environment\\Path: " else "",
        if (o.add_path) bin else "",
        if (o.reg and o.add_path) " | " else "",
        if (o.reg) "Register HKCU\\" ++ app_paths else "",
        if (o.reg) launcher else "",
    }) catch return fail(invalid);
    return true;
}

fn containsPath(text: []const u16, dir: []const u16) bool {
    var parts = std.mem.splitScalar(u16, text, ';');
    while (parts.next()) |part| {
        const entry = std.mem.trimEnd(u16, part, &.{'\\'});
        if (entry.len != dir.len) continue;
        for (entry, dir) |left, right| {
            if (towlower(left) != towlower(right)) break;
        } else return true;
    }
    return false;
}

fn editKey(where: [:0]const u8, value: [:0]const u8, path: bool, apply: bool) c_int {
    const sub = os.os_utf8to16(where.ptr, where.len, null);
    if (sub == null) return no_memory;
    defer c.free(sub);
    var length: usize = 0;
    const entry = os.os_utf8to16(value.ptr, value.len, &length);
    if (entry == null) return no_memory;
    defer c.free(entry);
    const max_units = 32767;
    const storage = c.malloc(max_units * 2) orelse return no_memory;
    defer c.free(storage);
    const data = @as([*]u16, @ptrCast(@alignCast(storage)))[0..max_units];
    var key: i64 = 0;
    const opened = if (apply)
        RegCreateKeyEx(hkcu, sub, 0, null, 0, query_value | set_value, null, &key, null)
    else
        RegOpenKeyEx(hkcu, sub, 0, query_value, &key);
    if (!apply and opened == not_found) return 0;
    if (opened != 0) return opened;
    defer _ = RegCloseKey(key);
    const name: Wide = if (path) &[_:0]u16{ 'P', 'a', 't', 'h' } else &[_:0]u16{};
    var kind: c_int = 0;
    var bytes: u32 = max_units * 2;
    var used: usize = 0;
    switch (RegQueryValueEx(key, name, null, &kind, @ptrCast(data.ptr), &bytes)) {
        not_found => kind = if (path) reg_expand_sz else reg_sz,
        0 => {
            if ((kind != reg_sz and kind != reg_expand_sz) or bytes % 2 != 0 or bytes > max_units * 2) return invalid_data;
            used = bytes / 2;
            if (used > 0 and data[used - 1] == 0) used -= 1;
            if (used == max_units or std.mem.findScalar(u16, data[0..used], 0) != null) return invalid_data;
            if (path) {
                if (containsPath(data[0..used], entry[0..length])) return 0;
            } else if (used != 0) {
                return if (std.mem.eql(u16, data[0..used], entry[0..length])) 0 else already_exists;
            }
        },
        else => |err| return err,
    }
    if (used > 0 and data[used - 1] != ';') {
        data[used] = ';';
        used += 1;
    }
    const end = used + length + 1;
    if (end > max_units) return more_data;
    if (!apply) return 0;
    @memcpy(data[used..end], entry[0 .. length + 1]);
    return RegSetValueEx(key, name, 0, kind, @ptrCast(data.ptr), @intCast(end * 2));
}

fn registryValue(o: *const a.Integration, path: bool, apply: bool) bool {
    var key: [256]u8 = undefined;
    var data: [2200]u8 = undefined;
    const where = format(&key, "{s}{s}", .{
        if (path) "Environment" else app_paths, if (path) "" else c.span(&o.launcher),
    }) catch return fail("registry key too long");
    const value = format(&data, "{s}{s}{s}", .{
        c.span(&o.bin), if (path) "" else "\\", if (path) "" else c.span(&o.launcher),
    }) catch return fail("registry value too long");
    if (!path and apply) {
        var info: os.Stat = undefined;
        if (!os.os_lstat(value.ptr, &info) or !info.regular)
            return fail("--register requires the product executable in bin");
    }
    const rc = editKey(where, value, path, apply);
    if (rc != 0) {
        const action: Str = if (apply) "update" else "check";
        _ = c.fprintf(c.stderr(), "installer: cannot %s HKCU\\%s (Windows error %d)\n", action, where.ptr, rc);
    }
    return rc == 0;
}

fn registry(o: *const a.Integration, apply: bool) bool {
    if (o.reg and !registryValue(o, false, apply)) return false;
    if (o.reg and apply) _ = c.printf("Registered %s in the current user's App Paths.\n", &o.launcher);
    if (o.add_path and !registryValue(o, true, apply)) return false;
    if (o.add_path and apply) _ = c.puts("User PATH configured. Sign out and back in to refresh it.");
    return true;
}

pub export fn integration_plan(raw: [*c]a.Integration, prefix: Str, product: Str) bool {
    const o: *a.Integration = raw;
    if (o.shell != null and !o.add_path) return fail("--shell requires --add-path");
    if (!o.add_path and !o.reg) {
        _ = format(&o.summary, "No PATH or registry changes", .{}) catch return false;
        return true;
    }
    if (!options.macos and c.isWindows())
        return windowsPlan(o, c.span(prefix), c.span(product)) and registry(o, false);
    if (o.reg) return fail("--register requires Windows");
    o.link[0] = 0;
    if (!binPlan(o, c.span(prefix))) return false;
    if (o.prefer_link and o.shell == null) {
        if (linkPlan(o, c.span(product)) catch return false) return true;
    }
    return profilePlan(o) and profile(o, false);
}

pub export fn integration_apply(raw: [*c]const a.Integration) bool {
    const o: *const a.Integration = raw;
    if (!o.add_path and !o.reg) return true;
    var info: os.Stat = undefined;
    if (!os.os_lstat(&o.bin, &info) or !info.directory)
        return fail("integration requires a real bin directory in the package");
    if (!options.macos and c.isWindows()) return registry(o, true);
    if (o.link[0] != 0) return linkApply(o);
    return profile(o, true);
}
