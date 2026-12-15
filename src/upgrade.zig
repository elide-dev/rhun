//! Publish complete, privately staged trees. Never enumerate or recursively
//! remove the destination. Only names from the previous manifest may move.
const a = @import("abi.zig");
const components = @import("components.zig");
const std = @import("std");
const mem = std.mem;
const c = @import("libc.zig");
const os = @import("os.zig");
const ui_finish = @import("abi.zig").ui_finish;
const archivePath = @import("path.zig").archivePath;
const Str = [*c]const u8;

extern fn ui_opendir(Str) ?*anyopaque;
extern fn ui_next_entry(*anyopaque, *Str) c_int;
extern fn ui_closedir(*anyopaque) void;
extern fn linkat(c_int, Str, c_int, Str, c_int) c_int;
extern fn renameat(c_int, Str, c_int, Str) c_int;
extern fn unlinkat(c_int, Str, c_int) c_int;
extern fn os_rmdir_at(c_int, Str) c_int;
extern fn mkdir(Str, c_uint) c_int;

pub var keep_backup = false;
const max_entries = 100_000;
const Entry = struct {
    prev: ?*Entry,
    next: ?*Entry,
    directory: bool,
    changed: bool,
    path: [513]u8,
};

// A colon cannot occur in an archive path.
const marker = ":component ";

pub const Saved = struct {
    names: [a.MAX_COMPONENTS][32]u8 = @splat(@splat(0)),
    count: usize = 0,

    fn add(self: *Saved, name: []const u8) !void {
        if (!components.validName(name) or self.count == self.names.len) return error.InvalidInventory;
        for (self.names[0..self.count]) |*prior| if (mem.eql(u8, mem.sliceTo(prior, 0), name)) return error.InvalidInventory;
        @memcpy(self.names[self.count][0..name.len], name);
        self.count += 1;
    }

    pub fn load(self: *Saved, prefix: Str, manifest: Str) !void {
        var info: os.Stat = undefined;
        if (!os.os_lstat(prefix, &info)) {
            if (os.os_errno() == os.ENOENT) return;
            return error.UnsafeDestination;
        }
        if (!info.directory or !trusted(info)) return error.UnsafeDestination;
        const dest = os.os_open_dir(-1, prefix);
        if (dest < 0) return error.UnsafeDestination;
        defer _ = c.close(dest);
        var inventory = Inventory{};
        defer inventory.deinit();
        try inventory.read(dest, manifest, self, false);
    }
};

