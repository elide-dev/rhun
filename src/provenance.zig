// The release author verifies upstream certificate identities, timestamps and
// transparency. On every launch, verify the original publication and build
// signatures offline using the leaf keys pinned by the signed descriptor.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const mem = std.mem;
const Bytes = []const u8;

extern fn rhun_sha256_parts([*]const [*]const u8, [*]const usize, usize, [*]u8) bool;
extern fn rhun_pk_sha256([*]const u8, usize, [*]const u8, usize, [*]const u8) bool;
extern fn rhun_verify_batch(*const anyopaque, usize, *const fn (*const anyopaque, usize, usize) callconv(.c) bool) bool;

fn decode(text: Bytes, out: []u8) ?Bytes {
    // The standard codec enforces padding, including zero residual bits.
    const decoder = &std.base64.standard.Decoder;
    const n = decoder.calcSizeForSlice(text) catch return null;
    if (n == 0 or n > out.len) return null;
    decoder.decode(out[0..n], text) catch return null;
    return out[0..n];
}

fn signature(key: Bytes, sig: Bytes, digest: *const [32]u8) bool {
    // SubjectPublicKeyInfo for an uncompressed P-256 point. The curve and
    // encoding are part of the profile, never selected by the proof.
    const prefix = "\x30\x59\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06" ++
        "\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\x03\x42\x00\x04";
    var spki: [prefix.len + 64]u8 = undefined;
    var der: [72]u8 = undefined;
    const public = decode(key, &spki) orelse return false;
    const signed = decode(sig, &der) orelse return false;
    return public.len == spki.len and mem.startsWith(u8, public, prefix) and
        rhun_pk_sha256(public.ptr, public.len, signed.ptr, signed.len, digest);
}

const names = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-";
const hex = "0123456789abcdef";
const digits = "0123456789";

const Cursor = struct {
    rest: Bytes,

    fn take(self: *Cursor, bytes: Bytes) bool {
        if (!mem.startsWith(u8, self.rest, bytes)) return false;
        self.rest = self.rest[bytes.len..];
        return true;
    }

    fn field(self: *Cursor, alphabet: Bytes) Bytes {
        const n = mem.findNone(u8, self.rest, alphabet) orelse self.rest.len;
        const result = self.rest[0..n];
        self.rest = self.rest[n..];
        return result;
    }
};

fn rejectRow(bad_row: ?*?usize, index: usize) bool {
    if (bad_row) |out| out.* = index;
    return false;
}

// Match the entire compact, ordered GitHub v1 statement. Reject duplicate
// names, escapes, unknown fields and alternate spellings. Extra published
// subjects may exist, but every asset must match by filename and digest.
fn statement(assets: []const a.Asset, bytes: Bytes, source: Bytes, commit: Bytes, ref: Bytes, bad_row: ?*?usize) bool {
    var p = Cursor{ .rest = bytes };
    if (!p.take("{\"_type\":\"https://in-toto.io/Statement/v1\",\"subject\":[")) return false;
    var found: [a.MAX_ASSETS]bool = @splat(false);
    var previous: Bytes = "";
    while (true) {
        if (!p.take("{\"name\":\"")) return false;
        const name = p.field(names);
        if (name.len == 0 or name.len >= 256 or mem.order(u8, previous, name) != .lt or
            !p.take("\",\"digest\":{\"sha256\":\"")) return false;
        previous = name;
        const sha = p.field(hex);
        if (sha.len != 64 or !p.take("\"}}")) return false;
        for (assets, 0..) |*asset, i| {
            const url = mem.sliceTo(&asset.url, 0);
            const slash = mem.findScalarLast(u8, url, '/') orelse return rejectRow(bad_row, i);
            if (!mem.eql(u8, url[slash + 1 ..], name)) continue;
            found[i] = mem.eql(u8, mem.sliceTo(&asset.sha, 0), sha);
        }
        if (!p.take(",")) break;
    }
    const complete = p.take("],\"predicateType\":\"https://slsa.dev/provenance/v1\"," ++
        "\"predicate\":{\"buildDefinition\":{\"buildType\":" ++
        "\"https://actions.github.io/buildtypes/workflow/v1\"," ++
        "\"externalParameters\":{\"workflow\":{\"ref\":\"") and p.take(ref) and p.take("\"," ++
        "\"repository\":\"https://github.com/") and
        p.take(source) and p.take("\",\"path\":\".github/workflows/") and
        p.field(names).len != 0 and
        p.take("\"}},\"internalParameters\":{\"github\":{\"event_name\":\"") and
        p.field(names).len != 0 and p.take("\",\"repository_id\":\"") and
        p.field(digits).len != 0 and p.take("\",\"repository_owner_id\":\"") and
        p.field(digits).len != 0 and
        p.take("\",\"runner_environment\":\"github-hosted\"}}," ++
            "\"resolvedDependencies\":[{\"uri\":\"git+https://github.com/") and
        p.take(source) and p.take("@") and p.take(ref) and p.take("\",\"digest\":{\"gitCommit\":\"") and
        p.take(commit) and
        p.take("\"}}]},\"runDetails\":{\"builder\":{\"id\":\"https://github.com/") and
        p.take(source) and p.take("/.github/workflows/") and p.field(names).len != 0 and
        p.take("@") and p.take(ref) and p.take("\"},\"metadata\":{\"invocationId\":\"https://github.com/") and
        p.take(source) and p.take("/actions/runs/") and p.field(digits).len != 0 and
        p.take("/attempts/") and p.field(digits).len != 0 and p.take("\"}}}}") and
        p.rest.len == 0;
    if (!complete) return false;
    for (found[0..assets.len], 0..) |ok, i| if (!ok) return rejectRow(bad_row, i);
    return true;
}

