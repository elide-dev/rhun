//! Replace a previous installation of the same product. Only paths named in the
//! previous owned-file manifest are deleted. Everything else is moved into the
//! staged tree before one switch, atomic where the kernel supports it. Walks
//! open one component at a time and never follow a symlink.
const std = @import("std");
const mem = std.mem;
const c = @import("libc.zig");
const os = @import("os.zig");
const manifest = @import("manifest.zig");
const Str = [*c]const u8;

const Error = error{ Io, TooLong, NoMemory };

/// NUL-separated relative paths in one growable allocation.
const Paths = struct {
    buf: [*]u8 = undefined,
    cap: usize = 0,
    len: usize = 0,
    count: usize = 0,

    fn add(self: *Paths, path: []const u8) Error!void {
        if (self.len + path.len + 1 > self.cap) {
            const cap = @max(self.cap * 2, self.len + path.len + 1, 4096);
            const raw = c.realloc(if (self.cap == 0) null else self.buf, cap) orelse return error.NoMemory;
            self.buf = @ptrCast(raw);
            self.cap = cap;
        }
        @memcpy(self.buf[self.len..][0..path.len], path);
        self.buf[self.len + path.len] = 0;
        self.len += path.len + 1;
        self.count += 1;
    }
    /// Slices into the buffer, in insertion order. Valid until the next add.
    fn list(self: *const Paths) Error![][]const u8 {
        const raw = c.malloc(@max(self.count, 1) * @sizeOf([]const u8)) orelse return error.NoMemory;
        const out = @as([*][]const u8, @ptrCast(@alignCast(raw)))[0..self.count];
        var at: usize = 0;
        for (out) |*slot| {
            const end = mem.findScalarPos(u8, self.buf[0..self.len], at, 0).?;
            slot.* = self.buf[at..end];
            at = end + 1;
        }
        return out;
    }
    fn deinit(self: *Paths) void {
        if (self.cap != 0) c.free(self.buf);
        self.* = .{};
    }
};

fn freeList(list: [][]const u8) void {
    c.free(@ptrCast(list.ptr));
}

/// The previous manifest, validated and sorted.
const Owned = struct {
    text: ?*anyopaque = null,
    paths: [][]const u8 = &.{},
    fn deinit(self: *Owned) void {
        if (self.text != null) c.free(self.text);
        if (self.paths.len != 0) freeList(self.paths);
        self.* = .{};
    }
};

const Load = enum { missing, invalid, ok };

fn load(root: c_int, name: Str, owned: *Owned) Load {
    var entry: os.Stat = undefined;
    if (!os.os_lstatat(root, name, &entry)) return if (os.os_errno() == os.ENOENT) .missing else .invalid;
    if (!entry.regular or !entry.owner or entry.links != 1 or entry.size > manifest.max_bytes) return .invalid;
    const fd = os.os_open_profile(root, name, false, 0);
    if (fd < 0) return .invalid;
    defer _ = c.close(fd);
    var opened: os.Stat = undefined;
    if (!os.os_fstat(fd, &opened) or opened.device != entry.device or opened.inode != entry.inode or
        opened.size != entry.size) return .invalid;
    const size: usize = @intCast(entry.size);
    const raw = c.malloc(size + 1) orelse return .invalid;
    owned.text = raw;
    const text = @as([*]u8, @ptrCast(raw))[0..size];
    var done: usize = 0;
    while (done < size) {
        const n = c.read(fd, text[done..].ptr, size - done);
        if (n <= 0) return .invalid;
        done += @intCast(n);
    }
    var extra: [1]u8 = undefined;
    if (c.read(fd, &extra, 1) != 0 or mem.findScalar(u8, text, 0) != null) return .invalid;
    const bound = manifest.bound(text);
    const slots = c.malloc(bound * @sizeOf([]const u8)) orelse return .invalid;
    const out = @as([*][]const u8, @ptrCast(@alignCast(slots)))[0..bound];
    owned.paths = manifest.parse(text, c.span(name), out) orelse {
        c.free(slots);
        return .invalid;
    };
    return .ok;
}

