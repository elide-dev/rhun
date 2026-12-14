const std = @import("std");
const mem = std.mem;
const zip = @import("zip.zig");
const archivePath = @import("path.zig").archivePath;
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const Str = [*c]const u8;
const Atomic = std.atomic.Value(usize);

extern fn archive_lock() void;
extern fn archive_unlock() void;
extern fn archive_makedirs(Str) bool;
extern fn archive_inflate_open([*]const u8, u32) ?*anyopaque;
extern fn archive_inflate(*anyopaque, [*]u8, *u32, *u32) c_int;
extern fn archive_inflate_close(*anyopaque) void;
extern fn archive_crc(u32, [*]const u8, u32) u32;

const Entry = struct {
    path: [1024]u8,
    member: zip.Member,
};
var entries: []Entry = &.{};
var cursor = Atomic.init(0);
var completed = Atomic.init(0);
var failed = Atomic.init(0);

fn writeChunk(fd: c_int, bytes: []const u8) bool {
    var left = bytes;
    while (left.len != 0 and c.interrupted() == 0) {
        const n = c.write(fd, left.ptr, left.len);
        if (n < 0 and os.os_errno() == os.EINTR) continue;
        if (n <= 0) return false;
        left = left[@intCast(n)..];
    }
    return left.len == 0;
}
fn stream(fd: c_int, m: zip.Member) bool {
    if (!m.deflate) {
        return writeChunk(fd, m.data) and archive_crc(0, m.data.ptr, m.size) == m.crc;
    }
    const z = archive_inflate_open(m.data.ptr, @intCast(m.data.len)) orelse return false;
    defer archive_inflate_close(z);
    var buf: [65536]u8 = undefined;
    var total: u32 = 0;
    var crc: u32 = 0;
    while (c.interrupted() == 0) {
        var len: u32 = buf.len;
        var remaining: u32 = undefined;
        const status = archive_inflate(z, &buf, &len, &remaining);
        if ((status != 0 and status != 1) or len > m.size - total or !writeChunk(fd, buf[0..len])) return false;
        crc = archive_crc(crc, &buf, len);
        total += len;
        if (status == 1) return total == m.size and crc == m.crc and remaining == 0;
    }
    return false;
}
fn extract(entry: *const Entry) bool {
    // Serialize descriptor reuse on XNU. Decode and write in parallel.
    archive_lock();
    const fd = os.os_create_exclusive(&entry.path, if (entry.member.executable) 0o755 else 0o644);
    archive_unlock();
    if (fd < 0) return false;
    const ok = stream(fd, entry.member);
    archive_lock();
    defer archive_unlock();
    return c.close(fd) == 0 and ok;
}
fn worker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    while (failed.load(.monotonic) == 0 and c.interrupted() == 0) {
        const i = cursor.fetchAdd(1, .monotonic);
        if (i >= entries.len) break;
        const entry = &entries[i];
        if (entry.member.kind == .file and !extract(entry)) {
            failed.store(i + 1, .monotonic);
            break;
        }
        a.ui_update(completed.fetchAdd(1, .monotonic) + 1);
    }
    return null;
}

