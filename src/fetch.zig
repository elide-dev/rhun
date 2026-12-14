// One TLS policy for range transfers, one-shot fallback, speed probes and
// OTLP. Every transfer streams into a bounded region owned by its worker.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const Str = [*c]const u8;
const Handle = opaque {};
const Url = opaque {};
const Headers = opaque {};
const Blob = extern struct { data: *anyopaque, len: usize, flags: c_uint };
const Write = *const fn ([*]u8, usize, usize, *anyopaque) callconv(.c) usize;
const Progress = *const fn (?*anyopaque, i64, i64, i64, i64) callconv(.c) c_int;

extern fn curl_global_init(c_long) c_int;
extern fn curl_global_cleanup() void;
extern fn curl_url() ?*Url;
extern fn curl_url_cleanup(*Url) void;
extern fn curl_free(?*anyopaque) void;
extern fn curl_easy_init() ?*Handle;
extern fn curl_easy_cleanup(*Handle) void;
extern fn curl_easy_perform(*Handle) c_int;
extern fn curl_easy_strerror(c_int) Str;
extern fn curl_slist_append(?*Headers, Str) ?*Headers;
extern fn curl_slist_free_all(*Headers) void;
extern fn rhun_curl_url(*Url, Str, c_uint) c_int;
extern fn rhun_curl_port(*Url, *[*c]u8, c_uint) c_int;
extern fn rhun_curl_status(*Handle, *c_long) c_int;
extern fn rhun_curl_roots() Blob;
extern const rhun_curl_global_default: c_long;
extern const rhun_curl_tls13_min: c_long;
extern const rhun_curl_tls13_max: c_long;
extern const rhun_curl_header_separate: c_long;
extern const rhun_curl_disallow_user: c_uint;
extern const rhun_curl_default_port: c_uint;
extern const rhun_curl_peer_failed: c_int;
extern const rhun_curl_tls_failed: c_int;

const Option = enum {
    PROTOCOLS_STR,
    REDIR_PROTOCOLS_STR,
    DISALLOW_USERNAME_IN_URL,
    SSLVERSION,
    TLS13_CIPHERS,
    SSL_VERIFYHOST,
    SSL_VERIFYPEER,
    CAINFO_BLOB,
    PROXY_SSLVERSION,
    PROXY_TLS13_CIPHERS,
    PROXY_SSL_VERIFYHOST,
    PROXY_SSL_VERIFYPEER,
    PROXY_CAINFO_BLOB,
    SUPPRESS_CONNECT_HEADERS,
    HEADEROPT,
    PROXY,
    NOPROXY,
    NOSIGNAL,
    URL,
    FOLLOWLOCATION,
    TIMEOUT_MS,
    HTTPHEADER,
    POSTFIELDSIZE,
    POSTFIELDS,
    WRITEFUNCTION,
    WRITEDATA,
    XFERINFOFUNCTION,
    NOPROGRESS,
    MAXREDIRS,
    CONNECTTIMEOUT,
    LOW_SPEED_LIMIT,
    LOW_SPEED_TIME,
    FAILONERROR,
    USERAGENT,
    HEADERFUNCTION,
    HEADERDATA,
    RANGE,

    fn Type(comptime self: Option) type {
        return switch (self) {
            .PROTOCOLS_STR, .REDIR_PROTOCOLS_STR, .TLS13_CIPHERS, .PROXY_TLS13_CIPHERS, .PROXY, .NOPROXY, .URL, .POSTFIELDS, .USERAGENT, .RANGE => Str,
            .HEADERFUNCTION, .WRITEFUNCTION => Write,
            .XFERINFOFUNCTION => Progress,
            .WRITEDATA, .HEADERDATA => *anyopaque,
            .HTTPHEADER => *Headers,
            .CAINFO_BLOB, .PROXY_CAINFO_BLOB => *Blob,
            else => c_long,
        };
    }
};

