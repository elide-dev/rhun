//! Offline verifier for the GitHub.com immutable release signing profile.
//! All public keys except the short-lived release signer's are pinned from
//! GitHub's authenticated Sigstore root. No bundle-provided trust anchors.
const std = @import("std");
const roots = @import("github_roots.zig").authorities;
const Bytes = []const u8;
const invalid = error.InvalidReleaseSignature;
pub const identity = "https://dotcom.releases.github.com";
pub const issuer = "GitHub, Inc. / Fulcio Intermediate l1";
pub const media_type = "application/vnd.in-toto+json";

extern fn mbedtls_sha256([*]const u8, usize, [*]u8, c_int) c_int;
extern fn mbedtls_sha512([*]const u8, usize, [*]u8, c_int) c_int;
extern fn rhun_sha256_parts([*]const [*]const u8, [*]const usize, usize, [*]u8) bool;
extern fn rhun_pk_sha256([*]const u8, usize, [*]const u8, usize, [*]const u8) bool;
extern fn rhun_pk_sha384([*]const u8, usize, [*]const u8, usize, [*]const u8) bool;

pub fn decode(text: Bytes, out: []u8) !Bytes {
    const codec = &std.base64.standard.Decoder;
    const n = try codec.calcSizeForSlice(text);
    if (n == 0 or n > out.len) return invalid;
    try codec.decode(out[0..n], text);
    return out[0..n];
}

fn hex(comptime s: Bytes) [s.len / 2]u8 {
    return comptime blk: {
        var out: [s.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, s) catch unreachable;
        break :blk out;
    };
}

fn same(x: Bytes, y: Bytes) !void {
    if (!std.mem.eql(u8, x, y)) return invalid;
}

// Only the fixed, definite-length DER shapes emitted by GitHub are accepted.
// Each level must be fully consumed, including the outermost envelope.
const Der = struct {
    rest: Bytes,

    fn take(d: *Der, prefix: Bytes) !void {
        if (!std.mem.startsWith(u8, d.rest, prefix)) return invalid;
        d.rest = d.rest[prefix.len..];
    }
    fn item(d: *Der, tag: u8) !Bytes {
        const b = d.rest;
        if (b.len < 2 or b[0] != tag) return invalid;
        const offset: usize = switch (b[1]) {
            0...127 => 2,
            0x81 => 3,
            0x82 => 4,
            else => return invalid,
        };
        if (b.len < offset) return invalid;
        const size: usize = switch (offset) {
            2 => b[1],
            3 => if (b[2] >= 128) b[2] else return invalid,
            else => if (b[2] != 0) std.mem.readInt(u16, b[2..4], .big) else return invalid,
        };
        if (size > b.len - offset) return invalid;
        d.rest = b[offset + size ..];
        return b[offset .. offset + size];
    }
    fn only(d: *Der, tag: u8) !Der {
        const body = try d.item(tag);
        if (d.rest.len != 0) return invalid;
        return .{ .rest = body };
    }
    fn sequence(bytes: Bytes) !Der {
        var d: Der = .{ .rest = bytes };
        return d.only(0x30);
    }
};

fn sha384(data: Bytes) ![64]u8 {
    var output: [64]u8 = undefined;
    if (mbedtls_sha512(data.ptr, data.len, &output, 1) != 0) return invalid;
    return output;
}

fn verify384(key: Bytes, signature: Bytes, digest: *const [64]u8) bool {
    var public: [120]u8 = undefined;
    const spki = decode(key, &public) catch return false;
    return rhun_pk_sha384(spki.ptr, spki.len, signature.ptr, signature.len, digest);
}

fn within(time: Bytes, start: Bytes, end: Bytes) bool {
    return std.mem.order(u8, time, start) != .lt and std.mem.order(u8, time, end) == .lt;
}

const ecdsa384 = hex("300a06082a8648ce3d040303");
const github = hex("31153013060355040a130c") ++ "GitHub, Inc.".*;
const tsa_issuer = hex("3032") ++ github ++ hex("3119301706035504031310") ++ "TSA intermediate".*;

// X.509 v3 release attester issued directly by GitHub Fulcio L1. Pin the
// exact sole SAN and the extension profile, including digitalSignature,
// codeSigning and CA:false. The timestamp, never wall time, selects keys.
fn certificate(raw: Bytes, time: Bytes) !Bytes {
    var cert = try Der.sequence(raw);
    const encoded = cert.rest;
    var tbs: Der = .{ .rest = try cert.item(0x30) };
    const digest = try sha384(encoded[0 .. encoded.len - cert.rest.len]);
    try cert.take(&ecdsa384);
    const bits = try cert.item(0x03);
    if (cert.rest.len != 0 or bits.len < 2 or bits[0] != 0) return invalid;
    for (roots) |root| {
        if (within(time, root.start, root.end) and verify384(root.issuer, bits[1..], &digest)) break;
    } else return invalid;
    try tbs.take(&hex("a003020102"));
    _ = try tbs.item(0x02); // serial
    try tbs.take(&ecdsa384);
    try tbs.take(&(hex("3038") ++ github ++ hex("311f301d06035504031316") ++ "Fulcio Intermediate l1".*));
    var validity: Der = .{ .rest = try tbs.item(0x30) };
    const start = try validity.item(0x17);
    const end = try validity.item(0x17);
    if (validity.rest.len != 0 or start.len != 13 or end.len != 13 or !within(time[2..], start, end)) return invalid;
    try tbs.take(&(hex("302a") ++ github ++ hex("3111300f06035504031308") ++ "Attester".*));
    const spki = tbs.rest;
    const key = try tbs.item(0x30);
    if (key.len != 89 or !std.mem.startsWith(u8, key, &hex("301306072a8648ce3d020106082a8648ce3d03010703420004"))) return invalid;
    var extensions = try tbs.only(0xa3);
    var fields = try extensions.only(0x30);
    try fields.take(&hex("300e0603551d0f0101ff040403020780"));
    try fields.take(&hex("30130603551d25040c300a06082b06010505070303"));
    try fields.take(&hex("300c0603551d130101ff04023000"));
    try fields.take(&hex("301d0603551d0e0416"));
    if ((try fields.item(0x04)).len != 20) return invalid;
    try fields.take(&hex("301f0603551d2304183016"));
    if ((try fields.item(0x80)).len != 20) return invalid;
    try fields.take(&hex("302d0603551d11042630248622"));
    try same(fields.rest, identity);
    return spki[0..91];
}