// Parent directories precede their children, so reverse order is suitable
// for unwinding a partial publish, including newly created directories.
const Inventory = struct {
    first: ?*Entry = null,
    last: ?*Entry = null,
    count: usize = 0,

    fn deinit(self: *Inventory) void {
        while (self.first) |entry| {
            self.first = entry.next;
            c.free(entry);
        }
    }

    fn add(self: *Inventory, path: []const u8, directory: bool) !void {
        if (path.len > 512 or !archivePath(path) or self.count == max_entries) return error.InvalidInventory;
        const entry: *Entry = @ptrCast(@alignCast(c.calloc(1, @sizeOf(Entry)) orelse return error.OutOfMemory));
        @memcpy(entry.path[0..path.len], path);
        entry.directory = directory;
        entry.prev = self.last;
        if (self.last) |last| last.next = entry else self.first = entry;
        self.last = entry;
        self.count += 1;
    }

    fn scan(self: *Inventory, root: Str) !void {
        try self.children(root, "");
        var it = self.first;
        while (it) |e| : (it = e.next) {
            if (e.directory) try self.children(root, c.span(&e.path));
        }
    }

    // Only used inside the private staging area, before publishing anything.
    fn children(self: *Inventory, root: Str, sub: []const u8) !void {
        var buf: [1800]u8 = undefined;
        const path = try std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ c.span(root), sub });
        const dir = ui_opendir(path.ptr) orelse return error.ReadDirectory;
        defer ui_closedir(dir);
        while (true) {
            var name: Str = undefined;
            switch (ui_next_entry(dir, &name)) {
                0 => return,
                1 => {},
                else => return error.ReadDirectory,
            }
            if (c.eq(name, ".") or c.eq(name, "..")) continue;
            var file: [1800]u8 = undefined;
            const full = try std.fmt.bufPrintZ(&file, "{s}{s}{s}", .{ path, if (sub.len == 0) "" else "/", c.span(name) });
            var info: os.Stat = undefined;
            if (!os.os_lstat(full.ptr, &info)) return error.ReadDirectory;
            try self.add(full[c.strlen(root) + 1 ..], info.directory);
        }
    }

    fn write(self: *Inventory, root: Str, name: Str, plan: *const a.Plan) !void {
        var buf: [1800]u8 = undefined;
        const path = try std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ c.span(root), c.span(name) });
        const fd = os.os_create_exclusive(path.ptr, 0o600);
        if (fd < 0) return error.ManifestConflict;
        {
            errdefer _ = c.close(fd);
            for (plan.components[0..plan.component_count]) |asset| {
                const component = c.span(asset[0].component[0..].ptr);
                if (c.write(fd, marker.ptr, marker.len) != marker.len or c.write(fd, component.ptr, component.len) != component.len or
                    c.write(fd, "\n", 1) != 1) return error.WriteManifest;
            }
            var it = self.first;
            while (it) |e| : (it = e.next) {
                const rel = c.span(&e.path);
                if (std.ascii.eqlIgnoreCase(mem.sliceTo(rel, '/'), c.span(name))) return error.ManifestConflict;
                if (!e.directory and (c.write(fd, rel.ptr, rel.len) != rel.len or c.write(fd, "\n", 1) != 1)) return error.WriteManifest;
            }
        }
        if (c.close(fd) != 0) return error.WriteManifest;
        try self.add(c.span(name), false); // Publish the manifest last.
    }

    fn read(self: *Inventory, dest: c_int, name: Str, saved: *Saved, collect_paths: bool) !void {
        var info: os.Stat = undefined;
        if (!os.os_lstatat(dest, name, &info)) {
            if (os.os_errno() == os.ENOENT) return;
            return error.ReadManifest;
        }
        if (!info.regular or info.links != 1 or !trusted(info) or info.size > max_entries * 514) return error.UnsafeManifest;
        const fd = os.os_open_profile(dest, name, false, 0);
        if (fd < 0) return error.ReadManifest;
        defer _ = c.close(fd);
        var file: os.Stat = undefined;
        if (!os.os_fstat(fd, &file) or !sameFile(file, info) or file.links != 1 or
            file.size != info.size or !file.regular or !trusted(file)) return error.UnsafeManifest;
        const data: [*]u8 = @ptrCast(c.malloc(info.size + 1) orelse return error.OutOfMemory);
        defer c.free(data);
        var pos: usize = 0;
        while (pos < info.size) {
            const n = c.read(fd, data + pos, info.size - pos);
            if (n <= 0) return error.ReadManifest;
            pos += @intCast(n);
        }
        var lines = mem.tokenizeScalar(u8, data[0..pos], '\n');
        while (lines.next()) |line| {
            const rel = mem.trimEnd(u8, line, "\r");
            if (std.ascii.eqlIgnoreCase(mem.sliceTo(rel, '/'), c.span(name))) return error.UnsafeManifest;
            if (mem.startsWith(u8, rel, marker)) {
                try saved.add(rel[marker.len..]);
                continue;
            }
            if (collect_paths) try self.add(rel, false);
        }
        if (collect_paths) try self.add(c.span(name), false);
    }
};

fn trusted(st: os.Stat) bool {
    return c.isWindows() or (st.owner and st.mode & 0o022 == 0);
}

fn sameFile(left: os.Stat, b: os.Stat) bool {
    return left.device == b.device and left.inode == b.inode;
}

