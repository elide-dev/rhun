// One incremental digest per active staging job, including the foreground.
// Only the owner of the next contiguous byte range can advance its state.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const events = @import("events.zig");

extern fn artifact_init(slot: c_uint, blake3: bool) bool;
extern fn artifact_update(slot: c_uint, data: [*]const u8, n: usize) bool;
extern fn artifact_final(slot: c_uint, out: [*]u8) bool;
pub extern fn artifact_backend(blake3: bool) [*:0]const u8;

pub const Hasher = struct {
    asset: *const a.Asset,
    slot: c_uint,
    bytes: usize = 0,
    active: f64 = 0,
    started: bool = false,
    failed: bool = false,
    window: ?*Window = null,

    pub fn init(asset: *const a.Asset, slot: c_uint) Hasher {
        return .{ .asset = asset, .slot = slot, .failed = !artifact_init(slot, asset.blake3) };
    }

    // A range attempt can fall back to a fresh full-body GET. Retain the
    // elapsed work in the same operation, but discard the partial digest.
    pub fn reset(self: *Hasher) bool {
        self.bytes = 0;
        self.failed = self.failed or !artifact_init(self.slot, self.asset.blake3);
        return !self.failed;
    }

    pub fn update(self: *Hasher, bytes: []const u8) bool {
        if (self.failed or c.interrupted() != 0) return false;
        if (bytes.len == 0) return true;
        if (!self.started) {
            events.begin(.verify, self.asset, self.asset.size);
            self.started = true;
        }
        const start = if (events.enabled()) c.seconds() else 0;
        if (bytes.len > self.asset.size - self.bytes or !artifact_update(self.slot, bytes.ptr, bytes.len)) {
            self.failed = true;
            return false;
        }
        if (events.enabled()) self.active += c.seconds() - start;
        if (self.window) |window| {
            if (!window.advance(self, bytes)) {
                self.failed = true;
                return false;
            }
        }
        self.bytes += bytes.len;
        events.progress(.verify, self.asset, self.bytes);
        return true;
    }

    // Only after the transport has checked both the signed length and EOF.
    pub fn finish(self: *Hasher) ?[*c]const u8 {
        var hash: [32]u8 = undefined;
        const start = c.seconds();
        if (self.failed or self.bytes != self.asset.size or !artifact_final(self.slot, &hash)) return "archive digest failed";
        self.active += c.seconds() - start;
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), c.span(&self.asset.sha)))
            return if (self.asset.blake3) "BLAKE3 mismatch" else "SHA-256 mismatch";
        events.verified(self.asset, @intFromFloat(@max(0, self.active) * 1e6));
        return null;
    }
};

// One producer writes the existing payload mapping in order. One tar reader
// may see at most two verified chunks ahead of its current input position.
pub const Window = struct {
    pins: []const [32]u8,
    ready: std.atomic.Value(usize) = .init(0),
    consumed: std.atomic.Value(usize) = .init(0),
    stopped: std.atomic.Value(bool) = .init(false),

    fn advance(self: *Window, h: *Hasher, bytes: []const u8) bool {
        var pos = h.bytes;
        var rest = bytes;
        while (rest.len != 0) {
            const offset = pos % a.chunk_size;
            const n = @min(rest.len, a.chunk_size - offset);
            const start = c.seconds();
            if (offset == 0 and !artifact_init(4, false)) return false;
            if (!artifact_update(4, rest.ptr, n)) return false;
            pos += n;
            rest = rest[n..];
            const boundary = pos % a.chunk_size == 0 or pos == h.asset.size;
            if (boundary) {
                var digest: [32]u8 = undefined;
                if (!artifact_final(4, &digest) or !std.mem.eql(u8, &digest, &self.pins[(pos - 1) / a.chunk_size])) return false;
            }
            h.active += c.seconds() - start;
            if (!boundary) continue;
            while (pos > self.consumed.load(.acquire) + 2 * a.chunk_size) {
                if (self.stopped.load(.acquire) or c.interrupted() != 0) return false;
                _ = c.usleep(1000);
            }
            self.ready.store(pos, .release);
        }
        return true;
    }

    pub fn wait(self: *Window, pos: usize) !usize {
        self.consumed.store(pos, .release);
        while (c.interrupted() == 0 and !self.stopped.load(.acquire)) {
            const end = self.ready.load(.acquire);
            if (end > pos) return end;
            _ = c.usleep(1000);
        }
        return error.InvalidArchive;
    }
};