const tst_type = hex("060b2a864886f70d0109100104");
const sha384_id = hex("300b0609608648016503040202");

// RFC 3161 message imprint binds this timestamp to this DSSE signature.
fn timestampInfo(content: Bytes, signature: Bytes) !Bytes {
    var data = try Der.sequence(content);
    try data.take(&hex("02010106092b0601040183bf3002")); // id-sigstore-tsa-policy
    try data.take(&hex("3031300d06096086480165030402010500")); // SHA-256
    var imprint: [32]u8 = undefined;
    if (mbedtls_sha256(signature.ptr, signature.len, &imprint, 0) != 0) return invalid;
    try same(try data.item(4), &imprint);
    _ = try data.item(2);
    const time = try data.item(0x18);
    if (time.len != 15 or time[14] != 'Z' or std.mem.findNone(u8, time[0..14], "0123456789") != null) return invalid;
    try same(data.rest, &(hex("3003020101a036a4343032") ++ github ++ hex("3119301706035504031310") ++ "TSA Timestamping".*));
    return time;
}

// CMS SignedData with a single GitHub timestamp signer. Check the signed
// content type, digest and SigningCertificateV2 against the pinned TSA.
fn timestamp(raw: Bytes, signature: Bytes) !Bytes {
    var reply = try Der.sequence(raw);
    try reply.take(&hex("3003020100"));
    var token = try reply.only(0x30);
    try token.take(&hex("06092a864886f70d010702"));
    var explicit = try token.only(0xa0);
    var signed = try explicit.only(0x30);
    try signed.take(&hex("020103310d"));
    try signed.take(&sha384_id);
    var encapsulated: Der = .{ .rest = try signed.item(0x30) };
    try encapsulated.take(&tst_type);
    var inner = try encapsulated.only(0xa0);
    const content = (try inner.only(4)).rest;
    const time = try timestampInfo(content, signature);
    try signed.take(&hex("a000"));
    var signers = try signed.only(0x31);
    var signer = try signers.only(0x30);
    try signer.take(&hex("020101"));
    var sid: Der = .{ .rest = try signer.item(0x30) };
    try sid.take(&tsa_issuer);
    const serial = sid.rest;
    const number = try sid.item(2);
    if (number.len != 20 or sid.rest.len != 0) return invalid;
    try signer.take(&sha384_id);
    const attrs = signer.rest;
    var fields: Der = .{ .rest = try signer.item(0xa0) };
    // CMS signs a SET OF, replacing IMPLICIT [0] with the universal tag.
    const n = attrs.len - signer.rest.len;
    var set: [384]u8 = undefined;
    if (n > set.len) return invalid;
    @memcpy(set[0..n], attrs[0..n]);
    set[0] = 0x31;
    const digest = try sha384(set[0..n]);
    try signer.take(&ecdsa384);
    const sig = (try signer.only(4)).rest;
    try fields.take(&hex("301a06092a864886f70d010903310d"));
    try fields.take(&tst_type);
    try fields.take(&hex("301c06092a864886f70d010905310f"));
    if ((try fields.item(0x17)).len != 13) return invalid;
    try fields.take(&hex("303f06092a864886f70d0109043132"));
    try same(try fields.item(4), (try sha384(content))[0..48]);
    try fields.take(&hex("308187060b2a864886f70d010910022f3178307630743072"));
    const fingerprint = try fields.item(4);
    if (fingerprint.len != 32) return invalid;
    try fields.take(&hex("304e3036a434"));
    try fields.take(&tsa_issuer);
    try same(fields.rest, serial);
    for (roots) |root| {
        if (!within(time, root.start, root.end)) continue;
        same(root.serial, &std.fmt.bytesToHex(number[0..20], .lower)) catch continue;
        same(root.fingerprint, &std.fmt.bytesToHex(fingerprint[0..32], .lower)) catch continue;
        if (verify384(root.tsa, sig, &digest)) return time;
    }
    return invalid;
}

pub fn verify(payload: Bytes, signer: Bytes, sig: Bytes, token: Bytes) !void {
    var spki: [1024]u8 = undefined;
    var der: [72]u8 = undefined;
    var timestamp_der: [2048]u8 = undefined;
    const signature = try decode(sig, &der);
    const time = try timestamp(try decode(token, &timestamp_der), signature);
    const key = try certificate(try decode(signer, &spki), time);
    var storage: [96]u8 = undefined;
    const header = try std.fmt.bufPrint(&storage, "DSSEv1 {d} {s} {d} ", .{ media_type.len, media_type, payload.len });
    const inputs = [_][*]const u8{ header.ptr, payload.ptr };
    const lengths = [_]usize{ header.len, payload.len };
    var digest: [32]u8 = undefined;
    if (!rhun_sha256_parts(&inputs, &lengths, 2, &digest) or
        !rhun_pk_sha256(key.ptr, key.len, signature.ptr, signature.len, &digest)) return invalid;
}