// Resolve one component at a time with O_NOFOLLOW. Only a single basename
// is ever passed to an operation that changes the live destination.
const Parent = struct {
    fd: c_int,
    owned: bool,
    leaf: Str,

    fn close(self: Parent) void {
        if (self.owned) _ = c.close(self.fd);
    }

    fn open(root: c_int, path: [*c]u8, create: bool) !?Parent {
        var p = Parent{ .fd = root, .owned = false, .leaf = path };
        errdefer p.close();
        var slash = c.strchr(p.leaf, '/');
        while (slash != null) : (slash = c.strchr(p.leaf, '/')) {
            slash[0] = 0;
            defer slash[0] = '/';
            var st: os.Stat = undefined;
            if (!os.os_lstatat(p.fd, p.leaf, &st)) {
                if (os.os_errno() != os.ENOENT) return error.UnsafeParent;
                if (!create) {
                    p.close();
                    return null;
                }
                if (os.os_mkdirat(p.fd, p.leaf, 0o700) != 0 or !os.os_lstatat(p.fd, p.leaf, &st)) return error.CreateDirectory;
            }
            if (!st.directory or !trusted(st)) return error.UnsafeParent;
            const child = os.os_open_dir(p.fd, p.leaf);
            if (child < 0) return error.UnsafeParent;
            p.close();
            p = .{ .fd = child, .owned = true, .leaf = slash + 1 };
            var opened: os.Stat = undefined;
            if (!os.os_fstat(child, &opened) or !sameFile(opened, st) or !trusted(opened)) return error.UnsafeParent;
        }
        return p;
    }
};

// Hard links provide no-replace publication on the destination filesystem.
// With flags=0 linkat copies a symlink itself, never its target.
fn merge(tree: *Inventory, src: c_int, dest: c_int, component: bool) !void {
    var it = tree.first;
    while (it) |e| : (it = e.next) {
        const p = try Parent.open(dest, &e.path, false) orelse return error.MissingDirectory;
        defer p.close();
        if (e.directory) {
            var st: os.Stat = undefined;
            if (os.os_lstatat(p.fd, p.leaf, &st)) {
                if (!st.directory or !trusted(st)) return error.UnsafeParent;
                continue;
            }
            if (os.os_errno() != os.ENOENT or os.os_mkdirat(p.fd, p.leaf, 0o700) != 0) return error.CreateDirectory;
        } else if (component) {
            // A component may ship a replacement executable or library.
            // Both roots are private and all parents are pinned directories.
            var before: os.Stat = undefined;
            var after: os.Stat = undefined;
            if (os.os_lstatat(p.fd, p.leaf, &before)) {
                if (!before.regular or !os.os_lstatat(src, &e.path, &after) or !after.regular) return error.FileConflict;
            } else if (os.os_errno() != os.ENOENT) return error.FileConflict;
            if (renameat(src, &e.path, p.fd, p.leaf) != 0) return error.FileConflict;
        } else if (linkat(src, &e.path, p.fd, p.leaf, 0) != 0) {
            var existing: os.Stat = undefined;
            if (!os.os_lstatat(p.fd, p.leaf, &existing)) return error.LinkFailed;
            ui_finish(false);
            _ = c.fprintf(c.stderr(), "Refusing to replace unowned path %s\n", &e.path);
            return error.FileConflict;
        }
        e.changed = true;
    }
}

fn stash(old: *Inventory, dest: c_int, backup: c_int) !void {
    var it = old.first;
    while (it) |e| : (it = e.next) {
        const p = try Parent.open(dest, &e.path, false) orelse continue;
        defer p.close();
        var st: os.Stat = undefined;
        if (!os.os_lstatat(p.fd, p.leaf, &st)) {
            if (os.os_errno() == os.ENOENT) continue;
            return error.UnsafeEntry;
        }
        if (c.isWindows()) {
            // Windows archives never contain symlinks. O_NOFOLLOW rejects
            // even reparse tags that stat represents as regular files.
            if (!st.regular) return error.UnsafeEntry;
            const check = os.os_open_profile(p.fd, p.leaf, false, 0);
            if (check < 0) return error.UnsafeEntry;
            _ = c.close(check);
        } else if (!st.regular and st.mode & 0o170000 != 0o120000) return error.UnsafeEntry;
        const target = (try Parent.open(backup, &e.path, true)).?;
        defer target.close();
        if (linkat(p.fd, p.leaf, target.fd, target.leaf, 0) != 0 or unlinkat(p.fd, p.leaf, 0) != 0) return error.BackupFailed;
        e.changed = true;
    }
}

