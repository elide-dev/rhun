// Narrow OpenPGP v4 profile for GnuPG binary detached RSA signatures.
// Only the pinned primary packet is trusted, never a subsequent subkey.
const std = @import("std");
const a = @import("abi.zig");
const mem = std.mem;
const Bytes = []const u8;

extern fn mbedtls_sha1([*]const u8, usize, [*]u8) c_int;
extern fn rhun_sha256_parts([*]const [*]const u8, [*]const usize, usize, [*]u8) bool;
extern fn rhun_rsa_sha256([*]const u8, usize, [*]const u8, usize, [*]const u8, [*]const u8) bool;

fn require(ok: bool) void {
    if (!ok) a.die("invalid or unsupported OpenPGP key/signature");
}

fn be16(bytes: Bytes, off: usize) usize {
    return mem.readInt(u16, bytes[off..][0..2], .big);
}

const Primary = struct {
    packet: Bytes,
    modulus: Bytes,
    exponent: Bytes,

    fn parse(key: Bytes) ?Primary {
        if (key.len < 16 or key[0] != 0x99 or key[3] != 4 or key[8] != 1) return null;
        const n = 3 + be16(key, 1);
        const bits = be16(key, 9);
        if (bits != 2048 and bits != 3072 and bits != 4096) return null;
        if (n > key.len or n != 11 + bits / 8 + 5 or key[11] & 0x80 == 0 or
            !mem.eql(u8, key[n - 5 .. n], "\x00\x11\x01\x00\x01")) return null;
        return .{ .packet = key[0..n], .modulus = key[11 .. n - 5], .exponent = key[n - 3 .. n] };
    }
};

export fn public_key(config: [*c]a.Config, key: [*c]const u8, len: usize) void {
    const cfg: *a.Config = config;
    const primary = Primary.parse(key[0..len]) orelse a.die("invalid or unsupported OpenPGP key/signature");
    require(primary.packet.len <= cfg.key.len);
    @memcpy(cfg.key[0..primary.packet.len], primary.packet);
    @memset(cfg.key[primary.packet.len..], 0);
}

const Signature = struct {
    hashed: Bytes,
    hint: Bytes,
    mpi: Bytes,

    fn parse(sig: Bytes, fingerprint: *const [20]u8, width: usize) error{Unsupported}!?Signature {
        if (sig.len < 26 or sig[0] != 0x89 or 3 + be16(sig, 1) != sig.len or
            !mem.eql(u8, sig[3..7], "\x04\x00\x01\x08")) return null;
        const n = 6 + be16(sig, 7);
        if (3 + n + 16 >= sig.len) return null;
        const hashed = sig[3..][0..n];
        var subpackets = hashed[6..];
        var issuer = false;
        var created = false;
        while (subpackets.len != 0) {
            const size: usize = subpackets[0];
            if (size == 0 or size >= 192 or size >= subpackets.len) return null;
            const packet = subpackets[1..][0..size];
            switch (packet[0]) {
                33 => {
                    if (issuer or size != 22 or packet[1] != 4 or
                        !mem.eql(u8, packet[2..], fingerprint)) return null;
                    issuer = true;
                },
                2 => {
                    if (created or size != 5) return null;
                    created = true;
                },
                20 => {}, // Noncritical signed notation.
                else => return error.Unsupported,
            }
            subpackets = subpackets[size + 1 ..];
        }
        const tail = sig[3 + n ..];
        if (!issuer or !created or !mem.eql(u8, tail[0..4], "\x00\x0a\x09\x10") or
            !mem.eql(u8, tail[4..12], fingerprint[12..])) return null;
        const bits = be16(tail, 14);
        const mpi = tail[16..];
        if (bits == 0 or mpi.len > width or mpi.len != (bits + 7) / 8 or
            mpi[0] >> @intCast((bits - 1) % 8) != 1) return null;
        return .{ .hashed = hashed, .hint = tail[12..14], .mpi = mpi };
    }

    fn verify(self: Signature, primary: Primary, message: Bytes) bool {
        var trailer = [_]u8{ 4, 255, 0, 0, 0, 0 };
        mem.writeInt(u32, trailer[2..6], @intCast(self.hashed.len), .big);
        const inputs = [_][*]const u8{ message.ptr, self.hashed.ptr, &trailer };
        const lengths = [_]usize{ message.len, self.hashed.len, trailer.len };
        var hash: [32]u8 = undefined;
        if (!rhun_sha256_parts(&inputs, &lengths, inputs.len, &hash) or
            !mem.eql(u8, hash[0..2], self.hint)) return false;
        // The MPI may omit leading zero bytes. The RSA primitive requires
        // exactly one modulus-width, big-endian, left-zero-padded signature.
        var fixed: [512]u8 = @splat(0);
        const width = primary.modulus.len;
        @memcpy(fixed[width - self.mpi.len .. width], self.mpi);
        return rhun_rsa_sha256(primary.modulus.ptr, width, primary.exponent.ptr, primary.exponent.len, &fixed, &hash);
    }
};

export fn check_signature(config: [*c]const a.Config, envelope: [*c]const a.Envelope) void {
    const cfg: *const a.Config = config;
    const e: *const a.Envelope = envelope;
    require(e.n > 0 and e.n < a.SLOT and e.s <= a.MAX_SIG);
    const primary = Primary.parse(&cfg.key) orelse a.die("invalid or unsupported OpenPGP key/signature");
    // SHA-1 is only a v4 issuer identifier. The full RSA key is pinned and
    // the detached signature itself must use SHA-256.
    var fingerprint: [20]u8 = undefined;
    require(mbedtls_sha1(primary.packet.ptr, primary.packet.len, &fingerprint) == 0);
    const parsed = Signature.parse(e.sig[0..e.s], &fingerprint, primary.modulus.len) catch
        a.die("unsupported OpenPGP signature subpacket");
    const signature = parsed orelse a.die("invalid or unsupported OpenPGP key/signature");
    require(signature.verify(primary, e.run[0..e.n]));
}
