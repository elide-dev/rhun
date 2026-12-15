//! GitHub's immutable release statement is independent of workflow SLSA.
//! Both sources use the same verifier. The signed descriptor can set the
//! expected origin for custom mirrors. A sidecar can only prove the GitHub
//! browser URLs already in the descriptor.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const signature = @import("github_signature.zig");
const mem = std.mem;
const Bytes = []const u8;
const invalid = error.InvalidReleaseAttestation;
const max_bundle = 512 << 10;
const predicate = "https://in-toto.io/attestation/release/v0.2";
const names = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+";
const hex = "0123456789abcdef";

extern fn rhun_release_inflate([*]u8, c_uint, [*]u8, c_uint) c_uint;

const Bundle = struct {
    mediaType: Bytes,
    verificationMaterial: struct {
        certificate: struct { rawBytes: Bytes },
        timestampVerificationData: struct { rfc3161Timestamps: [1]struct { signedTimestamp: Bytes } },
    },
    dsseEnvelope: struct {
        payload: Bytes,
        payloadType: Bytes,
        signatures: [1]struct { sig: Bytes, keyid: Bytes = "" },
    },
};

const Subject = struct {
    name: Bytes = "",
    uri: Bytes = "",
    digest: struct { sha256: Bytes = "", sha1: Bytes = "" },

    fn less(_: void, lhs: Subject, rhs: Subject) bool {
        return mem.order(u8, lhs.name, rhs.name) == .lt;
    }
};

const Origin = struct { repository: Bytes, tag: Bytes };

// GitHub's profile requires only strings, records and arrays. Borrow plain
// strings from the original buffer and reject duplicate or unknown fields,
// escapes and numeric arrays (the generic Zig JSON codec also accepts those
// as byte strings and needs extended-precision floating point to parse them).
fn value(comptime T: type, scanner: *std.json.Scanner, allocator: mem.Allocator) !T {
    const first = try scanner.next();
    if (T == Bytes) return if (first == .string) first.string else invalid;
    if (T == []Subject) {
        if (first != .array_begin) return invalid;
        var rows: std.ArrayList(Subject) = .empty;
        while (try scanner.peekNextTokenType() != .array_end) {
            try rows.append(allocator, try value(Subject, scanner, allocator));
        }
        _ = try scanner.next();
        return rows.items;
    }
    var result: T = undefined;
    if (@typeInfo(T) == .array) {
        if (first != .array_begin) return invalid;
        for (&result) |*item| item.* = try value(@TypeOf(item.*), scanner, allocator);
        if (try scanner.next() != .array_end) return invalid;
        return result;
    }
    if (first != .object_begin) return invalid;
    const fields = std.meta.fields(T);
    var seen: [fields.len]bool = @splat(false);
    while (true) {
        const key = try scanner.next();
        if (key == .object_end) break;
        if (key != .string) return invalid;
        inline for (fields, 0..) |field, i| {
            if (eq(key.string, field.name)) {
                if (seen[i]) return invalid;
                seen[i] = true;
                @field(result, field.name) = try value(field.type, scanner, allocator);
                break;
            }
        } else return invalid;
    }
    inline for (fields, 0..) |field, i| {
        if (!seen[i]) @field(result, field.name) = field.defaultValue() orelse return invalid;
    }
    return result;
}

fn parse(comptime T: type, allocator: mem.Allocator, input: Bytes) !T {
    var scanner = std.json.Scanner.initCompleteInput(allocator, input);
    defer scanner.deinit();
    const result = try value(T, &scanner, allocator);
    if (try scanner.next() != .end_of_document) return invalid;
    return result;
}

const Statement = struct {
    _type: Bytes,
    predicateType: Bytes,
    predicate: struct {
        databaseId: Bytes,
        ownerId: Bytes,
        packageId: Bytes,
        repositoryId: Bytes,
        purl: Bytes,
        repository: Bytes,
        tag: Bytes,
    },
    subject: []Subject,
};