fn empty(root: c_int) bool {
    const fd = os.os_open_dir(root, ".");
    if (fd < 0) return false;
    const d = os.os_dir_open(fd) orelse return false;
    defer os.os_dir_close(d);
    return os.os_dir_next(d) == null;
}

pub const State = enum { absent, empty, previous, not_directory, not_owned, invalid, foreign };

/// Classify the destination without changing it. `owned` receives the number
/// of manifest entries for a previous installation.
pub fn inspect(prefix: Str, name: Str, owned: *u32) State {
    owned.* = 0;
    var st: os.Stat = undefined;
    if (!os.os_lstat(prefix, &st)) return if (os.os_errno() == os.ENOENT) .absent else .invalid;
    if (!st.directory) return .not_directory;
    const root = os.os_open_dir(-1, prefix);
    if (root < 0) return .not_directory;
    defer _ = c.close(root);
    var info: os.Stat = undefined;
    if (!os.os_fstat(root, &info) or !info.owner) return .not_owned;
    var previous = Owned{};
    defer previous.deinit();
    return switch (load(root, name, &previous)) {
        .invalid => .invalid,
        .missing => if (empty(root)) .empty else .foreign,
        .ok => ok: {
            owned.* = @intCast(previous.paths.len);
            break :ok .previous;
        },
    };
}

const Visitor = struct {
    files: *Paths,
    dirs: ?*Paths = null,
    /// Directories with no entries at all, for carrying user-created ones.
    empties: ?*Paths = null,
};

// Collect every non-directory entry and, in post-order, every directory.
fn walk(fd: c_int, rel: *[1024]u8, n: usize, v: Visitor) Error!void {
    const d = os.os_dir_open(fd) orelse return error.Io;
    defer os.os_dir_close(d);
    var any = false;
    while (true) {
        const entry = os.os_dir_next(d);
        if (entry == null) break;
        any = true;
        const name = c.span(entry);
        const start = if (n == 0) n else n + 1;
        if (start + name.len + 1 > rel.len) return error.TooLong;
        if (n != 0) rel[n] = '/';
        @memcpy(rel[start..][0..name.len], name);
        const m = start + name.len;
        rel[m] = 0;
        var st: os.Stat = undefined;
        if (!os.os_lstatat(fd, entry, &st)) return error.Io;
        if (st.directory) {
            const sub = os.os_open_dir(fd, entry);
            if (sub < 0) return error.Io;
            try walk(sub, rel, m, v);
            if (v.dirs) |dirs| try dirs.add(rel[0..m]);
        } else try v.files.add(rel[0..m]);
    }
    if (!any and n != 0) if (v.empties) |empties| try empties.add(rel[0..n]);
}

fn collect(root: Str, v: Visitor) Error!void {
    const fd = os.os_open_dir(-1, root);
    if (fd < 0) return error.Io;
    var rel: [1024]u8 = undefined;
    try walk(fd, &rel, 0, v);
}

/// Parent directory of a relative path, opened without following symlinks.
const Parent = struct {
    fd: c_int,
    buf: [1024]u8,
    base: usize,
    fn name(self: *const Parent) Str {
        return &self.buf[self.base];
    }
    fn close(self: *const Parent) void {
        _ = c.close(self.fd);
    }
};

fn openParent(root: Str, rel: []const u8, create: bool) ?Parent {
    var p: Parent = undefined;
    if (rel.len >= p.buf.len) return null;
    @memcpy(p.buf[0..rel.len], rel);
    p.buf[rel.len] = 0;
    p.fd = os.os_open_dir(-1, root);
    if (p.fd < 0) return null;
    var start: usize = 0;
    while (mem.findScalarPos(u8, p.buf[0..rel.len], start, '/')) |slash| {
        p.buf[slash] = 0;
        const part: Str = &p.buf[start];
        var next = os.os_open_dir(p.fd, part);
        if (next < 0 and create and os.os_errno() == os.ENOENT) {
            if (os.os_mkdirat(p.fd, part, 0o700) == 0) next = os.os_open_dir(p.fd, part);
        }
        _ = c.close(p.fd);
        if (next < 0) return null;
        p.fd = next;
        start = slash + 1;
    }
    p.base = start;
    return p;
}

const Presence = enum { missing, directory, other, unsafe };