const ConfigError = error{OptionFailed};
const Client = struct {
    handle: *Handle,
    failed: []const u8 = "",

    // Statically bind the matching typed shim. Save only the option name,
    // never a URL, credential or server-controlled diagnostic.
    fn set(self: *Client, comptime key: Option, value: key.Type()) ConfigError!void {
        const apply = @extern(*const fn (*Handle, key.Type()) callconv(.c) c_int, .{
            .name = "rhun_curl_" ++ @tagName(key),
        });
        if (apply(self.handle, value) != 0) {
            self.failed = @tagName(key);
            return error.OptionFailed;
        }
    }

    fn https(self: *Client) ConfigError!void {
        var roots = rhun_curl_roots();
        const tls13 = rhun_curl_tls13_min | rhun_curl_tls13_max;
        const ciphers = "TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256";
        try self.set(.PROTOCOLS_STR, "https");
        try self.set(.REDIR_PROTOCOLS_STR, "https");
        try self.set(.DISALLOW_USERNAME_IN_URL, 1);
        try self.set(.SSLVERSION, tls13);
        try self.set(.TLS13_CIPHERS, ciphers);
        try self.set(.SSL_VERIFYHOST, 2);
        try self.set(.SSL_VERIFYPEER, 1);
        try self.set(.CAINFO_BLOB, &roots);
        try self.set(.PROXY_SSLVERSION, tls13);
        try self.set(.PROXY_TLS13_CIPHERS, ciphers);
        try self.set(.PROXY_SSL_VERIFYHOST, 2);
        try self.set(.PROXY_SSL_VERIFYPEER, 1);
        try self.set(.PROXY_CAINFO_BLOB, &roots);
        try self.set(.SUPPRESS_CONNECT_HEADERS, 1);
        // Never include origin headers (especially Authorization) in CONNECT.
        try self.set(.HEADEROPT, rhun_curl_header_separate);
        if (proxy_override != null) {
            try self.set(.PROXY, proxy_override);
            // Explicit --proxy must not silently route around the proxy.
            if (proxy_override[0] != 0) try self.set(.NOPROXY, "");
        }
        try self.set(.NOSIGNAL, 1);
    }
};

// Null leaves environment routing in effect across redirects. An empty
// override disables proxies, including ALL_PROXY.
var proxy_override: Str = null;

// Only the first non-empty variable in libcurl HTTPS precedence order applies.
// Reject credentials over plaintext CONNECT when starting an online operation.
fn insecureProxyCredentials() bool {
    if (proxy_override != null) return false;
    const names = [_]Str{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };
    for (names) |name| {
        const value = c.span(c.getenv(name));
        if (value.len > 0)
            return std.mem.findScalar(u8, value, '@') != null and !std.ascii.startsWithIgnoreCase(value, "https://");
    }
    return false;
}

fn validProxy(proxy: Str) bool {
    // Keep credentials out of argv. Require a named scheme, authority and
    // optionally a trailing slash. Reject paths, queries and fragments.
    const text = c.span(proxy);
    const host = if (std.ascii.startsWithIgnoreCase(text, "https://"))
        text[8..]
    else if (std.ascii.startsWithIgnoreCase(text, "http://"))
        text[7..]
    else
        return false;
    const end = std.mem.findAny(u8, host, "/?#@%\\ \t\r\n") orelse host.len;
    if (end == 0 or host[end - 1] == ':' or
        (end != host.len and !std.mem.eql(u8, host[end..], "/"))) return false;
    if (curl_global_init(rhun_curl_global_default) != 0) return false;
    defer curl_global_cleanup();
    const url = curl_url() orelse return false;
    defer curl_url_cleanup(url);
    if (rhun_curl_url(url, proxy, rhun_curl_disallow_user) != 0) return false;
    var port: [*c]u8 = null;
    defer curl_free(port);
    if (rhun_curl_port(url, &port, rhun_curl_default_port) != 0) return false;
    return (std.fmt.parseUnsigned(u16, c.span(port), 10) catch return false) != 0;
}

pub export fn transport_configure(proxy: Str, no_proxy: bool) bool {
    if (proxy != null and (no_proxy or !validProxy(proxy))) return false;
    proxy_override = if (no_proxy) "" else proxy;
    return true;
}

pub export fn transport_policy() Str {
    if (proxy_override == null) return "Environment (HTTPS_PROXY, ALL_PROXY, NO_PROXY)";
    if (proxy_override[0] == 0) return "Direct (proxy disabled)";
    if (std.ascii.startsWithIgnoreCase(c.span(proxy_override), "https://")) return "Explicit HTTPS proxy (TLS 1.3)";
    return "Explicit HTTP CONNECT proxy";
}