const Identity = struct { repository: Bytes, tag: Bytes, commit: Bytes, issuer: Bytes, identity: Bytes, predicate_type: Bytes };
pub fn identity(r: *const a.Release) ?Identity {
    if (r.release_repository[0] == 0) return null;
    return .{
        .repository = mem.sliceTo(&r.release_repository, 0),
        .tag = mem.sliceTo(&r.release_tag, 0),
        .commit = mem.sliceTo(&r.release_commit, 0),
        .issuer = signature.issuer,
        .identity = signature.identity,
        .predicate_type = predicate,
    };
}

fn eq(lhs: Bytes, rhs: Bytes) bool {
    return mem.eql(u8, lhs, rhs);
}

fn filename(asset: *const a.Asset) Bytes {
    const url = mem.sliceTo(&asset.url, 0);
    const path = url[0 .. mem.findAny(u8, url, "?#") orelse url.len];
    const slash = mem.findScalarLast(u8, path, '/') orelse return "";
    return path[slash + 1 ..];
}

const NamedDigest = struct { name: Bytes, sha256: Bytes };
pub fn subject(asset: *const a.Asset) ?NamedDigest {
    if (!asset.release_subject) return null;
    return .{ .name = filename(asset), .sha256 = mem.sliceTo(&asset.sha, 0) };
}

pub fn selected(plan: *const a.Plan) bool {
    if (plan.app.release[0].release_repository[0] == 0) return true;
    const base = subject(plan.app.asset) orelse return false;
    for (plan.components[0..plan.component_count], 0..) |component, i| {
        const item = subject(component) orelse return false;
        if (eq(base.name, item.name)) return false;
        for (plan.components[0..i]) |previous| if (eq(filename(previous), item.name)) return false;
    }
    return true;
}

fn validName(name: Bytes) bool {
    return name.len != 0 and !eq(name, ".") and !eq(name, "..") and mem.findNone(u8, name, names) == null;
}

fn originMatches(asset: *const a.Asset, origin: Origin, embedded_policy: bool) bool {
    var matched = embedded_policy;
    const name = filename(asset);
    var buf: [1024]u8 = undefined;
    const expected = std.fmt.bufPrint(&buf, "https://github.com/{s}/releases/download/{s}/{s}", .{ origin.repository, origin.tag, name }) catch return false;
    for ([_]Bytes{ mem.sliceTo(&asset.url, 0), mem.sliceTo(&asset.github, 0) }) |url| {
        if (std.ascii.startsWithIgnoreCase(url, "https://github.com/")) {
            if (!eq(url, expected)) return false;
            matched = true;
        } else if (std.ascii.startsWithIgnoreCase(url, "https://api.github.com/")) {
            var prefix: [256]u8 = undefined;
            const path = std.fmt.bufPrint(&prefix, "https://api.github.com/repos/{s}/releases/assets/", .{origin.repository}) catch return false;
            if (!mem.startsWith(u8, url, path)) return false;
        }
    }
    return matched;
}