// Resolve a relative link entirely inside the validated inventory. Validate
// all names and targets before creating the first directory or symlink.
fn linkEntry(entry: *const Entry, root: []const u8, create: bool) bool {
    const m = entry.member;
    const data = m.data;
    if (c.isWindows() or m.deflate or data.len == 0 or data.len >= 512 or mem.findScalar(u8, data, 0) != null or archive_crc(0, data.ptr, m.size) != m.crc) return false;
    if (create) {
        var target: [512]u8 = undefined;
        @memcpy(target[0..data.len], data);
        target[data.len] = 0;
        return c.symlink(&target, &entry.path) == 0;
    }
    const name = c.span(&entry.path);
    var parent = name[0..mem.findScalarLast(u8, name, '/').?];
    var tail = data;
    while (mem.startsWith(u8, tail, "../")) {
        if (parent.len <= root.len) return false;
        parent = parent[0 .. mem.findScalarLast(u8, parent, '/') orelse return false];
        tail = tail[3..];
    }
    if (!archivePath(tail) or parent.len + tail.len + 2 > entry.path.len) return false;
    for (entries) |*candidate| {
        const path = c.span(&candidate.path);
        if (path.len == parent.len + 1 + tail.len and path[parent.len] == '/' and mem.startsWith(u8, path, parent) and mem.endsWith(u8, path, tail)) return true;
    }
    return false;
}
fn inspect(bytes: []const u8, root: []const u8, asset: *const a.Asset) bool {
    var d = zip.Directory.open(bytes) orelse return false;
    if (asset.entries != 0 and asset.entries != d.remaining) return false;
    const ptr: [*]Entry = @ptrCast(@alignCast(c.calloc(d.remaining, @sizeOf(Entry)) orelse return false));
    entries = ptr[0..d.remaining];
    const store = c.eq(&asset.format, "store");
    const names = c.span(&asset.roots);
    var seen: [512]bool = @splat(false);
    for (entries) |*e| {
        if (c.interrupted() != 0) return false;
        const m = d.next(store) orelse return false;
        e.member = m;
        if (root.len + 2 + m.name.len > e.path.len) return false;
        @memcpy(e.path[0..root.len], root);
        e.path[root.len] = '/';
        @memcpy(e.path[root.len + 1 ..][0..m.name.len], m.name);
        if (asset.entries != 0) {
            const top = mem.sliceTo(m.name, '/');
            var parts = mem.tokenizeScalar(u8, names, ',');
            while (parts.next()) |part| {
                if (mem.eql(u8, part, top)) {
                    seen[@intFromPtr(part.ptr) - @intFromPtr(names.ptr)] = true;
                    break;
                }
            } else return false;
        }
    }
    if (d.headers.len != 0 or (asset.entries != 0 and d.total != asset.expanded)) return false;
    var parts = mem.tokenizeScalar(u8, names, ',');
    while (parts.next()) |part| if (!seen[@intFromPtr(part.ptr) - @intFromPtr(names.ptr)]) return false;
    for (entries) |*e| if (e.member.kind == .link and !linkEntry(e, root, false)) return false;
    return true;
}
export fn unpack(data: [*c]u8, len: usize, destination: Str, asset: [*c]const a.Asset, list: bool) bool {
    // parallel joins all workers, even on partial thread creation failure.
    defer {
        if (entries.len != 0) c.free(entries.ptr);
        entries = &.{};
    }
    const root = c.span(destination);
    if (!inspect(data[0..len], root, asset)) return false;
    if (destination == null) {
        if (list) for (entries) |*e| {
            const kind: Str = switch (e.member.kind) {
                .dir => "dir",
                .link => "link",
                .file => "file",
            };
            _ = c.printf("%s\t%u\t%s\n", kind, e.member.size, e.path[1..].ptr);
        };
        return true;
    }
    a.ui_phase(a.EXTRACT, entries.len);
    for (entries) |*e| {
        const slash = mem.findScalarLast(u8, c.span(&e.path), '/').?;
        if (e.member.kind != .dir) e.path[slash] = 0;
        if (c.interrupted() != 0 or !archive_makedirs(&e.path)) return false;
        e.path[slash] = '/';
    }
    cursor.store(0, .monotonic);
    completed.store(0, .monotonic);
    failed.store(0, .monotonic);
    if (!a.parallel(worker, a.jobs) or c.interrupted() != 0) return false;
    const error_index = failed.load(.monotonic);
    if (error_index != 0) {
        a.ui_finish(false);
        _ = c.fprintf(c.stderr(), "Failed to extract %s\n", &entries[error_index - 1].path);
        return false;
    }
    for (entries) |*e| if (e.member.kind == .link and !linkEntry(e, root, true)) return false;
    return true;
}
