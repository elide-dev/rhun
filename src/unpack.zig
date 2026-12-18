const std = @import("std");
const mem = std.mem;
const zip = @import("zip.zig");
const tar = @import("tar.zig");
const archivePath = @import("path.zig").archivePath;
const a = @import("abi.zig");
const c = @import("libc.zig");
const os = @import("os.zig");
const Str = [*c]const u8;
const Atomic = std.atomic.Value(usize);

extern fn archive_lock() void;
extern fn archive_unlock() void;
extern fn archive_makedirs(Str) bool;
const Codec = tar.Codec;
const Window = @import("artifact.zig").Window;
extern fn archive_open([*]const u8, u32, Codec) ?*anyopaque;
extern fn archive_read(*anyopaque, [*]u8, *u32, *u32) c_int;
extern fn archive_close(*anyopaque) void;
extern fn libdeflate_crc32(u32, [*]const u8, usize) u32;
extern fn libdeflate_alloc_decompressor() ?*anyopaque;
extern fn libdeflate_free_decompressor(*anyopaque) void;
extern fn libdeflate_deflate_decompress_ex(*anyopaque, [*]const u8, usize, [*]u8, usize, *usize, *usize) c_int;
extern fn archive_inflate_name() Str;
extern fn zip_decoder_name() Str;
extern fn zip_crc_name() Str;

const budget = @import("zip_budget.zig");
// The stage runs one install per process. Trace and extraction share the
// same decision, including when the install contains several components.
var cached_budget: ?budget.Budget = null;
fn bufferBudget() budget.Budget {
    if (cached_budget == null) cached_budget = budget.detect();
    return cached_budget.?;
}

pub fn traceZip() void {
    const selected = bufferBudget();
    _ = c.fprintf(c.stderr(), "ZIP block buffer budget %u MiB (%s)\n", @as(c_uint, @intCast(selected.mib)), @tagName(selected.source).ptr);
    _ = c.fprintf(c.stderr(), "ZIP block DEFLATE %s | streaming %s | CRC-32 %s\n", zip_decoder_name(), archive_inflate_name(), zip_crc_name());
}

// ZIP names borrow the verified archive. Tar names must outlive the stream's
// scratch buffer. Build NUL-terminated paths only at the filesystem boundary.
const Path = [1024]u8;

fn joinPath(buf: *Path, root: []const u8, name: []const u8) [:0]u8 {
    // The inventory checks the full path length before use.
    const len = root.len + 1 + name.len;
    @memcpy(buf[0..root.len], root);
    buf[root.len] = '/';
    @memcpy(buf[root.len + 1 .. len], name);
    buf[len] = 0;
    return buf[0..len :0];
}

fn directory(m: zip.Member) []const u8 {
    if (m.kind == .dir) return m.name;
    return m.name[0 .. mem.findScalarLast(u8, m.name, '/') orelse 0];
}

fn makeDirectory(root: []const u8, dir: []const u8) bool {
    var buf: Path = undefined;
    const path = joinPath(&buf, root, dir);
    if (dir.len == 0) path[root.len] = 0;
    return archive_makedirs(path.ptr);
}

var entries: []zip.Member = &.{};
// Set before starting ZIP workers and immutable until they all join.
var zip_root: []const u8 = &.{};
var block_cap: usize = 0;
var file_count: usize = 0;
var cursor = Atomic.init(0);
var completed = Atomic.init(0);
var failed = Atomic.init(0);

var extracting: *const a.Asset = undefined;
var extracted = Atomic.init(0);

