// Per-user integration is requested by a descriptor or flag and planned before publishing.
// An archive cannot supply commands, registry keys or shell code.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const options = @import("options");
const Str = [*c]const u8;
const format = std.fmt.bufPrintZ;
const max_profile = 1 << 20;

fn fail(reason: Str) bool {
    _ = c.fprintf(c.stderr(), "installer: %s\n", reason);
    return false;
}

fn valid(text: []const u8, excluded: []const u8) bool {
    for (text) |ch| if (std.ascii.isControl(ch)) return false;
    return std.mem.findAny(u8, text, excluded) == null;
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
    _ = format(&o.profile, "{s}/{s}", .{ dir, file }) catch return fail(invalid_dir);
    return true;
}

fn onPath(bin: []const u8) bool {
    var dirs = std.mem.splitScalar(u8, c.span(c.getenv("PATH")), ':');
    while (dirs.next()) |dir| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, dir, "/"), bin)) return true;
    }
    return false;
}

const user_bin = ".local/bin";

fn unixPlan(o: *a.Integration, prefix: []const u8) bool {
    var cwd: [1024]u8 = undefined;
    const base = if (std.mem.startsWith(u8, prefix, "/"))
        ""
    else if (c.getcwd(&cwd, cwd.len) != null)
        c.span(&cwd)
    else
        return fail("cannot resolve working directory");
    const unsafe = "unsafe PATH entry (control character, colon or excessive length)";
    const installed = format(&o.bin, "{s}{s}{s}/bin", .{ base, if (base.len > 0) "/" else "", prefix }) catch return fail(unsafe);
    if (!valid(installed, ":")) return fail(unsafe);
    const command = c.span(o.command);
    if (command.len != 0) {
        const dir = std.mem.trimEnd(u8, c.span(c.getenv("HOME")), "/");
        if (dir.len == 0 or dir[0] != '/' or !valid(dir, ":")) return fail("a valid absolute HOME is required for the user launcher");
        const target = format(&o.target, "{s}/{s}", .{ installed, command }) catch return fail(unsafe);
        const bin = format(&o.bin, "{s}/" ++ user_bin, .{dir}) catch return fail(unsafe);
        const direct = !needsLink(o);
        if (!direct and !userLink(o, false)) return false;
        if (onPath(bin)) {
            _ = if (direct)
                format(&o.summary, "{s} already on PATH", .{bin}) catch return fail(unsafe)
            else
                format(&o.summary, "Link {s}/{s} to {s} (already on PATH)", .{ bin, command, target }) catch return fail(unsafe);
            return true;
        }
    }
    if (!profilePlan(o)) return false;
    const bin = c.span(&o.bin);
    _ = if (needsLink(o))
        format(&o.summary, "Link {s}/{s} to {s} and append {s} to PATH in {s}", .{ bin, command, c.span(&o.target), bin, c.span(&o.profile) }) catch return fail(unsafe)
    else
        format(&o.summary, "Append {s} to PATH in {s}", .{ bin, c.span(&o.profile) }) catch return fail(unsafe);
    return profile(o, false);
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
fn checkedDir(root: Str, relative: []const u8, apply: bool) error{Unsafe}!?c_int {
    var dir = os.os_open_dir(-1, root);
    if (dir < 0) return error.Unsafe;
    errdefer _ = c.close(dir);
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    var info: os.Stat = undefined;
    while (true) {
        if (!os.os_fstat(dir, &info) or !owned(info)) return error.Unsafe;
        const name = parts.next() orelse return dir;
        var buf: [32]u8 = undefined;
        const part = format(&buf, "{s}", .{name}) catch return error.Unsafe;
        var next = os.os_open_dir(dir, part.ptr);
        if (next < 0 and os.os_errno() == os.ENOENT) {
            if (!apply) {
                _ = c.close(dir);
                return null;
            }
            if (os.os_mkdirat(dir, part.ptr, 0o700) != 0) return error.Unsafe;
            next = os.os_open_dir(dir, part.ptr);
        }
        if (next < 0) return error.Unsafe;
        _ = c.close(dir);
        dir = next;
    }
}

extern fn readlinkat(c_int, Str, [*]u8, usize) isize;
extern fn symlinkat(Str, c_int, Str) c_int;

fn needsLink(o: *const a.Integration) bool {
    const target = c.span(&o.target);
    const slash = std.mem.findScalarLast(u8, target, '/') orelse return false;
    return !std.mem.eql(u8, c.span(&o.bin), target[0..slash]);
}

// Recheck the parent and leaf on apply. An exact symlink is reusable on
// upgrades. Never unlink a different launcher, even a dangling symlink.
fn userLink(o: *const a.Integration, apply: bool) bool {
    var root = o.bin;
    root[c.strlen(&o.bin) - 1 - user_bin.len] = 0;
    const dir = (checkedDir(&root, user_bin, apply) catch return fail("unsafe user bin directory (use --no-path to skip)")) orelse return true;
    defer _ = c.close(dir);
    var current: [2176]u8 = undefined;
    const n = readlinkat(dir, o.command, &current, current.len);
    if (n >= 0) {
        if (std.mem.eql(u8, current[0..@intCast(n)], c.span(&o.target))) return true;
    } else if (os.os_errno() == os.ENOENT) {
        if (!apply or symlinkat(&o.target, dir, o.command) == 0) return true;
    }
    _ = c.fprintf(c.stderr(), "installer: cannot safely link %s/%s (use --no-path to skip)\n", &o.bin, o.command);
    return false;
}

pub fn validateLauncher(o: *const a.Integration, root: Str) bool {
    if (o.target[0] == 0) return true;
    var buf: [1200]u8 = undefined;
    const path = format(&buf, "{s}/bin", .{c.span(root)}) catch return false;
    const dir = os.os_open_dir(-1, path.ptr);
    if (dir < 0) return false;
    defer _ = c.close(dir);
    var info: os.Stat = undefined;
    return os.os_lstatat(dir, o.command, &info) and info.regular and info.mode & 0o100 != 0;
}

fn profileFd(o: *const a.Integration, apply: bool) error{Unsafe}!?c_int {
    var full = o.profile;
    full[o.home_len] = 0;
    const rel = c.span(full[o.home_len + 1 ..].ptr);
    const start = if (std.mem.findScalarLast(u8, rel, '/')) |i| i + 1 else 0;
    const dir = (try checkedDir(&full, rel[0..start], apply)) orelse return null;
    defer _ = c.close(dir);
    const part = rel[start..];
    var info: os.Stat = undefined;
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
    return unixPlan(o, c.span(prefix));
}

pub export fn integration_apply(raw: [*c]const a.Integration) bool {
    const o: *const a.Integration = raw;
    if (!o.add_path and !o.reg) return true;
    var info: os.Stat = undefined;
    if (o.target[0] != 0) {
        if (!os.os_lstat(&o.target, &info) or !info.regular or info.mode & 0o100 == 0)
            return fail("integration requires an executable launcher");
        if (needsLink(o) and !userLink(o, true)) return false;
        _ = c.printf("Launcher available at %s/%s.\n", &o.bin, o.command);
        return o.profile[0] == 0 or profile(o, true);
    }
    if (!os.os_lstat(&o.bin, &info) or !info.directory)
        return fail("integration requires a real bin directory in the package");
    if (!options.macos and c.isWindows()) return registry(o, true);
    return profile(o, true);
}
