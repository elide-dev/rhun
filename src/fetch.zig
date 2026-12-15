// One TLS policy for range transfers, one-shot fallback, speed probes and
// OTLP. Every transfer streams into a bounded region owned by its worker.
const std = @import("std");
const a = @import("abi.zig");
const c = @import("libc.zig");
const Hasher = @import("artifact.zig").Hasher;
const immutable = @import("immutable.zig");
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
extern fn rhun_curl_resolved(*Url, *[*c]u8) c_int;
extern fn rhun_curl_roots() Blob;
extern const rhun_curl_global_default: c_long;
extern const rhun_curl_tls13_min: c_long;
extern const rhun_curl_tls13_max: c_long;
extern const rhun_curl_header_separate: c_long;
extern const rhun_curl_disallow_user: c_uint;
extern const rhun_curl_default_port: c_uint;
extern const rhun_curl_peer_failed: c_int;
extern const rhun_curl_tls_failed: c_int;
extern const rhun_curl_write_failed: c_int;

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

pub var github = false;
pub var policy = Policy{};

pub const Policy = struct {
    expected: ?immutable.Origin = null,
    allowed: @import("origin.zig").Allowed = .{},
    strict_ci: bool = false,

    pub fn constrained(self: *const Policy) bool {
        return self.strict_ci or self.expected != null or self.allowed.count != 0;
    }

    pub fn selected(self: *const Policy, plan: *const a.Plan) bool {
        if (!self.allowed.accepts(c.span(assetUrl(plan.app.asset)))) return false;
        for (plan.components[0..plan.component_count]) |asset| {
            if (!self.allowed.accepts(c.span(assetUrl(asset)))) return false;
        }
        return true;
    }
};

// Keep the signed primary URL intact, including the publisher's filename.
pub fn assetUrl(asset: *const a.Asset) Str {
    return if (github and asset.github[0] != 0) &asset.github else &asset.url;
}

// Null leaves environment routing in effect across redirects. An empty
// override disables proxies, including ALL_PROXY.
var proxy_override: Str = null;

// The browser URL and every custom mirror remain anonymous. libcurl's
// restricted redirect policy drops Authorization on a change of origin.
// HEADEROPT=SEPARATE also keeps origin headers out of proxy CONNECT.
fn assetHeaders(client: *Client, asset: *const a.Asset) ConfigError!?*Headers {
    if (@import("github.zig").kind(c.span(assetUrl(asset))) != .api) return null;
    var headers = curl_slist_append(null, "Accept: application/octet-stream") orelse return error.OptionFailed;
    errdefer curl_slist_free_all(headers);
    // Manual redirects issue separate requests on this handle, so never
    // attach ambient credentials to a constrained transfer.
    const token = if (github and !policy.constrained()) c.span(c.getenv("GITHUB_TOKEN")) else "";
    if (token.len != 0) {
        for (token) |ch| if (ch < 33 or ch > 126) return error.OptionFailed;
        var auth: [2048]u8 = undefined;
        const line = std.fmt.bufPrintZ(&auth, "Authorization: Bearer {s}", .{token}) catch return error.OptionFailed;
        headers = curl_slist_append(headers, line.ptr) orelse return error.OptionFailed;
    }
    try client.set(.HTTPHEADER, headers);
    return headers;
}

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
const events = @import("events.zig");
const os = @import("os.zig");

// One private spool per prefetched component. Curl invokes the write callback
// on that component's worker. Only the byte counter is observed concurrently.
pub const Spool = struct {
    fd: c_int,
    memory: ?[]u8 = null,
    received: std.atomic.Value(usize) = .init(0),
    problem: [160]u8 = @splat(0),

    pub fn append(self: *Spool, data: []const u8, limit: usize) bool {
        const pos = self.received.load(.monotonic);
        if (data.len > limit - pos) return false;
        if (self.memory) |bytes| {
            @memcpy(bytes[pos..][0..data.len], data);
            self.received.store(pos + data.len, .monotonic);
            return true;
        }
        var left = data;
        while (left.len != 0) {
            if (c.interrupted() != 0) return false;
            const n = c.write(self.fd, left.ptr, left.len);
            if (n < 0 and os.os_errno() == os.EINTR) continue;
            if (n <= 0) return false;
            left = left[@intCast(n)..];
        }
        self.received.store(pos + data.len, .monotonic);
        return true;
    }
};

