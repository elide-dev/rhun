//! Signed APE templates accepted by this builder. Remove a revoked record
//! here. No value supplied by an installer or caller can add another pin.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const mem = std.mem;
const Bytes = []const u8;
const die = a.die;
const width = @sizeOf(a.Config);
extern fn mbedtls_sha256([*]const u8, usize, [*]u8, c_int) c_int;
extern fn rhun_sha256_parts([*]const [*]const u8, [*]const usize, usize, [*]u8) bool;

const common = [_]Bytes{ "plan-json", "require-attestation", "require-sandbox", "install-digest", "sha256", "zip", "tgz", "txz" };
const eight = common ++ [_]Bytes{ "tzst", "github", "github-actions", "tool-cache", "events" };
const nine = eight ++ [_]Bytes{ "blake3", "component-digest", "release-bundle", "require-release-attestation", "expect-release", "strict-ci", "allow-origin" };

const ten = nine ++ [_]Bytes{ "only-base", "requires" };
const Record = struct {
    stage_version: Bytes,
    stage_bytes: usize,
    key_offsets: [2]usize,
    template_sha256: Bytes,
    builder_sha256: ?Bytes = null,
    capabilities: []const Bytes,
    event_schemas: []const u32,

    fn supports(self: Record, feature: Bytes) bool {
        for (self.capabilities) |enabled| if (mem.eql(u8, enabled, feature)) return true;
        return false;
    }
};

// Oldest to newest. These are the original signed-stage.exe bytes before
// personalization, extracted from the exact published rhun.exe files.
// tests/stages.py checks the records using freshly signed installers.
const historical = [_]Record{
    .{
        .stage_version = "0.7",
        .stage_bytes = 4686047,
        .key_offsets = .{ 2316384, 4416728 },
        .template_sha256 = "d0d72e4c0c1704e6bbd3e1a13b90de8386dbcc88eb2f4eb3adab715a963241af",
        .builder_sha256 = "cba6b99e640a70edeecb55bb801badc95475cfd1366f051a58c2ae59485a7eb9",
        .capabilities = &common,
        .event_schemas = &.{},
    },
    .{
        .stage_version = "0.8",
        .stage_bytes = 5293769,
        .key_offsets = .{ 2636384, 4956544 },
        .template_sha256 = "bf5ce5838220004754d6a5440d09eda7085a59ca6edb7135e597bb1537ab3414",
        .builder_sha256 = "045071e7caf607c439628c8620c4afe554f03a75eca9ddf15e894cfd0b8d0a44",
        .capabilities = &eight,
        .event_schemas = &.{1},
    },
    .{
        .stage_version = "0.9",
        .stage_bytes = 5670113,
        .key_offsets = .{ 2861216, 5325584 },
        .template_sha256 = "d52eabf93a5a0d581b17c05255592d85d8b3518b3377a514bd2d116bc6c2cfcc",
        .builder_sha256 = "d26e64f0295a6338da3cf587bc0b182c6b4bff3e4d24c7ce9c4d8301f593f7f5",
        .capabilities = &nine,
        .event_schemas = &.{ 1, 2 },
    },
    .{
        .stage_version = "0.10",
        .stage_bytes = 5691644,
        .key_offsets = .{ 2874080, 5346256 },
        .template_sha256 = "3ea20e1a10d23db9c7ffc0a2604954b9247d8f6c83acb527d011c83d8ae8248c",
        .builder_sha256 = "20e5074ca0a291e9145091e0b0bc8118192d29d52c054c979b45667c1f7c2450",
        .capabilities = &ten,
        .event_schemas = &.{ 1, 2 },
    },
};
const current = historical.len;
const Catalog = [current + 1]Record;

pub fn emptyConfig() a.Config {
    var cfg = mem.zeroes(a.Config);
    @memcpy(cfg.stamp[0..a.STAMP.len], a.STAMP);
    return cfg;
}

// Offsets come exclusively from the trusted template, never from input.
pub fn offsets(base: Bytes) [2]usize {
    const blank = emptyConfig();
    var slots: [2]usize = undefined;
    var offset: usize = 0;
    for (&slots) |*slot| {
        const pos = mem.findPos(u8, base, offset, a.STAMP ++ "\x00") orelse die("missing key slot");
        offset = pos + width;
        if (offset > base.len or !mem.eql(u8, base[pos..offset], mem.asBytes(&blank))) die("invalid key slot");
        slot.* = pos;
    }
    if (mem.findPos(u8, base, offset, a.STAMP ++ "\x00") != null) die("unexpected key slot");
    return slots;
}

