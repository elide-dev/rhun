// Cache immutable archive bytes, never an unchecked executable tree. Hits use
// the same exact-length read, digest check and private extraction as --archive.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const Str = [*c]const u8;
extern fn mkdir(Str, c_uint) c_int;
var directory: [1024]u8 = @splat(0);
var paths: [a.MAX_ARCHIVES][1100]u8 = undefined;

fn path(buf: *[1100]u8, asset: *const a.Asset) Str {
    _ = c.snprintf(buf, buf.len, if (asset.blake3) "%s/blake3-%s" else "%s/%s", &directory, &asset.sha);
    return buf;
}

pub fn prepare(plan: *a.Plan) void {
    const root = c.span(c.getenv("RUNNER_TOOL_CACHE"));
    if (root.len == 0 or root.len > 980 or (root[0] != '/' and !(c.isWindows() and root.len > 2 and root[1] == ':' and (root[2] == '\\' or root[2] == '/'))))
        a.die("--tool-cache requires an absolute RUNNER_TOOL_CACHE directory");
    _ = c.snprintf(&directory, directory.len, "%s/rhun-archives-v1", root.ptr);
    var st: os.Stat = undefined;
    if (mkdir(&directory, 0o700) != 0 and (!os.os_lstat(&directory, &st) or !st.directory))
        a.die("cannot access runner tool cache");
    for (0..plan.component_count + 1) |i| {
        const asset: *const a.Asset = if (i == 0) plan.app.asset else plan.components[i - 1];
        const file = path(&paths[i], asset);
        if (os.os_lstat(file, &st) and st.regular and st.size == asset.size) {
            if (i == 0) plan.archive = file else plan.component_archives[i - 1] = file;
        }
    }
}

// Best effort. A failed write or cancellation must never leave a partial hit.
pub fn store(asset: *const a.Asset, bytes: []const u8) void {
    if (directory[0] == 0) return;
    var temp: [1100]u8 = undefined;
    _ = c.snprintf(&temp, temp.len, "%s/.entry-XXXXXX", &directory);
    if (c.mkdtemp(&temp) == null) return;
    defer _ = c.rmdir(&temp);
    var file: [1152]u8 = undefined;
    _ = c.snprintf(&file, file.len, "%s/data", &temp);
    const fd = os.os_create_exclusive(&file, 0o600);
    if (fd < 0) return;
    var n: usize = 0;
    while (n < bytes.len and c.interrupted() == 0) {
        const wrote = c.write(fd, bytes[n..].ptr, @min(bytes.len - n, 1 << 20));
        if (wrote < 0 and os.os_errno() == os.EINTR) continue;
        if (wrote <= 0) break;
        n += @intCast(wrote);
    }
    var target: [1100]u8 = undefined;
    if (c.close(fd) != 0 or n != bytes.len or c.rename(&file, path(&target, asset)) != 0) _ = c.unlink(&file);
}