fn writeChunk(fd: c_int, bytes: []const u8) bool {
    var left = bytes;
    while (left.len != 0 and c.interrupted() == 0) {
        const n = c.write(fd, left.ptr, left.len);
        if (n < 0 and os.os_errno() == os.EINTR) continue;
        if (n <= 0) return false;
        if (!@import("options").host and @import("events.zig").enabled()) {
            const size: usize = @intCast(n);
            const done = extracted.fetchAdd(size, .monotonic) + size;
            @import("events.zig").progress(.extract, extracting, done);
        }
        left = left[@intCast(n)..];
    }
    return left.len == 0;
}
// Keep a private decoder and reusable output buffer per ZIP worker. Cap both
// output and input so an untrusted block cannot defer cancellation indefinitely.
// Only capacity limits and allocation failures may select the streaming path.
const BlockDecoder = struct {
    decoder: ?*anyopaque = null,
    bytes: []u8 = &.{},

    fn deinit(self: *BlockDecoder) void {
        if (self.decoder) |z| libdeflate_free_decompressor(z);
        if (self.bytes.len != 0) c.free(self.bytes.ptr);
    }

    fn decode(self: *BlockDecoder, fd: c_int, m: zip.Member) ?bool {
        const cap = block_cap;
        if (cap == 0 or m.size > cap or m.data.len > cap + (1 << 20)) return null;
        if (self.decoder == null) self.decoder = libdeflate_alloc_decompressor() orelse return null;
        if (self.bytes.len == 0 or self.bytes.len < m.size) {
            if (self.bytes.len != 0) c.free(self.bytes.ptr);
            self.bytes = &.{};
            const capacity = @min(cap, std.math.ceilPowerOfTwoAssert(usize, @max(65536, m.size)));
            const ptr: [*]u8 = @ptrCast(c.malloc(capacity) orelse return null);
            self.bytes = ptr[0..capacity];
        }
        var consumed: usize = undefined;
        var produced: usize = undefined;
        if (libdeflate_deflate_decompress_ex(self.decoder.?, m.data.ptr, m.data.len, self.bytes.ptr, m.size, &consumed, &produced) != 0 or
            consumed != m.data.len or produced != m.size) return false;

        return writeVerified(fd, self.bytes[0..produced], m.crc);
    }
};

// Keep CRC and writes close together while the data is hot, and check
// cancellation between bounded writes even for large stored members.
fn writeVerified(fd: c_int, bytes: []const u8, expected: u32) bool {
    var crc: u32 = 0;
    var rest = bytes;
    while (rest.len != 0) {
        const chunk = rest[0..@min(rest.len, 1 << 20)];
        crc = libdeflate_crc32(crc, chunk.ptr, chunk.len);
        if (!writeChunk(fd, chunk)) return false;
        rest = rest[chunk.len..];
    }
    return crc == expected;
}

fn stream(fd: c_int, m: zip.Member, block: *BlockDecoder) bool {
    if (!m.deflate) return writeVerified(fd, m.data, m.crc);
    if (block.decode(fd, m)) |ok| return ok;
    const z = archive_open(m.data.ptr, @intCast(m.data.len), .deflate) orelse return false;
    defer archive_close(z);
    var buf: [65536]u8 = undefined;
    var total: u32 = 0;
    var crc: u32 = 0;
    while (c.interrupted() == 0) {
        var len: u32 = buf.len;
        var remaining: u32 = undefined;
        const status = archive_read(z, &buf, &len, &remaining);
        if ((status != 0 and status != 1) or len > m.size - total or !writeChunk(fd, buf[0..len])) return false;
        crc = libdeflate_crc32(crc, &buf, len);
        total += len;
        if (status == 1) return total == m.size and crc == m.crc and remaining == 0;
    }
    return false;
}
fn extract(entry: *const zip.Member, block: *BlockDecoder) bool {
    var buf: Path = undefined;
    const path = joinPath(&buf, zip_root, entry.name);
    // Serialize descriptor reuse on XNU. Decode and write in parallel.
    archive_lock();
    const fd = os.os_create_exclusive(path.ptr, if (entry.executable) 0o755 else 0o644);
    archive_unlock();
    if (fd < 0) return false;
    const ok = stream(fd, entry.*, block);
    archive_lock();
    defer archive_unlock();
    return c.close(fd) == 0 and ok;
}
fn worker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var block = BlockDecoder{};
    defer block.deinit();
    while (failed.load(.monotonic) == 0 and c.interrupted() == 0) {
        const i = cursor.fetchAdd(1, .monotonic);
        if (i >= file_count) break;
        const entry = &entries[schedule[i]];
        if (!extract(entry, &block)) {
            failed.store(schedule[i] + 1, .monotonic);
            break;
        }
        a.ui_update(completed.fetchAdd(1, .monotonic) + 1);
    }
    return null;
}