// Reports are one-shot. Discard and cap the server's response body.
fn discard(_: [*]u8, size: usize, n: usize, ctx: *anyopaque) callconv(.c) usize {
    const remaining: *usize = @ptrCast(@alignCast(ctx));
    if (size == 0 or n > remaining.* / size) return 0;
    remaining.* -= n * size;
    return n * size;
}

fn post(url: Str, token: []const u8, json: Str, length: usize) ConfigError!bool {
    if (curl_global_init(rhun_curl_global_default) != 0) return false;
    defer curl_global_cleanup();
    var headers = curl_slist_append(null, "Content-Type: application/json") orelse return false;
    defer curl_slist_free_all(headers);
    if (token.len != 0) {
        var auth: [544]u8 = undefined;
        const bearer = std.fmt.bufPrintZ(&auth, "Authorization: Bearer {s}", .{token}) catch return false;
        headers = curl_slist_append(headers, bearer.ptr) orelse return false;
    }
    var remaining: usize = 16384;
    var client = Client{ .handle = curl_easy_init() orelse return false };
    defer curl_easy_cleanup(client.handle);
    try client.https();
    try client.set(.URL, url);
    try client.set(.FOLLOWLOCATION, 0);
    // With NOSIGNAL the synchronous system resolver cannot be interrupted.
    try client.set(.TIMEOUT_MS, 2000);
    try client.set(.HTTPHEADER, headers);
    try client.set(.POSTFIELDSIZE, @intCast(length));
    try client.set(.POSTFIELDS, json);
    try client.set(.WRITEFUNCTION, discard);
    try client.set(.WRITEDATA, &remaining);
    var status: c_long = 0;
    return curl_easy_perform(client.handle) == 0 and rhun_curl_status(client.handle, &status) == 0 and status == 200;
}

extern fn strnlen(Str, usize) usize;
pub export fn transport_post(url: Str, public_token: Str, json: Str) bool {
    if (url == null or public_token == null or json == null) return false;
    const url_len = strnlen(url, 2049);
    const body_len = strnlen(json, 16385);
    const token_len = strnlen(public_token, 513);
    if (url_len > 2048 or body_len == 0 or body_len > 16384 or token_len > 512) return false;
    if (!std.mem.startsWith(u8, url[0..url_len], "https://") or
        std.mem.findAny(u8, url[0..url_len], " \r\n\t@#\\") != null or insecureProxyCredentials()) return false;
    const token = public_token[0..token_len];
    for (token) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-._~+/=", ch) == null) return false;
    }
    return post(url, token, json, body_len) catch false;
}

const Part = @import("range.zig");

var parts: [a.MAX_JOBS]Part = undefined;
var done = std.atomic.Value(usize).init(0);
var problem: [160]u8 = .{0} ** 160;

fn header(data: [*]u8, size: usize, n: usize, ctx: *anyopaque) callconv(.c) usize {
    const part: *Part = @ptrCast(@alignCast(ctx));
    const len = std.math.mul(usize, size, n) catch return 0;
    part.header(data[0..len]);
    return len;
}

fn receive(data: [*]u8, size: usize, n: usize, ctx: *anyopaque) callconv(.c) usize {
    const part: *Part = @ptrCast(@alignCast(ctx));
    const len = std.math.mul(usize, size, n) catch return 0;
    if (!part.append(data[0..len])) return 0;
    const old = done.fetchAdd(len, .monotonic);
    if (old >> 16 != (old + len) >> 16 or old + len == part.asset.size) a.ui_update(old + len);
    return len;
}

fn progress(_: ?*anyopaque, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    return @intFromBool(c.interrupted() != 0);
}

fn describeProblem(comptime fmt: []const u8, args: anytype) void {
    _ = std.fmt.bufPrintZ(&problem, fmt, args) catch {
        problem[0] = 0;
    };
}

