// The signed stage supplies both adapters. No downloaded shell command,
// interpreter options, startup hooks, or third-party module directories.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const options = @import("options");
const Str = [*c]const u8;
const Env = [*]const [*c]u8;
const Argv = [*]const Str;

extern const mac_adapter: u8;
extern const win_adapter: u8;
extern fn os_spawn(*c_int, Argv, Env) c_int;
extern fn os_nt_spawn(Argv, Env, [*c]const u16) i64;
extern fn GetSystemDirectory([*c]u16, u32) u32;
extern fn GetWindowsDirectory([*c]u16, u32) u32;
extern fn EncodeBase64(*const anyopaque, usize, ?*usize) [*c]u8;
extern fn WaitForSingleObject(i64, u32) u32;
extern fn GetExitCodeProcess(i64, *u32) i32;
extern fn CloseHandle(i64) i32;

const AllocationError = error{OutOfMemory};
fn join(parts: []const []const u8) AllocationError![:0]u8 {
    var total: usize = 1;
    for (parts) |part| total = std.math.add(usize, total, part.len) catch return error.OutOfMemory;
    const raw = c.malloc(total) orelse return error.OutOfMemory;
    const bytes: [*]u8 = @ptrCast(raw);
    var pos: usize = 0;
    for (parts) |part| {
        @memcpy(bytes[pos..][0..part.len], part);
        pos += part.len;
    }
    bytes[pos] = 0;
    return bytes[0..pos :0];
}

const Environment = struct {
    vars: [32][*c]u8 = .{null} ** 32,
    len: usize = 0,

    fn add(self: *Environment, parts: []const []const u8) AllocationError!void {
        if (self.len == self.vars.len - 1) return error.OutOfMemory;
        self.vars[self.len] = (try join(parts)).ptr;
        self.len += 1;
    }

    fn inherit(self: *Environment, names: []const [:0]const u8) AllocationError!void {
        for (names) |name| {
            const value = c.getenv(name.ptr);
            if (value != null) try self.add(&.{ name, "=", c.span(value) });
        }
    }

    fn deinit(self: *Environment) void {
        for (self.vars[0..self.len]) |entry| c.free(entry);
    }
};

fn mac(asset: *const a.Asset, path: Str, mode: Str) AllocationError!c_int {
    const argv = [_]Str{
        "/bin/sh", "-c",          &mac_adapter,     "installer",
        path,      &asset.format, &asset.publisher, &asset.member,
        mode,      &asset.sha,    null,
    };
    var env = Environment{};
    defer env.deinit();
    try env.add(&.{"PATH=/usr/bin:/bin:/usr/sbin:/sbin"});
    try env.add(&.{"LC_ALL=C"});
    try env.inherit(&.{ "HOME", "USER", "LOGNAME", "TMPDIR" });
    if (c.interrupted() != 0) return 3;
    _ = c.fflush(null);
    var pid: c_int = undefined;
    if (os_spawn(&pid, &argv, &env.vars) != 0) return -1;
    // Never remove a payload under a running installer. Forward cancellation
    // while verifying. Once a GUI owns the transaction it must finish or
    // cancel through its own UI. Never force a detach.
    var sent = false;
    while (true) {
        var code: c_int = undefined;
        var sig: c_int = undefined;
        const done = os.os_wait(pid, true, &code, &sig);
        if (done == pid) return code;
        if (done < 0 and os.os_errno() != os.EINTR) return -1;
        if (c.interrupted() != 0 and !sent) {
            _ = os.kill(pid, os.signals().term);
            sent = true;
        }
        _ = c.usleep(50_000);
    }
}

// PowerShell runs in its own console process group to preserve the payload
// lock through Ctrl-C. It checks the cancellation marker before either launch.
fn runWindows(argv: Argv, env: Env, cancel: Str, cwd: [*c]const u16) c_int {
    const timeout = 0x102; // WAIT_TIMEOUT
    if (c.interrupted() != 0) return 3;
    _ = c.fflush(null);
    const process = os_nt_spawn(argv, env, cwd);
    if (process == -1) return -1;
    defer _ = CloseHandle(process);
    var sent = false;
    while (true) {
        switch (WaitForSingleObject(process, 50)) {
            0 => break,
            timeout => {},
            else => return -1,
        }
        if (c.interrupted() != 0 and !sent) {
            const fd = os.os_create_exclusive(cancel, 0o600);
            if (fd >= 0) {
                _ = c.close(fd);
                sent = true;
            }
        }
    }
    var code: u32 = undefined;
    if (GetExitCodeProcess(process, &code) == 0 or code > 5) return -1;
    return @intCast(code);
}