fn bind(r: *a.Release, statement: Statement, expected: ?Origin) !void {
    const p = statement.predicate;
    const repo = p.repository;
    const tag = p.tag;
    const version = mem.sliceTo(&r.version, 0);
    if (!eq(statement._type, "https://in-toto.io/Statement/v1") or !eq(statement.predicateType, predicate) or
        repo.len >= r.release_repository.len or tag.len >= r.release_tag.len or !validName(tag) or
        !(eq(tag, version) or (tag[0] == 'v' and eq(tag[1..], version)))) return invalid;
    const slash = mem.findScalar(u8, repo, '/') orelse return invalid;
    if (!validName(repo[0..slash]) or !validName(repo[slash + 1 ..])) return invalid;
    if (expected) |origin| {
        if (!eq(repo, origin.repository) or !eq(tag, origin.tag)) return invalid;
    }
    for ([_]Bytes{ p.databaseId, p.ownerId, p.repositoryId }) |id| {
        if (id.len == 0 or mem.findNone(u8, id, "0123456789") != null) return invalid;
    }
    var buf: [320]u8 = undefined;
    const purl = try std.fmt.bufPrint(&buf, "pkg:github/{s}@{s}", .{ repo, tag });
    if (!eq(p.packageId, p.repositoryId) or !eq(p.purl, purl) or statement.subject.len < 2) return invalid;
    // The release URI has no name. Sort it first, so duplicate names can
    // be rejected in one pass regardless of the order GitHub supplied.
    std.sort.heap(Subject, statement.subject, {}, Subject.less);
    const ref = statement.subject[0];
    const commit = ref.digest.sha1;
    if (ref.name.len != 0 or !eq(ref.uri, purl) or ref.digest.sha256.len != 0 or
        commit.len != 40 or mem.findNone(u8, commit, hex) != null) return invalid;

    // Reject conflicts even on an asset that was not selected.
    const assets = r.assets[0..r.count];
    var matched: [@typeInfo(@FieldType(a.Release, "assets")).array.len]bool = @splat(false);
    const published = statement.subject[1..];
    var previous: Bytes = "";
    for (published) |entry| {
        const digest = entry.digest.sha256;
        if (!validName(entry.name) or entry.uri.len != 0 or eq(entry.name, previous) or
            entry.digest.sha1.len != 0 or digest.len != 64 or mem.findNone(u8, digest, hex) != null) return invalid;
        previous = entry.name;
        for (assets, 0..) |*asset, i| {
            if (!asset.blake3 and eq(mem.sliceTo(&asset.sha, 0), digest) and eq(filename(asset), entry.name) and
                originMatches(asset, .{ .repository = repo, .tag = tag }, expected != null)) matched[i] = true;
        }
    }
    // Embedded evidence is part of the descriptor itself. Check every row
    // here, including variants that this machine cannot install.
    if (expected != null and mem.findScalar(bool, matched[0..assets.len], false) != null) return invalid;
    for (assets, 0..) |*asset, i| asset.release_subject = matched[i];
    @memcpy(r.release_repository[0..repo.len], repo);
    @memcpy(r.release_tag[0..tag.len], tag);
    @memcpy(r.release_commit[0..commit.len], commit);
}

fn verify(r: *a.Release, input: Bytes, expected: ?Origin) !void {
    // The input, JSON parser and base64 decoding all have fixed ceilings.
    const capacity = 8 * max_bundle;
    const scratch: [*]u8 = @ptrCast(c.malloc(capacity) orelse return invalid);
    defer c.free(scratch);
    var arena = std.heap.FixedBufferAllocator.init(scratch[0..capacity]);
    const allocator = arena.allocator();
    const bundle = try parse(Bundle, allocator, input);
    const dsse = bundle.dsseEnvelope;
    const material = bundle.verificationMaterial;
    if (!eq(bundle.mediaType, "application/vnd.dev.sigstore.bundle.v0.3+json") or
        !eq(dsse.payloadType, signature.media_type) or dsse.signatures[0].keyid.len != 0) return invalid;
    const bytes = try signature.decode(dsse.payload, try allocator.alloc(u8, dsse.payload.len));
    try signature.verify(bytes, material.certificate.rawBytes, dsse.signatures[0].sig, material.timestampVerificationData.rfc3161Timestamps[0].signedTimestamp);
    const statement = try parse(Statement, allocator, bytes);
    try bind(r, statement, expected);
}

pub fn embedded(r: *a.Release) !void {
    var fields = mem.splitScalar(u8, mem.span(r.release_bundle), ' ');
    const origin: Origin = .{
        .repository = fields.next() orelse return invalid,
        .tag = fields.next() orelse return invalid,
    };
    const contents = fields.rest();
    if (!mem.startsWith(u8, contents, "zlib:")) return verify(r, contents, origin);
    // Large release statements may exceed the descriptor slot even before
    // adding its own distributions. Accept one bounded zlib stream only.
    var compressed: [a.SLOT]u8 = undefined;
    const stream = try signature.decode(contents[5..], &compressed);
    const data: [*]u8 = @ptrCast(c.malloc(max_bundle) orelse return invalid);
    defer c.free(data);
    const size = rhun_release_inflate(&compressed, @intCast(stream.len), data, max_bundle);
    if (size == 0) return invalid;
    try verify(r, data[0..size], origin);
}

