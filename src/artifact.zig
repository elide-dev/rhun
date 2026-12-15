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
    prefix_ready: ?*std.atomic.Value(bool) = null,

    // Reserved for a single base archive without component prefetch. Slot
    // one continues through the entire transfer, slot zero stops at a frame
    // boundary authenticated by the signed descriptor.
    pub fn watchPrefix(self: *Hasher, ready: *std.atomic.Value(bool)) bool {
        self.prefix_ready = ready;
        return artifact_init(0, false);
    }

    fn checkPrefix(self: *Hasher, bytes: []const u8) bool {
        const ready = self.prefix_ready orelse return true;
        const count = @min(bytes.len, self.asset.prefix_size - self.bytes);
        if (!artifact_update(0, bytes.ptr, count)) return false;
        if (self.bytes + count == self.asset.prefix_size) {
            var hash: [32]u8 = undefined;
            if (!artifact_final(0, &hash) or !std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), c.span(&self.asset.prefix_sha))) return false;
            self.prefix_ready = null;
            ready.store(true, .release);
        }
        return true;
    }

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
        if (bytes.len > self.asset.size - self.bytes or !self.checkPrefix(bytes) or !artifact_update(self.slot, bytes.ptr, bytes.len)) {
            self.failed = true;
            return false;
        }
        if (events.enabled()) self.active += c.seconds() - start;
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