fn hash(bytes: Bytes) [64]u8 {
    var digest: [32]u8 = undefined;
    if (mbedtls_sha256(bytes.ptr, bytes.len, &digest, 0) != 0) die("stage SHA-256 failed");
    return std.fmt.bytesToHex(digest, .lower);
}

fn catalog(base: Bytes, pin: Bytes) Catalog {
    return historical ++ [1]Record{.{
        .stage_version = "0.11",
        .stage_bytes = base.len,
        .key_offsets = offsets(base),
        .template_sha256 = pin,
        .capabilities = &(ten ++ [_]Bytes{"chunks-sha256"}),
        .event_schemas = &.{ 1, 2 },
    }};
}

fn print(value: anytype) void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(value, .{}, &writer) catch die("cannot encode stage metadata");
    writer.writeByte('\n') catch die("stage metadata too long");
    const bytes = writer.buffered();
    if (c.fwrite(bytes.ptr, 1, bytes.len, c.stdout()) != bytes.len or c.fflush(c.stdout()) != 0)
        die("cannot write stage metadata");
}

pub fn manifest(base: Bytes) void {
    const pin = hash(base);
    print(.{ .v = 1, .stages = catalog(base, &pin) });
}

const Policy = struct {
    allowed: [current + 1]bool = @splat(false),
    json: bool = false,
    current_policy: bool = false,
};

fn policy(records: *const Catalog, options: []const [*c]u8, run: bool) Policy {
    var result = Policy{};
    var explicit = false;
    var i: usize = 0;
    while (i < options.len) : (i += 1) {
        const arg = c.span(options[i]);
        if (mem.eql(u8, arg, "--json") and !run and !result.json) {
            result.json = true;
            continue;
        }
        if (mem.eql(u8, arg, "--current-policy") and run and !result.current_policy) {
            result.current_policy = true;
            continue;
        }
        const flag = mem.sliceTo(arg, '=');
        const minimum = mem.eql(u8, flag, "--min-stage");
        if (explicit or (!minimum and !mem.eql(u8, flag, "--trusted-stages"))) die("invalid stage verification options");
        explicit = true;
        const value = if (flag.len < arg.len) arg[flag.len + 1 ..] else blk: {
            i += 1;
            if (i >= options.len) die("missing stage policy");
            break :blk c.span(options[i]);
        };
        var names = mem.splitScalar(u8, value, ',');
        while (names.next()) |name| {
            if (minimum and names.peek() != null) die("expected one minimum stage");
            for (records, 0..) |record, index| {
                if (mem.eql(u8, name, record.stage_version) or (index == current and mem.eql(u8, name, "current")) or
                    (!minimum and mem.startsWith(u8, name, "sha256:") and mem.eql(u8, name[7..], record.template_sha256)))
                {
                    if (result.allowed[index]) die("duplicate trusted stage");
                    if (minimum) @memset(result.allowed[index..], true) else result.allowed[index] = true;
                    break;
                }
            } else die("unknown or revoked stage");
        }
    }
    if (!explicit) result.allowed[current] = true;
    return result;
}

// Validate both complete slots against the independent key before replacing
// them in the digest input. No executable bytes ever change in memory.
fn matches(record: Record, data: Bytes, cfg: *a.Config, template: ?Bytes) bool {
    if (data.len <= record.stage_bytes) return false;
    cfg.length = record.stage_bytes;
    const bytes = data[0..record.stage_bytes];
    for (record.key_offsets) |pos| {
        if (!mem.eql(u8, bytes[pos..][0..width], mem.asBytes(cfg))) return false;
    }
    const first, const second = record.key_offsets;
    if (template) |original| {
        // For the embedded template retain literal byte-for-byte comparison.
        return mem.eql(u8, bytes[0..first], original[0..first]) and
            mem.eql(u8, bytes[first + width .. second], original[first + width .. second]) and
            mem.eql(u8, bytes[second + width ..], original[second + width ..]);
    }
    const blank = emptyConfig();
    const pieces = [_]Bytes{ bytes[0..first], mem.asBytes(&blank), bytes[first + width .. second], mem.asBytes(&blank), bytes[second + width ..] };
    var pointers: [pieces.len][*]const u8 = undefined;
    var lengths: [pieces.len]usize = undefined;
    for (pieces, 0..) |piece, i| {
        pointers[i] = piece.ptr;
        lengths[i] = piece.len;
    }
    var digest: [32]u8 = undefined;
    if (!rhun_sha256_parts(&pointers, &lengths, pieces.len, &digest)) die("stage SHA-256 failed");
    return mem.eql(u8, record.template_sha256, &std.fmt.bytesToHex(digest, .lower));
}