pub fn load(r: *a.Release, path: [*c]const u8) !void {
    if (r.release_repository[0] != 0) return invalid;
    const file = c.fopen(path, "rb") orelse return invalid;
    defer _ = c.fclose(file);
    const data: [*]u8 = @ptrCast(c.malloc(max_bundle + 1) orelse return invalid);
    defer c.free(data);
    const n = c.fread(data, 1, max_bundle + 1, file);
    if (n == 0 or n > max_bundle or c.ferror(file) != 0) return invalid;
    try verify(r, data[0..n], null);
}

test "GitHub release identity and each named SHA-256 must match exactly" {
    const expect = std.testing.expect;
    const origin = Origin{ .repository = "owner/tool", .tag = "v1" };
    const uri = "pkg:github/owner/tool@v1";
    const sha = "a" ** 64;
    const ref = Subject{ .uri = uri, .digest = .{ .sha1 = "b" ** 40 } };
    const item = Subject{ .name = "tool.zip", .digest = .{ .sha256 = sha } };
    const extra = Subject{ .name = "extra.tzst", .digest = .{ .sha256 = sha } };
    var subjects = [_]Subject{ item, ref, extra };
    var statement = Statement{
        ._type = "https://in-toto.io/Statement/v1",
        .predicateType = predicate,
        .predicate = .{
            .databaseId = "2",
            .ownerId = "3",
            .repositoryId = "4",
            .packageId = "4",
            .purl = uri,
            .repository = origin.repository,
            .tag = origin.tag,
        },
        .subject = &subjects,
    };
    var r = mem.zeroes(a.Release);
    r.version[0] = '1';
    r.count = 2;
    const prefix = "https://github.com/owner/tool/releases/download/v1/";
    for ([_]Bytes{ prefix ++ "tool.zip", prefix ++ "extra.tzst" }, 0..) |url, i| {
        @memcpy(r.assets[i].url[0..url.len], url);
        @memcpy(r.assets[i].sha[0..sha.len], sha);
    }
    var plan = mem.zeroes(a.Plan);
    plan.app.release = &r;
    plan.app.asset = &r.assets[0];
    plan.components[0] = &r.assets[1];
    plan.component_count = 1;

    try bind(&r, statement, origin);
    try expect(selected(&plan));
    try expect(eq(subject(&r.assets[0]).?.name, "tool.zip"));
    try expect(eq(identity(&r).?.commit, "b" ** 40));
    plan.components[0] = &r.assets[0];
    try expect(!selected(&plan));
    plan.components[0] = &r.assets[1];

    for ([_][3]Subject{
        .{ ref, item, item },                                                          .{ ref, extra, extra },                                                     .{ ref, item, ref },
        .{ ref, item, .{ .name = "extra.tzst", .digest = .{ .sha256 = "f" ** 64 } } }, .{ ref, item, .{ .name = "../extra.tzst", .digest = .{ .sha256 = sha } } },
    }) |bad| {
        subjects = bad;
        try std.testing.expectError(invalid, bind(&r, statement, origin));
    }
    subjects = .{ ref, item, extra };
    statement.subject = subjects[0..2];
    try bind(&r, statement, null);
    try expect(!selected(&plan));
    plan.component_count = 0;
    try expect(selected(&plan));
    try std.testing.expectError(invalid, bind(&r, statement, origin));
    statement.predicateType = "https://slsa.dev/provenance/v1";
    try std.testing.expectError(invalid, bind(&r, statement, null));
}

test "release JSON schema rejects unknown, missing and duplicate fields and trailing bytes" {
    const Field = struct { name: Bytes };
    var storage: [512]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = arena.allocator();
    const valid = "{\"name\":\"asset\"}";
    try std.testing.expectEqualStrings("asset", (try parse(Field, allocator, valid)).name);
    for ([_]Bytes{ "{}", "{\"name\":\"a\",\"name\":\"b\"}", "{\"name\":[65]}", "{\"name\":\"a\",\"extra\":\"b\"}", valid ++ valid, valid ++ "\x00" }) |bad| {
        if (parse(Field, allocator, bad)) |_| return error.ExpectedRejection else |_| {}
    }
}