fn presence(root: Str, rel: []const u8) Presence {
    var buf: [1024]u8 = undefined;
    if (rel.len >= buf.len) return .unsafe;
    @memcpy(buf[0..rel.len], rel);
    buf[rel.len] = 0;
    var fd = os.os_open_dir(-1, root);
    if (fd < 0) return .unsafe;
    defer _ = c.close(fd);
    var start: usize = 0;
    while (true) {
        const slash = mem.findScalarPos(u8, buf[0..rel.len], start, '/');
        const end = slash orelse rel.len;
        buf[end] = 0;
        var st: os.Stat = undefined;
        if (!os.os_lstatat(fd, &buf[start], &st)) return if (os.os_errno() == os.ENOENT) .missing else .unsafe;
        if (slash == null) return if (st.directory) .directory else .other;
        if (!st.directory) return .other;
        const next = os.os_open_dir(fd, &buf[start]);
        if (next < 0) return .unsafe;
        _ = c.close(fd);
        fd = next;
        start = end + 1;
    }
}

fn move(from: Str, to: Str, rel: []const u8) bool {
    const src = openParent(from, rel, false) orelse return false;
    defer src.close();
    const dst = openParent(to, rel, true) orelse return false;
    defer dst.close();
    return os.os_renameat(src.fd, src.name(), dst.fd, dst.name()) == 0;
}

fn report(comptime format: [*:0]const u8, args: anytype) void {
    _ = @call(.auto, c.fprintf, .{ c.stderr(), format } ++ args);
}

/// Files the new tree owns, recorded by `record` for the removal count.
var shipped: [][]const u8 = &.{};
var shipped_paths = Paths{};

/// Write the new manifest into the staged tree. Every file and link the
/// archive (and a guided receipt) placed there is owned; directories are not.
pub fn record(tree: Str, name: Str) bool {
    shipped_paths.deinit();
    collect(tree, .{ .files = &shipped_paths }) catch return false;
    shipped = shipped_paths.list() catch return false;
    manifest.sort(shipped);
    if (manifest.contains(shipped, c.span(name))) {
        report("installer: the archive itself contains %s\n", .{name});
        return false;
    }
    var size: usize = 0;
    for (shipped) |path| size += path.len + 1;
    const raw = c.malloc(@max(size, 1)) orelse return false;
    defer c.free(raw);
    const text = @as([*]u8, @ptrCast(raw))[0..size];
    var at: usize = 0;
    for (shipped) |path| {
        @memcpy(text[at..][0..path.len], path);
        text[at + path.len] = '\n';
        at += path.len + 1;
    }
    const root = os.os_open_dir(-1, tree);
    if (root < 0) return false;
    defer _ = c.close(root);
    const fd = os.os_create_at(root, name, 0o644);
    if (fd < 0) return false;
    const written = if (size == 0) 0 else c.write(fd, text.ptr, size);
    const synced = c.fsync(fd) == 0;
    return c.close(fd) == 0 and synced and written == size;
}

pub const Outcome = enum { replaced, refused, failed, stranded };
pub const Summary = struct { kept: usize = 0, removed: usize = 0, leftover: usize = 0 };

fn rollback(tree: Str, prefix: Str, journal: *const Paths) bool {
    const moved = journal.list() catch return false;
    defer freeList(moved);
    var ok = true;
    var i = moved.len;
    while (i != 0) {
        i -= 1;
        if (!move(tree, prefix, moved[i])) {
            report("installer: could not return %s to the previous installation\n", .{moved[i].ptr});
            ok = false;
        }
    }
    return ok;
}