// inspect has authenticated the canonical first ZIP entry and parsed its
// contents. Keep the older descriptor limits even under --current-policy.
fn legacyDescriptor(record: Record, data: Bytes, release: *const a.Release) void {
    const size = mem.readInt(u32, data[record.stage_bytes + 18 ..][0..4], .little);
    for (release.assets[0..release.count]) |*asset| {
        if (asset.chunk_start != 0) die("descriptor requires a newer stage");
    }
    if (record.supports("requires")) return;
    if (release.rule_count != 0 or size >= 128 << 10) die("descriptor requires a newer stage");
    if (record.supports("component-digest")) return;
    if (size >= 32768 or release.count > 64 or release.release_repository[0] != 0) die("descriptor requires a newer stage");
    for (release.assets[0..release.count]) |*asset| {
        if (asset.blake3 or (asset.github[0] != 0 and !record.supports("github")) or
            (c.eq(&asset.format, "tzst") and !record.supports("tzst"))) die("descriptor requires a newer stage");
    }
}

// A newer policy flag must never be interpreted as an older product variant.
fn compatible(record: Record, args: []const [*c]u8) void {
    var pinned = false;
    var components = false;
    for (args) |arg| {
        const full = c.span(arg);
        if (!mem.startsWith(u8, full, "--")) continue;
        const name = mem.sliceTo(full[2..], '=');
        if (mem.startsWith(u8, name, "with-")) components = true;
        if (mem.eql(u8, name, "install-digest")) pinned = true;
        if (@import("cli.zig").lookup(name) == null) continue;
        for (ten[common.len..]) |feature| {
            if (mem.eql(u8, feature, name) and !record.supports(feature)) die("installer option requires a newer stage");
        }
        if ((mem.eql(u8, name, "no-summary") and !record.supports("github-actions")) or
            (mem.eql(u8, name, "events") and !mem.eql(u8, full, "--events=jsonl") and !(record.event_schemas.len >= 2 and mem.eql(u8, full, "--events=jsonl-v2")))) die("installer option requires a newer stage");
    }
    // Older stages clear the base digest before choosing each overlay.
    if (pinned and components and !record.supports("component-digest"))
        die("pinned components require --current-policy with --strict-ci and --component-digest");
}

pub fn verify(base: Bytes, data: Bytes, cfg: *a.Config, release: *a.Release, options: []const [*c]u8, run: ?[]const [*c]u8) bool {
    // The default never needs a digest of the unpersonalized template.
    const pin = if (options.len != 0) hash(base) else @as([64]u8, @splat(0));
    const records = catalog(base, &pin);
    const request = policy(&records, options, run != null);
    for (records, 0..) |record, index| {
        if (!request.allowed[index] or !matches(record, data, cfg, if (index == current) base else null)) continue;
        // The complete personalized stage, signed descriptor and exact
        // envelope must pass the same checks. Verification failure is final.
        a.inspect(data.ptr, data.len, cfg, release);
        if (index != current) {
            legacyDescriptor(record, data, release);
            if (!request.current_policy) {
                if (run) |args| compatible(record, args);
            }
        }
        if (request.json) {
            const digest = hash(data[0..record.stage_bytes]);
            print(.{ .v = 1, .stage = record, .stage_sha256 = @as(Bytes, &digest) });
        } else if (run == null) _ = c.puts("Verified stage and OpenPGP signature");
        return request.current_policy;
    }
    die("installer differs from trusted stage or key");
}