fn publication(assets: []const a.Asset, source: Bytes, commit: Bytes, ref: Bytes, key: Bytes, sig: Bytes, payload: Bytes, bad_row: ?*?usize) bool {
    // The complete descriptor is already bounded by SLOT. The decoded
    // payload is smaller and need not occupy a second slot on the stack.
    if (payload.len == 0) return false;
    const buf: [*]u8 = @ptrCast(c.malloc(payload.len) orelse return false);
    defer c.free(buf);
    const bytes = decode(payload, buf[0..payload.len]) orelse return false;
    // DSSE signs the original bytes and media type. No JSON reserialization
    // or string terminator enters the digest.
    const media_type = "application/vnd.in-toto+json";
    var storage: [96]u8 = undefined;
    const prefix = std.fmt.bufPrint(&storage, "DSSEv1 {d} {s} {d} ", .{
        media_type.len, media_type, bytes.len,
    }) catch return false;
    const inputs = [_][*]const u8{ prefix.ptr, bytes.ptr };
    const lengths = [_]usize{ prefix.len, bytes.len };
    var digest: [32]u8 = undefined;
    return rhun_sha256_parts(&inputs, &lengths, inputs.len, &digest) and
        signature(key, sig, &digest) and statement(assets, bytes, source, commit, ref, bad_row);
}

const BuildProof = struct {
    key: Bytes,
    sig: Bytes,
    digest: [32]u8,
    failed: *bool,
};

fn verifyRange(items: *const anyopaque, begin: usize, end: usize) callconv(.c) bool {
    const proofs: [*]const BuildProof = @ptrCast(@alignCast(items));
    for (proofs[begin..end]) |*proof| {
        if (!signature(proof.key, proof.sig, &proof.digest)) {
            proof.failed.* = true;
            return false;
        }
    }
    return true;
}

// Only a failure attributable to a particular distribution sets bad_row.
// Indices are zero-based and never expose proof fields or URL text.
pub fn verify(r: *a.Release, bad_row: ?*?usize) bool {
    if (bad_row) |out| out.* = null;
    if (r.proof == null or r.count == 0 or r.count > r.assets.len) return false;
    const proof = mem.span(r.proof);
    if (proof.len >= a.SLOT) return false;
    var fields = mem.splitScalar(u8, proof, ' ');
    if (!mem.eql(u8, fields.next() orelse return false, "@github-v1")) return false;
    const source = fields.next() orelse return false;
    const commit = fields.next() orelse return false;
    var repo = Cursor{ .rest = source };
    if (source.len >= r.source.len or repo.field(names).len == 0 or !repo.take("/") or
        repo.field(names).len == 0 or repo.rest.len != 0 or
        commit.len != 40 or mem.findNone(u8, commit, hex) != null) return false;
    const next = fields.next() orelse return false;
    const explicit = mem.startsWith(u8, next, "refs/");
    const ref = if (explicit) next else "refs/heads/main";
    const prefix = "refs/tags/";
    if (ref.len >= r.publishing_ref.len or (!mem.eql(u8, ref, "refs/heads/main") and
        !(mem.startsWith(u8, ref, prefix) and @import("immutable.zig").matchesVersion(ref[prefix.len..], mem.sliceTo(&r.version, 0))))) return false;
    const key = if (explicit) fields.next() orelse return false else next;
    const sig = fields.next() orelse return false;
    const payload = fields.next() orelse return false;
    const assets = r.assets[0..r.count];
    if (!publication(assets, source, commit, ref, key, sig, payload, bad_row)) return false;
    var proofs: [a.MAX_ASSETS]BuildProof = undefined;
    var failed: [a.MAX_ASSETS]bool = @splat(false);
    for (assets, proofs[0..assets.len], 0..) |*asset, *row, i| {
        _ = std.fmt.hexToBytes(&row.digest, asset.sha[0..64]) catch return rejectRow(bad_row, i);
        row.key = fields.next() orelse return rejectRow(bad_row, i);
        row.sig = fields.next() orelse return rejectRow(bad_row, i);
        row.failed = &failed[i];
    }
    if (fields.next() != null) return false;
    // Workers own disjoint rows and join before we select the first failure
    // in descriptor order, independent of which worker finished first.
    if (!rhun_verify_batch(&proofs, assets.len, verifyRange)) {
        if (mem.findScalar(bool, failed[0..assets.len], true)) |i| return rejectRow(bad_row, i);
        return false;
    }
    @memcpy(r.publishing_ref[0..ref.len], ref);
    r.publishing_ref[ref.len] = 0;
    @memcpy(r.source[0..source.len], source);
    r.source[source.len] = 0;
    @memcpy(r.commit[0..commit.len], commit);
    r.commit[commit.len] = 0;
    return true;
}