fn undo(tree: *Inventory, dest: c_int, src: c_int, restore: bool) bool {
    var ok = true;
    var it = tree.last;
    while (it) |e| : (it = e.prev) {
        if (!e.changed) continue;
        const p = (Parent.open(dest, &e.path, false) catch null) orelse {
            ok = false;
            continue;
        };
        defer p.close();
        if (restore) {
            if (linkat(src, &e.path, p.fd, p.leaf, 0) != 0) ok = false;
        } else if (e.directory) {
            if (os_rmdir_at(p.fd, p.leaf) != 0) ok = false;
        } else {
            // Never unlink an entry replaced by someone else during rollback.
            var staged: os.Stat = undefined;
            var live: os.Stat = undefined;
            if (!os.os_lstatat(src, &e.path, &staged) or !os.os_lstatat(p.fd, p.leaf, &live) or
                !sameFile(staged, live) or unlinkat(p.fd, p.leaf, 0) != 0) ok = false;
        }
    }
    return ok;
}

fn commit(root: Str, prefix: Str, manifest: Str, plan: *const a.Plan, expected: *const Saved) !void {
    if (!archivePath(c.span(manifest)) or c.strchr(manifest, '/') != null) return error.UnsafeManifest;
    const dest_name = c.span(prefix);
    if (dest_name.len == 0 or mem.findScalar(u8, "/\\", dest_name[dest_name.len - 1]) != null) return error.UnsafeDestination;
    var tree = Inventory{};
    defer tree.deinit();
    try tree.scan(root);
    try tree.write(root, manifest, plan);
    var st: os.Stat = undefined;
    if (!os.os_lstat(prefix, &st)) {
        if (os.os_errno() != os.ENOENT or c.rename(root, prefix) != 0) return error.PublishFailed;
        return;
    }
    if (!st.directory or !trusted(st)) return error.UnsafeDestination;
    const dest = os.os_open_dir(-1, prefix);
    if (dest < 0) return error.UnsafeDestination;
    defer _ = c.close(dest);
    if (!c.isWindows() and os.os_lock(dest, true) != 0) return error.Busy;
    var pinned: os.Stat = undefined;
    if (!os.os_fstat(dest, &pinned) or !sameFile(pinned, st) or !trusted(pinned)) return error.UnsafeDestination;

    var old = Inventory{};
    defer old.deinit();
    var actual = Saved{};
    try old.read(dest, manifest, &actual, true);
    if (!mem.eql(u8, mem.asBytes(&actual.names), mem.asBytes(&expected.names))) return error.ComponentsChanged;
    const src = os.os_open_dir(-1, root);
    if (src < 0) return error.ReadDirectory;
    defer _ = c.close(src);
    var buf: [1200]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "{s}/../previous", .{c.span(root)});
    if (mkdir(path.ptr, 0o700) != 0) return error.BackupFailed;
    const backup = os.os_open_dir(-1, path.ptr);
    if (backup < 0) return error.BackupFailed;
    defer _ = c.close(backup);
    errdefer {
        const clean = undo(&tree, dest, src, false);
        if (!undo(&old, dest, backup, true) or !clean) {
            keep_backup = true;
            ui_finish(false);
            _ = c.fprintf(c.stderr(), "Rollback incomplete. Previous files kept in %s\n", path.ptr);
        }
    }
    try stash(&old, dest, backup);
    try merge(&tree, src, dest, false);
}

pub fn publish(root: Str, prefix: Str, manifest: Str, plan: *const a.Plan, expected: *const Saved) bool {
    commit(root, prefix, manifest, plan, expected) catch |err| {
        ui_finish(false);
        const reason: Str = switch (err) {
            error.FileConflict => return false,
            error.Busy => "could not lock the installation directory",
            error.LinkFailed, error.BackupFailed => "cannot create hard links in this installation",
            error.ManifestConflict => "the archive contains the reserved manifest name",
            error.InvalidInventory, error.UnsafeManifest, error.ReadManifest => "invalid or unsafe ownership manifest",
            error.UnsafeDestination, error.UnsafeEntry, error.UnsafeParent => "unsafe file, directory or permissions",
            else => @errorName(err).ptr,
        };
        _ = c.fprintf(c.stderr(), "Cannot update %s (%s)\n", prefix, reason);
        return false;
    };
    return true;
}

pub fn overlay(root: Str, component_root: Str) bool {
    var tree = Inventory{};
    defer tree.deinit();
    tree.scan(component_root) catch return false;
    const src = os.os_open_dir(-1, component_root);
    if (src < 0) return false;
    defer _ = c.close(src);
    const dest = os.os_open_dir(-1, root);
    if (dest < 0) return false;
    defer _ = c.close(dest);
    merge(&tree, src, dest, true) catch return false;
    return true;
}