/// Move user files into `tree`, switch it with `prefix`, then delete only the
/// previous installation's owned files. `scratch` is a private directory on the
/// same filesystem. On `stranded`, files remain under `scratch` or `tree`.
pub fn replace(tree: Str, prefix: Str, scratch: Str, name: Str, summary: *Summary) Outcome {
    var owned_count: u32 = 0;
    const state = inspect(prefix, name, &owned_count);
    if (state != .previous and state != .empty) return .refused;
    var previous = Owned{};
    defer previous.deinit();
    if (state == .previous) {
        const root = os.os_open_dir(-1, prefix);
        if (root < 0) return .refused;
        defer _ = c.close(root);
        if (load(root, name, &previous) != .ok) return .refused;
    }

    // Plan every move before changing anything.
    var files = Paths{};
    defer files.deinit();
    var empties = Paths{};
    defer empties.deinit();
    collect(prefix, .{ .files = &files, .empties = &empties }) catch return .failed;
    const found = files.list() catch return .failed;
    defer freeList(found);
    var user = Paths{};
    defer user.deinit();
    for (found) |rel| {
        if (mem.eql(u8, rel, c.span(name)) or manifest.contains(previous.paths, rel)) continue;
        if (presence(tree, rel) != .missing) {
            report("installer: refusing to replace %s/%s: the previous manifest does not list it and the new release ships that path\n", .{ prefix, rel.ptr });
            return .refused;
        }
        user.add(rel) catch return .failed;
    }
    const dirs = empties.list() catch return .failed;
    defer freeList(dirs);
    for (dirs) |rel| switch (presence(tree, rel)) {
        .missing, .directory => {},
        else => {
            report("installer: refusing to replace %s/%s: the new release ships a file at that path\n", .{ prefix, rel.ptr });
            return .refused;
        },
    };

    var journal = Paths{};
    defer journal.deinit();
    const carry = user.list() catch return .failed;
    defer freeList(carry);
    for (carry) |rel| {
        if (!move(prefix, tree, rel)) {
            report("installer: cannot move %s/%s into the new installation\n", .{ prefix, rel.ptr });
            return if (rollback(tree, prefix, &journal)) .failed else .stranded;
        }
        journal.add(rel) catch return if (rollback(tree, prefix, &journal)) .failed else .stranded;
    }
    for (dirs) |rel| {
        if (presence(tree, rel) == .directory) continue;
        const parent = openParent(tree, rel, true) orelse return if (rollback(tree, prefix, &journal)) .failed else .stranded;
        defer parent.close();
        _ = os.os_mkdirat(parent.fd, parent.name(), 0o700);
    }

    var old: [1100]u8 = undefined;
    if (os.os_exchange(tree, prefix) == 0) {
        _ = c.snprintf(&old, old.len, "%s", tree);
    } else {
        _ = c.snprintf(&old, old.len, "%s/previous", scratch);
        if (c.rename(prefix, &old) != 0) return if (rollback(tree, prefix, &journal)) .failed else .stranded;
        if (c.rename(tree, prefix) != 0) {
            if (c.rename(&old, prefix) != 0) {
                report("installer: the previous installation was moved to %s and could not be restored\n", .{&old});
                return .stranded;
            }
            return if (rollback(tree, prefix, &journal)) .failed else .stranded;
        }
    }
    summary.kept = carry.len;
    for (previous.paths) |rel| {
        if (!manifest.contains(shipped, rel)) summary.removed += 1;
    }
    summary.leftover = prune(&old, name, previous.paths);
    return .replaced;
}

// Delete what the previous manifest owned from the switched-out tree. Report
// anything else, which can only appear if another process wrote there.
fn prune(old: Str, name: Str, owned: []const []const u8) usize {
    var files = Paths{};
    defer files.deinit();
    var dirs = Paths{};
    defer dirs.deinit();
    collect(old, .{ .files = &files, .dirs = &dirs }) catch return 1;
    var leftover: usize = 0;
    const list = files.list() catch return 1;
    defer freeList(list);
    for (list) |rel| {
        if (!mem.eql(u8, rel, c.span(name)) and !manifest.contains(owned, rel)) {
            leftover += 1;
            continue;
        }
        const p = openParent(old, rel, false) orelse {
            leftover += 1;
            continue;
        };
        defer p.close();
        if (os.os_unlinkat(p.fd, p.name(), false) != 0) leftover += 1;
    }
    const order = dirs.list() catch return leftover + 1;
    defer freeList(order);
    for (order) |rel| {
        const p = openParent(old, rel, false) orelse continue;
        defer p.close();
        _ = os.os_unlinkat(p.fd, p.name(), true);
    }
    if (leftover == 0) _ = c.rmdir(old);
    return leftover;
}
