const std = @import("std");
const mem = std.mem;
const c = @import("libc.zig");
const a = @import("abi.zig");
const b = @import("builder.zig");
const Str = [*c]const u8;
const die = a.die;
extern const shell_template: u8;
extern const ps_template: u8;
extern fn mkdir(Str, c_uint) c_int;
extern fn mbedtls_sha256([*]const u8, usize, [*]u8, c_int) c_int;

fn component(part: []const u8) bool {
    if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) return false;
    for (part) |ch| if (!std.ascii.isAlphanumeric(ch) and mem.findScalar(u8, ".-_", ch) == null) return false;
    return true;
}
// These pieces enter single-quoted URLs in both shell languages.
fn location(out: *[1024]u8, base: Str, prefix: Str) void {
    const url = c.span(base);
    if (!mem.startsWith(u8, url, "https://") or url.len >= out.len) die("expected an HTTPS CDN base");
    const authority = mem.sliceTo(url[8..], '/');
    const host = mem.sliceTo(authority, ':');
    if (host.len < authority.len) {
        const port = authority[host.len + 1 ..];
        if (port.len == 0 or port.len > 5) die("invalid CDN port");
        var number: u32 = 0;
        for (port) |digit| {
            if (!std.ascii.isDigit(digit)) die("invalid CDN port");
            number = number * 10 + digit - '0';
        }
        if (number == 0 or number > 65535) die("invalid CDN port");
    }
    if (host.len == 0) die("invalid CDN host");
    for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-') die("invalid CDN host");
    const pre = if (c.eq(prefix, "-")) "" else mem.trimStart(u8, c.span(prefix), "/");
    const head = mem.trimEnd(u8, url, "/");
    const suffix = mem.trimEnd(u8, pre, "/");
    const n = head.len + @as(usize, @intFromBool(suffix.len > 0)) + suffix.len;
    if (n > 990) die("CDN path too long");
    @memcpy(out[0..head.len], head);
    if (suffix.len > 0) {
        out[head.len] = '/';
        @memcpy(out[head.len + 1 .. n], suffix);
    }
    out[n] = 0;
    if (n > 8 + authority.len) {
        var parts = mem.splitScalar(u8, out[9 + authority.len .. n], '/');
        while (parts.next()) |part| if (!component(part)) die("invalid CDN path component");
    }
}
var release: a.Release = std.mem.zeroes(a.Release);
fn filename(asset: *const a.Asset) []const u8 {
    const url = c.span(&asset.url);
    return url[(mem.findScalarLast(u8, url, '/') orelse die("missing CDN asset filename")) + 1 ..];
}
pub fn rewrite(base: Str, prefix: Str, data: []const u8, output: Str) void {
    var root: [1024]u8 = undefined;
    location(&root, base, prefix);
    if (data.len >= a.SLOT or mem.findScalar(u8, data, 0) != null) die("invalid descriptor");
    // Parsing borrows and mutates the input. Keep both full-sized copies
    // off the stack while verifying the original and rewritten proofs.
    const scratch = b.allocate(2 * a.SLOT);
    defer c.free(scratch.ptr);
    const text = scratch[0..a.SLOT];
    const seal = @import("seal.zig");
    const result = scratch[a.SLOT..][0 .. seal.max_descriptor + 1];
    @memcpy(text[0..data.len], data);
    text[data.len] = 0;
    a.parse_checked(text, &release);
    // Revalidate the rewritten proof and subject binding before publishing.
    var lines = mem.tokenizeScalar(u8, data, '\n');
    var index: usize = 0;
    var used: usize = 0;
    var mirror: ?*const a.Asset = null;
    while (lines.next()) |line| {
        var len: c_int = undefined;
        if (mem.startsWith(u8, line, "component ") or mem.startsWith(u8, line, "linux ") or mem.startsWith(u8, line, "macos ") or mem.startsWith(u8, line, "windows ")) {
            if (index == release.count) die("unexpected distribution");
            const e = &release.assets[index];
            const name = filename(e);
            if (!component(name)) die("CDN assets require portable filenames");
            for (release.assets[0..index]) |*prior| {
                if (mem.eql(u8, name, filename(prior)) and (e.size != prior.size or e.blake3 != prior.blake3 or !c.eq(&e.sha, &prior.sha))) die("conflicting CDN asset filenames");
            }
            if (e.github[0] == 0 and @import("github.zig").kind(c.span(&e.url)) == .browser) mirror = e;
            index += 1;
            const start = mem.find(u8, line, c.span(&e.url)) orelse die("missing distribution URL");
            len = c.snprintf(result[used..].ptr, result.len - used, "%.*s%s/assets/%s\n", @as(c_int, @intCast(start)), line.ptr, &root, name.ptr);
        } else len = c.snprintf(result[used..].ptr, result.len - used, "%.*s\n", @as(c_int, @intCast(line.len)), line.ptr);
        if (len < 0 or len >= result.len - used) die(seal.descriptor_limit);
        used += @intCast(len);
        // Native assets must keep their publisher row immediately after the URL.
        if (mirror) |e| {
            if (a.native_asset(e) and !mem.startsWith(u8, line, "publisher ")) continue;
            const extra = c.snprintf(result[used..].ptr, result.len - used, "github %s\n", &e.url);
            if (extra < 0 or extra >= result.len - used) die(seal.descriptor_limit);
            used += @intCast(extra);
            mirror = null;
        }
    }
    if (index != release.count) die("use space-separated distribution rows");
    @memcpy(text[0 .. used + 1], result[0 .. used + 1]);
    a.parse_checked(text, &release);
    if (!b.writeNew(output, result[0..used], 0o600)) die("cannot create new release file");
}
fn render(dir: Str, name: Str, src: Str, root: Str, digest: Str) void {
    var path: [1200]u8 = undefined;
    _ = c.snprintf(&path, path.len, "%s/%s", dir, name);
    const s = c.span(src);
    const url = mem.find(u8, s, "@RHUN_URL@") orelse die("invalid launcher template");
    const rest = s[url + "@RHUN_URL@".len ..];
    const hash = mem.find(u8, rest, "@RHUN_SHA256@") orelse die("invalid launcher template");
    const out = b.allocate(a.SLOT);
    defer c.free(out.ptr);
    const n = c.snprintf(out.ptr, out.len, "%.*s%s/installer.exe%.*s%s%s", @as(c_int, @intCast(url)), s.ptr, root, @as(c_int, @intCast(hash)), rest.ptr, digest, rest[hash + "@RHUN_SHA256@".len ..].ptr);
    if (n < 0 or n >= out.len or !b.writeNew(&path, out[0..@intCast(n)], 0o600)) die("cannot create new release file");
}
pub fn bootstrap(base: Str, prefix: Str, data: []const u8, dir: Str) void {
    var root: [1024]u8 = undefined;
    var path: [1200]u8 = undefined;
    location(&root, base, prefix);
    var hash: [32]u8 = undefined;
    if (mbedtls_sha256(data.ptr, data.len, &hash, 0) != 0) die("SHA-256 failed");
    const hex = std.fmt.bytesToHex(hash, .lower) ++ .{0};
    if (c.strlen(dir) > 1100 or mkdir(dir, 0o700) != 0) die("choose a new launcher output directory");
    _ = c.snprintf(&path, path.len, "%s/installer.exe", dir);
    if (!b.writeNew(&path, data, 0o700)) die("cannot create new release file");
    render(dir, "install.sh", &shell_template, &root, &hex);
    render(dir, "install.ps1", &ps_template, &root, &hex);
    _ = c.printf("Installer SHA-256 %s\n%s/install.sh\n%s/install.ps1\n", &hex, &root, &root);
}