// Resolve a relative link entirely inside the validated inventory. Validate
// all names and targets before creating the first symlink.
fn linkEntry(m: zip.Member, root: []const u8, create: bool) bool {
    var buf: Path = undefined;
    const path = joinPath(&buf, root, m.name);
    const data = m.data;
    if (c.isWindows() or m.deflate or data.len == 0 or data.len >= 512 or mem.findScalar(u8, data, 0) != null) return false;
    if (create) {
        var target: [512]u8 = undefined;
        @memcpy(target[0..data.len], data);
        target[data.len] = 0;
        return c.symlink(&target, path.ptr) == 0;
    }
    var parent = path[0..mem.findScalarLast(u8, path, '/').?];
    var tail = data;
    while (mem.startsWith(u8, tail, "../")) {
        if (parent.len <= root.len) return false;
        parent = parent[0 .. mem.findScalarLast(u8, parent, '/') orelse return false];
        tail = tail[3..];
    }
    if (!archivePath(tail) or parent.len + tail.len + 2 > buf.len) return false;
    @memcpy(buf[parent.len + 1 ..][0..tail.len], tail);
    const wanted: []const u8 = buf[root.len + 1 .. parent.len + 1 + tail.len];
    return std.sort.binarySearch(u16, schedule[0..entries.len], wanted, comparePath) != null;
}
fn inspectZip(bytes: []const u8, root: []const u8, asset: *const a.Asset) bool {
    var d = zip.Directory.open(bytes) orelse return false;
    if (asset.entries != 0 and asset.entries != d.remaining) return false;
    const ptr: [*]zip.Member = @ptrCast(@alignCast(c.calloc(d.remaining, @sizeOf(zip.Member)) orelse return false));
    entries = ptr[0..d.remaining];
    const store = c.eq(&asset.format, "store");
    for (entries) |*e| {
        if (c.interrupted() != 0) return false;
        const m = d.next(store) orelse return false;
        if (m.kind == .link and (m.deflate or libdeflate_crc32(0, m.data.ptr, m.size) != m.crc)) return false;
        if (root.len + 1 + m.name.len >= @sizeOf(Path)) return false;
        e.* = m;
    }
    return d.headers.len == 0 and inventory(root, asset, d.total);
}

// Sort an index, preserving --list-files order. A path sorts immediately
// before its children, including when names also contain punctuation.
fn before(_: void, a_index: u16, b_index: u16) bool {
    return comparePath(entries[a_index].name, b_index) == .lt;
}

fn comparePath(lhs: []const u8, index: u16) std.math.Order {
    const rhs = entries[index].name;
    for (0..@min(lhs.len, rhs.len)) |i| {
        if (lhs[i] == rhs[i]) continue;
        if (lhs[i] == '/') return .lt;
        if (rhs[i] == '/') return .gt;
        return std.math.order(lhs[i], rhs[i]);
    }
    return std.math.order(lhs.len, rhs.len);
}

fn uniquePaths() bool {
    const order = schedule[0..entries.len];
    for (order, 0..) |*index, i| index.* = @intCast(i);
    if (!std.sort.isSorted(u16, order, {}, before)) std.sort.heap(u16, order, {}, before);
    for (order[1..], 0..) |index, i| {
        const prev = entries[order[i]];
        const name = entries[index].name;
        if (!mem.startsWith(u8, name, prev.name)) continue;
        if (name.len == prev.name.len or (name[prev.name.len] == '/' and prev.kind != .dir)) return false;
    }
    return true;
}