test "only canonical padded base64 is accepted" {
    var buf: [3]u8 = undefined;
    try std.testing.expectEqualStrings("x", decode("eA==", &buf).?);
    try std.testing.expectEqualStrings("xx", decode("eHg=", &buf).?);
    try std.testing.expectEqualStrings("xxx", decode("eHh4", &buf).?);
    for ([_]Bytes{ "", "eA", "eB==", "eHh=", "====", "eA=\n", "eHh4eA==" }) |bad| {
        try std.testing.expect(decode(bad, &buf) == null);
    }
}

test "offline statement binds repository, commit and every subject in strict order" {
    const repo = "owner/repo";
    const commit = "a" ** 40;
    const sha = "1" ** 64;
    const first = "{\"name\":\"app.zip\",\"digest\":{\"sha256\":\"" ++ sha ++ "\"}}";
    const second = "{\"name\":\"src.zip\",\"digest\":{\"sha256\":\"" ++ sha ++ "\"}}";
    const start = "{\"_type\":\"https://in-toto.io/Statement/v1\",\"subject\":[";
    const end =
        \\],"predicateType":"https://slsa.dev/provenance/v1","predicate":{"buildDefinition":{"buildType":"https://actions.github.io/buildtypes/workflow/v1","externalParameters":{"workflow":{"ref":"refs/heads/main","repository":"https://github.com/owner/repo","path":".github/workflows/publish.yml"}},"internalParameters":{"github":{"event_name":"push","repository_id":"1","repository_owner_id":"2","runner_environment":"github-hosted"}},"resolvedDependencies":[{"uri":"git+https://github.com/owner/repo@refs/heads/main","digest":{"gitCommit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]},"runDetails":{"builder":{"id":"https://github.com/owner/repo/.github/workflows/build.yml@refs/heads/main"},"metadata":{"invocationId":"https://github.com/owner/repo/actions/runs/123/attempts/1"}}}}
    ;
    const valid = start ++ first ++ "," ++ second ++ end;
    var assets: [2]a.Asset = undefined;
    @memset(mem.asBytes(&assets), 0);
    @memcpy(assets[0].url[0.."https://example.org/app.zip".len], "https://example.org/app.zip");
    @memcpy(assets[1].url[0.."https://example.org/src.zip".len], "https://example.org/src.zip");
    for (&assets) |*asset| @memcpy(asset.sha[0..64], sha);
    const expect = std.testing.expect;
    try expect(statement(&assets, valid, repo, commit, "refs/heads/main", null));
    const tag = "refs/tags/v1.2";
    const tagged = try mem.replaceOwned(u8, std.testing.allocator, valid, "refs/heads/main", tag);
    defer std.testing.allocator.free(tagged);
    try expect(statement(&assets, tagged, repo, commit, tag, null));
    try expect(!statement(&assets, tagged, repo, commit, "refs/heads/main", null));
    try expect(statement(assets[0..1], valid, repo, commit, "refs/heads/main", null));
    try expect(!statement(&assets, valid, "owner/other", commit, "refs/heads/main", null));
    try expect(!statement(&assets, valid, repo, "b" ** 40, "refs/heads/main", null));
    try expect(!statement(&assets, start ++ first ++ end, repo, commit, "refs/heads/main", null));
    try expect(!statement(&assets, start ++ second ++ "," ++ first ++ end, repo, commit, "refs/heads/main", null));
    try expect(!statement(&assets, start ++ first ++ "," ++ first ++ "," ++ second ++ end, repo, commit, "refs/heads/main", null));
    try expect(!statement(&assets, valid ++ "\x00", repo, commit, "refs/heads/main", null));
    for (0..valid.len) |n| try expect(!statement(&assets, valid[0..n], repo, commit, "refs/heads/main", null));

    const rows = try std.testing.allocator.alloc(a.Asset, a.MAX_ASSETS);
    defer std.testing.allocator.free(rows);
    @memset(rows, assets[0]);
    rows[rows.len - 1] = assets[1];
    var bad: ?usize = null;
    try expect(statement(rows, valid, repo, commit, "refs/heads/main", &bad));
    try expect(!statement(rows, start ++ first ++ end, repo, commit, "refs/heads/main", &bad));
    try expect(bad == rows.len - 1);
    bad = null;
    rows[rows.len - 1].sha[0] = '2';
    try expect(!statement(rows, valid ++ "trailing", repo, commit, "refs/heads/main", &bad));
    try expect(bad == null);
    try expect(!statement(rows, valid, repo, commit, "refs/heads/main", &bad));
    try expect(bad == rows.len - 1);
}