const Request = struct {
    part: Part,
    spool: ?*Spool = null,
    hasher: ?*Hasher = null, // Speed probes never contribute to an artifact.
    redirect: ?*Redirect = null,
    failure: events.TransportError = .configuration,
    ready: std.atomic.Value(bool) = .init(false),
    hashed: usize = 0,

    // Hash only bytes already copied into this worker's private slice.
    // An earlier range may have finished after this entire slice arrived.
    fn hashPrefix(self: *Request) bool {
        while (self.hashed < self.part.written) {
            if (c.interrupted() != 0 or retry_range.load(.monotonic)) return false;
            const end = @min(self.part.written, self.hashed + (1 << 20));
            if (!self.hasher.?.update(self.part.bytes[self.hashed..end])) return false;
            self.hashed = end;
        }
        return true;
    }

    fn describe(self: *Request, comptime fmt: []const u8, args: anytype) void {
        // Ranges can fail concurrently. Only a failed single GET is final.
        if (!self.part.full or c.interrupted() != 0) return;
        const out = if (self.spool) |s| &s.problem else &problem;
        _ = std.fmt.bufPrintZ(out, fmt, args) catch {
            out[0] = 0;
        };
    }
};

var parts: [a.MAX_JOBS]Request = undefined;
var done = std.atomic.Value(usize).init(0);
var retry_range = std.atomic.Value(bool).init(false);
var problem: [160]u8 = .{0} ** 160;

fn header(data: [*]u8, size: usize, n: usize, ctx: *anyopaque) callconv(.c) usize {
    const request: *Request = @ptrCast(@alignCast(ctx));
    const len = std.math.mul(usize, size, n) catch return 0;
    if (request.redirect) |redirect| {
        if (!redirect.headerLine(data[0..len])) return 0;
    }
    if (!request.part.full) request.part.header(data[0..len]);
    return len;
}

fn receive(data: [*]u8, size: usize, n: usize, ctx: *anyopaque) callconv(.c) usize {
    const request: *Request = @ptrCast(@alignCast(ctx));
    const part = &request.part;
    const len = std.math.mul(usize, size, n) catch return 0;
    if (c.interrupted() != 0) return 0;
    if (request.spool) |spool| {
        if (!spool.append(data[0..len], part.asset.size)) return 0;
        events.progress(.download, part.asset, spool.received.load(.monotonic));
        if (!request.hasher.?.update(data[0..len])) return 0;
    } else {
        if (!part.append(data[0..len])) return 0;
        if (request.hasher == null) return len;
        const old = done.fetchAdd(len, .monotonic);
        if (old >> 16 != (old + len) >> 16 or old + len == part.asset.size) {
            a.ui_update(old + len);
            events.progress(.download, part.asset, old + len);
        }
        if (request.ready.load(.acquire) and !request.hashPrefix()) return 0;
    }
    return len;
}

fn progress(_: ?*anyopaque, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    return @intFromBool(c.interrupted() != 0);
}

// One bad range invalidates the entire attempt. Do not wait for a stalled
// sibling's low-speed timeout or cancel unrelated component GETs.
fn rangeProgress(_: ?*anyopaque, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    return @intFromBool(c.interrupted() != 0 or retry_range.load(.monotonic));
}

const blocked_redirect: c_int = -1;
const redirect_problem = "redirect rejected by archive origin policy";

const Redirect = struct {
    handle: *Handle,
    url: *Url,
    seen: bool = false,
    stopped: bool = false,

    fn headerLine(self: *Redirect, line: []const u8) bool {
        const field = "Location:";
        const end = std.mem.eql(u8, line, "\r\n") or std.mem.eql(u8, line, "\n");
        if (!end and !std.ascii.startsWithIgnoreCase(line, field)) return true;
        var status: c_long = 0;
        if (rhun_curl_status(self.handle, &status) != 0) return false;
        if (status < 300 or status >= 400) return true;
        // Stop at the end of headers. An arbitrary redirect body must
        // never reach the spool, range slices or digest.
        if (end) {
            self.stopped = true;
            return false;
        }
        if (self.seen) return false;
        const raw = std.mem.trim(u8, line[field.len..], " \t\r\n");
        if (raw.len == 0 or std.mem.findAny(u8, raw, "\x00\r\n\\") != null) return false;
        var buf: [8192]u8 = undefined;
        const location = std.fmt.bufPrintZ(&buf, "{s}", .{raw}) catch return false;
        // CURLINFO_REDIRECT_URL may already have removed embedded credentials.
        if (rhun_curl_url(self.url, location.ptr, rhun_curl_disallow_user) != 0) return false;
        self.seen = true;
        return true;
    }
};