fn inventory(root: []const u8, asset: *const a.Asset, total: u64) bool {
    if (entries.len == 0 or (asset.entries != 0 and (asset.entries != entries.len or total != asset.expanded))) return false;
    if (!uniquePaths()) return false;
    const names = c.span(&asset.roots);
    var seen: [512]bool = @splat(false);
    for (entries) |m| {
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
    var parts = mem.tokenizeScalar(u8, names, ',');
    while (parts.next()) |part| if (!seen[@intFromPtr(part.ptr) - @intFromPtr(names.ptr)]) return false;
    for (entries) |*e| if (e.kind == .link and !linkEntry(e.*, root, false)) return false;
    return true;
}
// A tar stream has no central directory. Keep only the inventory in memory,
// stream regular files into a private empty tree and defer all links until
// the final checksums, declared contents and link targets have been checked.
fn readTar(bytes: []const u8, root: []const u8, asset: *const a.Asset, codec: Codec, window: ?*Window) bool {
    // One tar reader owns the inventory. Keep its scratch off worker stacks.
    const reader = struct {
        var scratch: tar.Scratch = @splat(0);
    };
    var stream_reader = tar.Stream.open(bytes, codec, &reader.scratch, window) catch return false;
    defer stream_reader.close();
    const capacity = if (asset.entries != 0) asset.entries else 30000;
    const ptr: [*]zip.Member = @ptrCast(@alignCast(c.calloc(capacity, @sizeOf(zip.Member)) orelse return false));
    entries = ptr[0..0];
    defer if (entries.len == 0) c.free(ptr);
    var total: u64 = 0;
    const bytes_progress = root.len > 0 and asset.expanded != 0;
    if (root.len > 0) a.ui_phase(a.EXTRACT, if (bytes_progress) asset.expanded else 0);
    var previous_dir: ?[]const u8 = null;
    while (stream_reader.next() catch return false) |m| {
        total += m.size;
        if (entries.len >= capacity or total > 8 << 30 or (asset.entries != 0 and total > asset.expanded)) return false;
        const e = &ptr[entries.len];
        if (root.len + 1 + m.name.len >= @sizeOf(Path)) return false;
        const length = m.name.len + if (m.kind == .link) m.data.len else 0;
        const copy: [*]u8 = @ptrCast(c.malloc(length) orelse return false);
        @memcpy(copy[0..m.name.len], m.name);
        e.* = m;
        e.name = copy[0..m.name.len];
        if (m.kind == .link) {
            @memcpy(copy[m.name.len..length], m.data);
            e.data = copy[m.name.len..length];
        }
        entries.len += 1;
        var fd: c_int = -1;
        if (root.len > 0) {
            if (c.interrupted() != 0) return false;
            const dir = directory(e.*); // Owned by the inventory, unlike the header scratch.
            if (previous_dir == null or !mem.eql(u8, previous_dir.?, dir)) {
                if (!makeDirectory(root, dir)) return false;
                previous_dir = dir;
            }
            if (m.kind == .file) {
                var buf: Path = undefined;
                fd = os.os_create_exclusive(joinPath(&buf, root, m.name).ptr, if (m.executable) 0o755 else 0o644);
                if (fd < 0) return false;
            }
        }
        if (m.kind == .file) {
            stream_reader.consume(m.size, fd, if (bytes_progress) total - m.size else null, writeChunk) catch {
                if (fd >= 0) _ = c.close(fd);
                return false;
            };
            if (fd >= 0 and c.close(fd) != 0) return false;
        }
        if (root.len > 0) a.ui_update(if (bytes_progress) total else entries.len);
    }
    return inventory(root, asset, total);
}

export fn unpack(data: [*c]u8, len: usize, destination: Str, asset: *const a.Asset, list: bool) bool {
    return unpackWithWindow(data, len, destination, asset, list, null);
}

pub fn unpackWithWindow(data: [*c]u8, len: usize, destination: Str, asset: *const a.Asset, list: bool, window: ?*Window) bool {
    extracting = asset;
    extracted.store(0, .monotonic);
    const codec: Codec = if (c.eq(&asset.format, "tzst"))
        .zstd
    else if (c.eq(&asset.format, "txz"))
        .xz
    else if (c.eq(&asset.format, "tgz"))
        .gzip
    else
        .deflate;
    const compressed_tar = codec != .deflate;
    defer {
        if (compressed_tar) for (entries) |m| c.free(@constCast(m.name.ptr));
        if (entries.len != 0) c.free(entries.ptr);
        entries = &.{};
    }
    const root = c.span(destination);
    if (compressed_tar) {
        if (!readTar(data[0..len], root, asset, codec, window)) return false;
    } else if (!inspectZip(data[0..len], root, asset)) return false;
    if (destination == null) {
        if (list) for (entries) |*e| {
            const kind: Str = switch (e.kind) {
                .dir => "dir",
                .link => "link",
                .file => "file",
            };
            _ = c.printf("%s\t%u\t%.*s\n", kind, e.size, @as(c_int, @intCast(e.name.len)), e.name.ptr);
        };
        return true;
    }
    if (!compressed_tar and !extractZip(root)) return false;
    for (entries) |*e| if (e.kind == .link and !linkEntry(e.*, root, true)) return false;
    return true;
}

// Start long streams early so the final large member cannot leave the
// other workers idle. Keep inventory order and borrowed path slices intact.
// Zero initialization keeps the scratch array out of the executable.
var schedule: [30000]u16 = @splat(0);

fn larger(_: void, lhs: u16, rhs: u16) bool {
    if (entries[lhs].size == entries[rhs].size) return lhs < rhs;
    return entries[lhs].size > entries[rhs].size;
}

fn extractZip(root: []const u8) bool {
    // The inventory index still groups each directory with its descendants.
    // Creating a deeper path also creates every ancestor along the way.
    a.ui_phase(a.EXTRACT, entries.len);
    var previous: ?[]const u8 = null;

    for (schedule[0..entries.len]) |index| {
        if (c.interrupted() != 0) return false;
        const e = &entries[index];
        const dir = directory(e.*);
        if (previous) |last| {
            if (dir.len == 0 or mem.startsWith(u8, last, dir) and (last.len == dir.len or last[dir.len] == '/')) continue;
        }
        if (!makeDirectory(root, dir)) return false;
        previous = dir;
    }
    file_count = 0;
    for (entries, 0..) |m, i| {
        if (m.kind != .file) continue;
        schedule[file_count] = @intCast(i);
        file_count += 1;
    }
    if (file_count == 0) {
        a.ui_update(entries.len);
        return true;
    }
    zip_root = root;
    block_cap = @min(192 << 20, (bufferBudget().mib << 20) / @as(usize, @intCast(a.jobs)));
    const workers = @min(a.jobs, @as(c_int, @intCast(file_count)));
    const order = schedule[0..file_count];
    if (workers > 1 and !std.sort.isSorted(u16, order, {}, larger)) std.sort.heap(u16, order, {}, larger);
    cursor.store(0, .monotonic);
    completed.store(entries.len - file_count, .monotonic);
    failed.store(0, .monotonic);
    if (!a.parallel(worker, workers) or c.interrupted() != 0) return false;
    const error_index = failed.load(.monotonic);
    if (error_index != 0) {
        a.ui_finish(false);
        var buf: Path = undefined;
        _ = c.fprintf(c.stderr(), "Failed to extract %s\n", joinPath(&buf, root, entries[error_index - 1].name).ptr);
        return false;
    }
    return true;
}