fn download(client: *Client, part: *Part) ConfigError!void {
    try client.https();
    try client.set(.URL, &part.asset.url);
    try client.set(.XFERINFOFUNCTION, progress);
    try client.set(.NOPROGRESS, 0);
    try client.set(.FOLLOWLOCATION, 1);
    try client.set(.MAXREDIRS, 5);
    try client.set(.CONNECTTIMEOUT, 30);
    try client.set(.LOW_SPEED_LIMIT, 1024);
    try client.set(.LOW_SPEED_TIME, 60);
    try client.set(.FAILONERROR, 1);
    try client.set(.USERAGENT, "Installer/1");
    try client.set(.HEADERFUNCTION, header);
    try client.set(.HEADERDATA, part);
    try client.set(.WRITEFUNCTION, receive);
    try client.set(.WRITEDATA, part);
    var buffer: [64]u8 = undefined;
    if (!part.full) {
        const range = std.fmt.bufPrintZ(&buffer, "{d}-{d}", .{ part.start, part.last() }) catch return;
        try client.set(.RANGE, range.ptr);
    }
    const rc = curl_easy_perform(client.handle);
    var status: c_long = 0;
    _ = rhun_curl_status(client.handle, &status);
    part.ok = rc == 0 and part.complete(status);
    if (!part.ok and part.full) {
        // curl_easy_strerror emits fixed messages without URLs or secrets.
        const why: []const u8 = if (rc == rhun_curl_peer_failed)
            "certificate or hostname verification failed"
        else if (rc == rhun_curl_tls_failed)
            "TLS handshake failed (TLS 1.3 required)"
        else if (rc != 0)
            c.span(curl_easy_strerror(rc))
        else
            "unexpected status or body length";
        if (status != 0)
            describeProblem("HTTPS {d}: {s}", .{ status, why })
        else
            describeProblem("HTTPS: {s}", .{why});
    }
}

fn transfer(idx: ?*anyopaque) callconv(.c) ?*anyopaque {
    const part = &parts[@intFromPtr(idx)];
    if (insecureProxyCredentials()) {
        if (part.full) describeProblem("proxy credentials require an HTTPS proxy or use --no-proxy", .{});
        return null;
    }
    var client = Client{ .handle = curl_easy_init() orelse return null };
    defer curl_easy_cleanup(client.handle);
    download(&client, part) catch {
        if (part.full) describeProblem("HTTPS configuration failed ({s})", .{client.failed});
    };
    return null;
}

pub export fn fetch(raw: [*c]const a.Asset, dst: [*c]u8) bool {
    const asset: *const a.Asset = raw;
    if (asset.size == 0 or asset.size > std.math.maxInt(u32) or a.jobs < 1 or a.jobs > parts.len) return false;
    problem[0] = 0;
    if (curl_global_init(rhun_curl_global_default) != 0) return false;
    defer curl_global_cleanup();
    const jobs: usize = @intCast(a.jobs);
    var count: usize = if (asset.size >= jobs * 65536) jobs else 1;
    while (true) {
        done.store(0, .monotonic);
        for (parts[0..count], 0..) |*part, i| {
            const start = asset.size * i / count;
            const end = asset.size * (i + 1) / count;
            part.* = .{ .asset = asset, .bytes = dst[start..end], .start = start, .full = count == 1 };
        }
        var ok = a.parallel(transfer, @intCast(count));
        for (parts[0..count]) |part| ok = ok and part.ok;
        if (ok) return true;
        if (count == 1 or c.interrupted() != 0) break;
        a.ui_retry();
        count = 1;
    }
    if (problem[0] != 0 and c.interrupted() == 0) {
        a.ui_finish(false);
        _ = c.fprintf(c.stderr(), "%s\n", &problem);
    }
    return false;
}

// A probe is a timing hint only. Its bytes are never installed.
pub export fn sample_mbps(raw: [*c]const a.Asset) f64 {
    const asset: *const a.Asset = raw;
    const n = @min(asset.size, 1 << 20);
    if (n == 0) return 100;
    const data = c.malloc(n) orelse return 100;
    defer c.free(data);
    if (curl_global_init(rhun_curl_global_default) != 0) return 100;
    defer curl_global_cleanup();
    done.store(0, .monotonic);
    parts[0] = .{ .asset = asset, .bytes = @as([*]u8, @ptrCast(data))[0..n], .start = 0 };
    const start = c.seconds();
    _ = transfer(null);
    const seconds = c.seconds() - start;
    if (!parts[0].ok or seconds <= 0) return 100;
    return @as(f64, @floatFromInt(n)) * 8e-6 / seconds;
}