// Let libcurl resolve relative Location headers, but authorize the resulting
// absolute URL before DNS, CONNECT, TLS or a request to the new origin.
fn doRequest(client: *Client, request: *Request) ConfigError!c_int {
    if (!policy.constrained()) return curl_easy_perform(client.handle);
    const current = curl_url() orelse return error.OptionFailed;
    defer curl_url_cleanup(current);
    if (rhun_curl_url(current, assetUrl(request.part.asset), rhun_curl_disallow_user) != 0) return blocked_redirect;
    for (0..6) |hop| {
        var redirect = Redirect{ .handle = client.handle, .url = current };
        request.redirect = &redirect;
        defer request.redirect = null;
        const rc = curl_easy_perform(client.handle);
        var status: c_long = 0;
        if (rhun_curl_status(client.handle, &status) != 0 or status < 300 or status >= 400) return rc;
        switch (status) {
            301, 302, 303, 307, 308 => {},
            else => return blocked_redirect,
        }
        if (hop == 5 or rc != rhun_curl_write_failed or !redirect.stopped or !redirect.seen) return blocked_redirect;
        var target: [*c]u8 = null;
        if (rhun_curl_resolved(current, &target) != 0) return blocked_redirect;
        defer curl_free(target);
        const url = c.span(target);
        if (!std.ascii.startsWithIgnoreCase(url, "https://") or !policy.allowed.accepts(url)) return blocked_redirect;
        if (policy.expected) |origin| {
            if (!immutable.redirectAllowed(request.part.asset, origin, url)) return blocked_redirect;
        }
        try client.set(.URL, target);
    }
    unreachable;
}

fn download(client: *Client, request: *Request) ConfigError!void {
    const part = &request.part;
    try client.https();
    const headers = try assetHeaders(client, part.asset);
    defer if (headers) |list| curl_slist_free_all(list);
    try client.set(.URL, assetUrl(part.asset));
    try client.set(.XFERINFOFUNCTION, if (part.full or request.hasher == null) progress else rangeProgress);
    try client.set(.NOPROGRESS, 0);
    try client.set(.FOLLOWLOCATION, @intFromBool(!policy.constrained()));
    try client.set(.MAXREDIRS, 5);
    try client.set(.CONNECTTIMEOUT, 30);
    try client.set(.LOW_SPEED_LIMIT, 1024);
    try client.set(.LOW_SPEED_TIME, 60);
    try client.set(.FAILONERROR, 1);
    try client.set(.USERAGENT, "Installer/1");
    try client.set(.WRITEFUNCTION, receive);
    try client.set(.WRITEDATA, request);
    var buffer: [64]u8 = undefined;
    if (!part.full or policy.constrained()) {
        try client.set(.HEADERFUNCTION, header);
        try client.set(.HEADERDATA, request);
    }
    if (!part.full) {
        const range = std.fmt.bufPrintZ(&buffer, "{d}-{d}", .{ part.start, part.last() }) catch return;
        try client.set(.RANGE, range.ptr);
    }
    const rc = try doRequest(client, request);
    if (rc == blocked_redirect) {
        request.failure = .policy;
        request.describe(redirect_problem, .{});
        return;
    }
    var status: c_long = 0;
    _ = rhun_curl_status(client.handle, &status);
    part.ok = rc == 0 and if (request.spool) |spool|
        status == 200 and spool.received.load(.monotonic) == part.asset.size
    else
        part.complete(status);
    if (!part.ok and part.full) {
        request.failure = if (rc == rhun_curl_peer_failed or rc == rhun_curl_tls_failed)
            .tls
        else if (status >= 400)
            .http
        else if (status != 0 or rc == 0)
            .response
        else
            .network;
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
            request.describe("HTTPS {d}: {s}", .{ status, why })
        else
            request.describe("HTTPS: {s}", .{why});
    }
}

