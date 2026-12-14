const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const b = @import("builder.zig");
const Str = [*c]const u8;
const die = a.die;
const eq = c.eq;
const marker = "Rhun-mac-v1-f372fcb7c9284b859aa3";
pub const Payload = extern struct {
    marker: [40]u8,
    cfg: a.Config,
    size: u64,
    image: [6 << 20]u8,
};
comptime {
    if (@offsetOf(Payload, "image") != 656) @compileError("macOS payload layout changed");
}
extern fn rhun_apple_template([*]u8, *usize) bool;
extern const apple_sign: u8;
extern fn asprintf(*Str, Str, ...) c_int;

fn customize(cfg: *const a.Config, image: []const u8) []u8 {
    const buffer = b.allocate(a.MAX_IMAGE);
    var len = buffer.len;
    if (!rhun_apple_template(buffer.ptr, &len)) die("cannot unpack macOS template");
    const out = buffer[0..len];
    if (image.len > @sizeOf(@FieldType(Payload, "image"))) die("signed release exceeds macOS slot");
    var patches: usize = 0;
    var pos: usize = 0;
    while (std.mem.findPos(u8, out, pos, marker ++ "\x00")) |i| {
        if (i % @alignOf(Payload) != 0) die("misaligned macOS slot");
        if (len - i < @sizeOf(Payload)) die("truncated macOS slot");
        pos = i + @sizeOf(Payload);
        if (!std.mem.allEqual(u8, out[i + marker.len + 1 .. pos], 0)) die("invalid macOS slot");
        const p: *Payload = @ptrCast(@alignCast(out[i..].ptr));
        p.cfg = cfg.*;
        p.size = image.len;
        @memcpy(p.image[0..image.len], image);
        patches += 1;
    }
    if (patches != 2) die("expected a Universal 2 installer");
    return out;
}
fn package(input: Str, output: Str, id: Str, identity: Str, profile: Str) c_int {
    const args = [_]Str{ "/bin/sh", "-c", &apple_sign, "installer", input, output, id, identity, profile, null };
    var env = [_]Str{ "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C", null, null, null, null, null };
    var n: usize = 2;
    defer for (env[2..n]) |s| c.free(@constCast(s));
    for ([_]Str{ "HOME", "USER", "LOGNAME", "TMPDIR" }) |key| {
        const value = c.getenv(key);
        if (value == null) continue;
        if (asprintf(&env[n], "%s=%s", key, value) < 0) return 1;
        n += 1;
    }
    return b.spawn(&args, &env);
}
pub fn build(args: []const [*c]u8, cfg: *const a.Config, image: []const u8, r: *const a.Release) c_int {
    const output = args[4];
    const raw = args.len == 6 and eq(args[5], "--unsigned");
    const local = args.len == 8 and eq(args[7], "--ad-hoc");
    const production = args.len == 11 and eq(args[7], "--identity") and eq(args[9], "--notary-profile") and !eq(args[8], "-") and !eq(args[10], "-");
    if (!raw and ((!local and !production) or !eq(args[5], "--id"))) die("expected --unsigned or --id BUNDLE_ID followed by --ad-hoc or --identity NAME --notary-profile PROFILE");
    if (!raw and !c.isXnu()) die("macOS signing requires a Mac with Xcode");
    for (r.assets[0..r.count]) |*asset| {
        if (eq(&asset.os, "macos")) break;
    } else die("no macOS distribution in signed release");
    const data = customize(cfg, image);
    defer c.free(data.ptr);
    if (raw) {
        if (!b.writeNew(output, data, 0o600)) die("cannot write unsigned Mach-O (already exists?)");
        _ = c.puts("Unsigned Mach-O for signing only. Do not distribute.");
        return 0;
    }
    var dir = "/tmp/rhun-mac-XXXXXX".* ++ .{0};
    var input: [64]u8 = undefined;
    if (c.mkdtemp(&dir) == null) die("cannot create private macOS staging directory");
    _ = c.snprintf(&input, input.len, "%s/Installer", &dir);
    const saved = b.writeNew(&input, data, 0o600);
    const status = if (saved) package(&input, output, args[6], if (local) "-" else args[8], if (local) "-" else args[10]) else 1;
    const clean = !saved or c.unlink(&input) == 0;
    if (c.rmdir(&dir) != 0 or !clean) die("cannot clean up macOS staging directory");
    if (status != 0) die("macOS packaging failed");
    _ = c.printf("%s %s | %s | %s\n", &r.name, &r.version, if (local) @as(Str, "ad hoc (local testing only)") else @as(Str, "Developer ID + notarized"), output);
    return 0;
}