fn windows(asset: *const a.Asset, path: []u8, mode: Str) AllocationError!c_int {
    var system: [512]u16 = undefined;
    var windows_dir: [512]u16 = undefined;
    const n = GetSystemDirectory(&system, system.len);
    const m = GetWindowsDirectory(&windows_dir, windows_dir.len);
    if (n == 0 or n >= system.len or m == 0 or m >= windows_dir.len) return -1;
    const sys = os.os_utf16to8(&system, n, null);
    if (sys == null) return -1;
    defer c.free(sys);
    const win = os.os_utf16to8(&windows_dir, m, null);
    if (win == null) return -1;
    defer c.free(win);
    // Cosmopolitan copies SYSTEMROOT from the process environment too.
    if (c.setenv("SYSTEMROOT", win, 1) != 0) return -1;
    if (path.len >= 3 and path[0] == '/' and std.ascii.isAlphabetic(path[1]) and path[2] == '/') {
        path[0] = path[1];
        path[1] = ':';
    }
    std.mem.replaceScalar(u8, path, '/', '\\');

    const dir = c.span(sys);
    const root = c.span(win);
    const shell = try join(&.{ dir, "\\WindowsPowerShell\\v1.0" });
    defer c.free(shell.ptr);
    const exe = try join(&.{ shell, "\\powershell.exe" });
    defer c.free(exe.ptr);
    const cancel = try join(&.{ path, ".cancel" });
    defer c.free(cancel.ptr);
    var units: usize = 0;
    const script = os.os_utf8to16(&win_adapter, c.strlen(&win_adapter), &units);
    if (script == null) return -1;
    defer c.free(script);
    if (units == 0 or units > 11000) return -1;
    const command = EncodeBase64(script, 2 * units, null);
    if (command == null) return -1;
    defer c.free(command);
    const argv = [_]Str{
        exe.ptr, "-NoLogo",         "-NoProfile", "-NonInteractive", "-OutputFormat",
        "Text",  "-EncodedCommand", command,      null,
    };
    var env = Environment{};
    defer env.deinit();
    try env.add(&.{ "RHUN_NATIVE_PATH=", path });
    try env.add(&.{ "RHUN_NATIVE_FORMAT=", c.span(&asset.format) });
    try env.add(&.{ "RHUN_NATIVE_PUBLISHER=", c.span(&asset.publisher) });
    try env.add(&.{ "RHUN_NATIVE_SHA256=", c.span(&asset.sha) });
    try env.add(&.{ "RHUN_NATIVE_MODE=", c.span(mode) });
    try env.add(&.{ "WINDIR=", root });
    try env.add(&.{ "PATH=", dir, ";", root, ";", shell });
    try env.add(&.{ "PSModulePath=", shell, "\\Modules" });
    try env.add(&.{ "ComSpec=", dir, "\\cmd.exe" });
    try env.inherit(&.{
        "TEMP",         "TMP",          "USERPROFILE",            "USERNAME",          "USERDOMAIN",   "APPDATA",
        "LOCALAPPDATA", "PROGRAMDATA",  "PROGRAMFILES",           "PROGRAMFILES(X86)", "PROGRAMW6432", "SYSTEMDRIVE",
        "PUBLIC",       "COMPUTERNAME", "PROCESSOR_ARCHITECTURE",
    });
    return runWindows(&argv, &env.vars, cancel.ptr, &system);
}

pub export fn native_run(asset: [*c]a.Asset, path: [*c]u8, verify_only: bool) c_int {
    const mode: Str = if (verify_only) "verify" else "launch";
    if (!options.macos and c.isAmd64() and c.isWindows())
        return windows(asset, std.mem.span(path), mode) catch -1;
    if (!c.isXnu() or c.chdir("/") != 0) return -1;
    return mac(asset, path, mode) catch -1;
}