fn perform(request: *Request) void {
    if (c.interrupted() != 0) return;
    if (insecureProxyCredentials()) {
        request.describe("proxy credentials require an HTTPS proxy or use --no-proxy", .{});
        return;
    }
    var client = Client{ .handle = curl_easy_init() orelse return };
    defer curl_easy_cleanup(client.handle);
    download(&client, request) catch {
        request.describe("HTTPS configuration failed ({s})", .{client.failed});
    };
}

// Two events meet at each range: its transfer completes and the preceding
// range hands off the digest. The second arrival alone hashes the remaining
// bytes and continues in order. Before transfer completion, only that range's
// write callback can observe a handoff and stream bytes into the digest.
fn completeRanges(start: usize) bool {
    for (parts[start..]) |*request| {
        if (!request.ready.swap(true, .acq_rel)) break;
        if (!request.hashPrefix()) return false;
        if (request.part.last() + 1 == request.part.asset.size) break;
    }
    return true;
}

fn transfer(idx: ?*anyopaque) callconv(.c) ?*anyopaque {
    const index = @intFromPtr(idx);
    const request = &parts[index];
    perform(request);
    if (request.hasher != null and !request.part.full) {
        if (request.part.ok and !completeRanges(index)) request.part.ok = false;
        if (!request.part.ok) retry_range.store(true, .monotonic);
    }
    return null;
}

// The main thread brackets the entire batch, including background workers.
// Never race a worker using an easy handle against curl_global_cleanup.
pub fn beginBatch() bool {
    return curl_global_init(rhun_curl_global_default) == 0;
}
pub fn endBatch() void {
    curl_global_cleanup();
}

pub fn prefetch(asset: *const a.Asset, spool: *Spool, hasher: *Hasher) bool {
    var request = Request{
        .part = .{ .asset = asset, .bytes = &.{}, .start = 0, .full = true },
        .spool = spool,
        .hasher = hasher,
    };
    perform(&request);
    events.transferred(asset, .{
        .transfer_mode = .full,
        .transport_error = if (request.part.ok) null else request.failure,
    });
    return request.part.ok;
}

pub fn fetch(asset: *const a.Asset, dst: [*c]u8, hasher: *Hasher) bool {
    if (asset.size == 0 or asset.size > std.math.maxInt(u32) or a.jobs < 1 or a.jobs > parts.len) return false;
    problem[0] = 0;
    const jobs: usize = @intCast(a.jobs);
    var count: usize = if (asset.size >= jobs * 65536) jobs else 1;
    // Count the requested slices, even if one bad response cancels a
    // sibling. Keep that count when the final attempt is a full GET.
    var stats = events.Transfer{
        .transfer_mode = if (count == 1) .full else .ranges,
        .range_count = if (count == 1) 0 else count,
    };
    defer events.transferred(asset, stats);
    attempts: while (true) {
        done.store(0, .monotonic);
        retry_range.store(false, .monotonic);
        for (parts[0..count], 0..) |*part, i| {
            const start = asset.size * i / count;
            const end = asset.size * (i + 1) / count;
            part.* = .{
                .part = .{ .asset = asset, .bytes = dst[start..end], .start = start, .full = count == 1 },
                .hasher = hasher,
                .ready = .init(i == 0),
            };
        }
        var ok = a.parallel(transfer, @intCast(count));
        for (parts[0..count]) |request| ok = ok and request.part.ok;
        if (ok) return true;
        // A denied redirect is terminal, even if the server would answer
        // a fresh full request differently from a range request.
        if (count > 1) for (parts[0..count]) |request| {
            if (request.failure == .policy) {
                stats.transport_error = .policy;
                _ = std.fmt.bufPrintZ(&problem, "{s}", .{redirect_problem}) catch unreachable;
                break :attempts;
            }
        };
        if (count == 1 or c.interrupted() != 0 or !hasher.reset()) break;
        a.ui_retry();
        count = 1;
        stats.transfer_mode = .full;
        stats.retries += 1;
    }
    if (count == 1) stats.transport_error = parts[0].failure;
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
    parts[0] = .{ .part = .{ .asset = asset, .bytes = @as([*]u8, @ptrCast(data))[0..n], .start = 0 } };
    const start = c.seconds();
    _ = transfer(null);
    const seconds = c.seconds() - start;
    if (!parts[0].part.ok or seconds <= 0) return 100;
    return @as(f64, @floatFromInt(n)) * 8e-6 / seconds;
}
