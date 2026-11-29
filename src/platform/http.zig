//! HTTP GET/POST over std.http; the only place the rest of the code touches the HTTP client.
const std = @import("std");
const fs = @import("fs.zig");

pub const Response = struct { status: u16, body: []u8 };

/// Far above any table or IR answer. Servers are untrusted, and an endless body must not fill memory.
const max_body: usize = 64 << 20;
/// The largest package download.zig would unpack.
const max_download: u64 = 8 << 30;

pub fn request(gpa: std.mem.Allocator, io: std.Io, method: std.http.Method, url: []const u8, payload: ?[]const u8, headers: []const std.http.Header) !Response {
    var c = client(gpa, io);
    defer c.deinit();
    return send(&c, gpa, method, url, payload, headers);
}

pub fn client(gpa: std.mem.Allocator, io: std.Io) std.http.Client {
    return .{ .allocator = gpa, .io = io };
}

pub fn send(c: *std.http.Client, gpa: std.mem.Allocator, method: std.http.Method, url: []const u8, payload: ?[]const u8, headers: []const std.http.Header) !Response {
    return sendCapped(c, gpa, method, url, payload, headers, max_body);
}

const CappedBody = struct {
    out: std.Io.Writer.Allocating,
    limit: usize,
    too_large: bool = false,
    writer: std.Io.Writer,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn add(b: *CappedBody, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len > b.limit - b.out.written().len) {
            b.too_large = true;
            return error.WriteFailed;
        }
        try b.out.writer.writeAll(bytes);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const b: *CappedBody = @fieldParentPtr("writer", w);
        const buffered = w.buffered();
        if (buffered.len > 0) {
            try b.add(buffered);
            return w.consume(buffered.len);
        }
        for (data[0 .. data.len - 1]) |bytes| if (bytes.len > 0) {
            try b.add(bytes);
            return bytes.len;
        };
        const pattern = data[data.len - 1];
        for (0..splat) |_| try b.add(pattern);
        return pattern.len * splat;
    }
};

fn sendCapped(c: *std.http.Client, gpa: std.mem.Allocator, method: std.http.Method, url: []const u8, payload: ?[]const u8, headers: []const std.http.Header, limit: usize) !Response {
    var buf: [1 << 16]u8 = undefined;
    var body: CappedBody = .{
        .out = .init(gpa),
        .limit = limit,
        .writer = .{ .vtable = &CappedBody.vtable, .buffer = &buf },
    };
    errdefer body.out.deinit();
    const res = c.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .response_writer = &body.writer,
        // Zig 0.17 never sends privileged_headers, and extra ones follow any redirect, so token requests do not.
        .extra_headers = headers,
        .redirect_behavior = if (headers.len > 0) .unhandled else null,
    }) catch |e| return if (body.too_large) error.TooLarge else e;
    body.writer.flush() catch return error.TooLarge;
    return .{ .status = @backingInt(res.status), .body = try body.out.toOwnedSlice() };
}

pub fn get(gpa: std.mem.Allocator, io: std.Io, url: []const u8) ![]u8 {
    const r = try request(gpa, io, .GET, url, null, &.{});
    if (r.status >= 400) {
        gpa.free(r.body);
        return error.HttpStatus;
    }
    return r.body;
}

/// A GET that refuses every hop, redirects included, whose connection lands on the home network,
/// except on the host of `own_url` when the player wrote a home-network host there.
pub fn getPublic(gpa: std.mem.Allocator, io: std.Io, url: []const u8, own_url: []const u8) ![]u8 {
    var c = client(gpa, io);
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var req: std.http.Client.Request = undefined;
    var res = try openPublic(&c, arena.allocator(), &req, url, own_url);
    defer req.deinit();
    var transfer: [64]u8 = undefined;
    return res.reader(&transfer).allocRemaining(gpa, .limited(max_body)) catch |e| switch (e) {
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => res.bodyErr() orelse error.ReadFailed,
        else => |other| other,
    };
}

/// Follows redirects by hand so every hop gets the check getPublic describes. On success the caller deinits `req`.
fn openPublic(c: *std.http.Client, arena: std.mem.Allocator, req: *std.http.Client.Request, url: []const u8, own_url: []const u8) !std.http.Client.Response {
    const own = homeHost(own_url);
    var target = url;
    for (0..4) |_| {
        const uri = try std.Uri.parse(target);
        const protocol = std.http.Client.Protocol.fromUri(uri) orelse return error.UnsupportedUriScheme;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = try std.Io.net.HostName.fromUri(uri, &host_buf);
        const port = uri.port orelse @as(u16, if (protocol == .tls) 443 else 80);
        const conn = if (std.ascii.eqlIgnoreCase(host.bytes, own)) null else conn: {
            var addresses: [16]std.Io.net.IpAddress = undefined;
            break :conn try connectAs(c, host, try resolvePublic(c.io, host, port, &addresses), port, protocol);
        };
        // No keep-alive, so a redirect's endless body is dropped with its connection, not read to the end.
        req.* = try c.request(.GET, uri, .{ .connection = conn, .redirect_behavior = .unhandled, .keep_alive = false, .headers = .{ .accept_encoding = .omit } });
        errdefer req.deinit();
        try req.sendBodiless();
        const res = try req.receiveHead(&.{});
        if (res.head.status.class() == .redirect) {
            target = try join(arena, target, res.head.location orelse return error.HttpStatus);
            req.deinit();
            continue;
        }
        if (@backingInt(res.head.status) >= 400) return error.HttpStatus;
        return res;
    }
    return error.TooManyHttpRedirects;
}

/// The host of `own_url` that may skip the address check, or "" when it is written as a public name a stranger could point home.
fn homeHost(own_url: []const u8) []const u8 {
    const host = urlHost(own_url) orelse return "";
    return if (isPrivateHost(host)) host else "";
}

pub fn urlHost(url: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return null;
    const host = switch (uri.host orelse return null) {
        .raw, .percent_encoded => |h| h,
    };
    // Encoded hosts would hide an address from the check below.
    return if (std.mem.indexOfScalar(u8, host, '%') == null) host else null;
}

/// Refuses before any connection is made; getPublic then checks where a public name really leads.
pub fn isPrivateHost(written: []const u8) bool {
    const host = std.mem.trimEnd(u8, written, ".");
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.endsWithIgnoreCase(host, ".localhost")) return true;
    if (host.len > 0 and host[0] == '[') {
        if (host.len < 2 or host[host.len - 1] != ']') return true;
        return isPrivateAddress(std.Io.net.IpAddress.parseIp6(host[1 .. host.len - 1], 0) catch return true);
    }
    // Single-label names and these suffixes only resolve inside a home network, so a LAN table by name keeps working.
    if (std.mem.indexOfScalar(u8, host, '.') == null) return true;
    for ([_][]const u8{ ".local", ".home.arpa", ".internal" }) |suffix| if (std.ascii.endsWithIgnoreCase(host, suffix)) return true;
    const last = host[if (std.mem.lastIndexOfScalar(u8, host, '.')) |dot| dot + 1 else 0..];
    const is_number = for (last) |ch| {
        if (!std.ascii.isDigit(ch)) break false;
    } else true;
    if (!is_number and !std.ascii.startsWithIgnoreCase(last, "0x")) return false;
    // A resolver also reads 2130706433, 127.1, 0x7f.0.0.1 and 0177.0.0.1 as addresses, so only a plain quad can pass.
    var octets: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    for (&octets) |*octet| {
        const text = it.next() orelse return true;
        if (text.len > 1 and text[0] == '0') return true;
        octet.* = std.fmt.parseInt(u8, text, 10) catch return true;
    }
    if (it.next() != null) return true;
    return isPrivateAddress(.{ .ip4 = .{ .bytes = octets, .port = 0 } });
}

const nat64_prefix = [12]u8{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 };

/// IPv6 outside global unicast is private, which covers mapped IPv4 too.
pub fn isPrivateAddress(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        // DNS64 on an IPv6-only network writes an IPv4-only host as 64:ff9b::a.b.c.d.
        .ip6 => |a| if (std.mem.eql(u8, a.bytes[0..12], &nat64_prefix))
            isPrivateAddress(.{ .ip4 = .{ .bytes = a.bytes[12..16].*, .port = 0 } })
        else
            a.bytes[0] & 0xe0 != 0x20,
        // 100.64/10 is carrier NAT and where tailnets put the player's devices; 224 and up is multicast and reserved.
        .ip4 => |a| a.bytes[0] == 0 or a.bytes[0] == 10 or a.bytes[0] == 127 or a.bytes[0] >= 224 or
            (a.bytes[0] == 100 and a.bytes[1] & 0xc0 == 64) or (a.bytes[0] == 169 and a.bytes[1] == 254) or
            (a.bytes[0] == 172 and a.bytes[1] & 0xf0 == 16) or (a.bytes[0] == 192 and a.bytes[1] == 168),
    };
}

/// Every answer is checked, but only the first `out.len` are kept to dial.
fn resolvePublic(io: std.Io, host: std.Io.net.HostName, port: u16, out: []std.Io.net.IpAddress) ![]std.Io.net.IpAddress {
    var results: [16]std.Io.net.HostName.LookupResult = undefined;
    var resolved: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&results);
    // Lookup blocks once the queue is full, and a host may publish any number of records, so it runs beside this drain.
    var lookup = try io.concurrent(std.Io.net.HostName.lookup, .{ host, io, &resolved, .{ .port = port } });
    defer lookup.cancel(io) catch {};
    var count: usize = 0;
    while (resolved.getOne(io)) |r| switch (r) {
        .address => |a| {
            if (isPrivateAddress(a)) return error.PrivateAddress;
            if (count < out.len) {
                out[count] = a;
                count += 1;
            }
        },
        .canonical_name => {},
    } else |e| switch (e) {
        error.Closed => try lookup.await(io),
        error.Canceled => |x| return x,
    }
    return out[0..count];
}

/// Connects to one of the checked `addresses`, so a second DNS answer cannot point home.
fn connectAs(c: *std.http.Client, host: std.Io.net.HostName, addresses: []const std.Io.net.IpAddress, port: u16, protocol: std.http.Client.Protocol) !*std.http.Client.Connection {
    if (protocol == .tls and c.now == null) {
        // The TLS handshake below runs before Client.request would load the certificates.
        const now = std.Io.Clock.real.now(c.io);
        c.ca_bundle.rescan(c.allocator, c.io, now) catch |e| return if (e == error.Canceled) error.Canceled else error.CertificateBundleLoadFailure;
        c.now = now;
    }
    var failed: std.http.Client.ConnectTcpError = error.UnknownHostName;
    for (addresses) |address| {
        var text_buf: [64]u8 = undefined;
        const text = switch (address) {
            .ip4 => |a| try std.fmt.bufPrint(&text_buf, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
            .ip6 => |a| try std.fmt.bufPrint(&text_buf, "{f}", .{std.Io.net.Ip6Address.Unresolved{ .bytes = a.bytes, .interface_name = null }}),
        };
        // The TLS name and the pool key stay `host`; only the dialled address is the literal.
        return c.connectTcpOptions(.{ .host = .{ .bytes = text }, .port = port, .protocol = protocol, .proxied_host = host, .proxied_port = port }) catch |e| {
            failed = e;
            continue;
        };
    }
    return failed;
}

/// Written by the downloading thread, read by the UI. `cancel` is read back between chunks.
pub const Progress = struct {
    done: std.atomic.Value(u64) = .init(0),
    /// 0 until the response head arrives, and when the server names no size.
    total: std.atomic.Value(u64) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
};

/// Checked like getPublic, as the address may come from a stranger's table or a server's answer.
pub fn download(gpa: std.mem.Allocator, io: std.Io, url: []const u8, own_url: []const u8, path: []const u8, progress: *Progress) !void {
    return downloadCapped(gpa, io, url, own_url, path, progress, max_download);
}

fn downloadCapped(gpa: std.mem.Allocator, io: std.Io, url: []const u8, own_url: []const u8, path: []const u8, progress: *Progress, limit: u64) !void {
    var c = client(gpa, io);
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const file = try fs.create(io, path);
    defer file.close(io);
    var buf: [1 << 16]u8 = undefined;
    var w = file.writer(io, &buf);
    var req: std.http.Client.Request = undefined;
    var res = try openPublic(&c, arena.allocator(), &req, url, own_url);
    defer req.deinit();
    progress.done.store(0, .release);
    progress.total.store(res.head.content_length orelse 0, .release);
    var transfer: [64]u8 = undefined;
    const body = res.reader(&transfer);
    var chunk: [1 << 16]u8 = undefined;
    var done: u64 = 0;
    while (true) {
        if (progress.cancel.load(.acquire)) return error.Canceled;
        const n = body.readSliceShort(&chunk) catch return res.bodyErr() orelse error.ReadFailed;
        if (n == 0) break;
        done += n;
        if (done > limit) return error.TooLarge;
        try w.interface.writeAll(chunk[0..n]);
        progress.done.store(done, .release);
    }
    try w.interface.flush();
}

pub fn join(a: std.mem.Allocator, base: []const u8, ref: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, ref, "://") != null) return a.dupe(u8, ref);
    const scheme_end = (std.mem.indexOf(u8, base, "://") orelse return error.BadUrl) + 3;
    const host_end = if (std.mem.indexOfScalarPos(u8, base, scheme_end, '/')) |i| i else base.len;
    if (ref.len > 0 and ref[0] == '/') return std.fmt.allocPrint(a, "{s}{s}", .{ base[0..host_end], ref });
    const query = std.mem.indexOfAny(u8, base, "?#") orelse base.len;
    const dir_end = if (std.mem.lastIndexOfScalar(u8, base[0..query], '/')) |i| (if (i >= host_end) i else host_end) else host_end;
    var rest = ref;
    while (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
    return std.fmt.allocPrint(a, "{s}/{s}", .{ base[0..dir_end], rest });
}

const TestPeer = struct {
    fn run(s: *std.Io.net.Server, body: []const u8) void {
        const stream = s.accept(std.testing.io) catch return;
        defer stream.close(std.testing.io);
        var in_buf: [1024]u8 = undefined;
        var reader = stream.reader(std.testing.io, &in_buf);
        while (true) {
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            if (line.len == 2) break;
        }
        var out_buf: [256]u8 = undefined;
        var writer = stream.writer(std.testing.io, &out_buf);
        writer.interface.print("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{body.len}) catch return;
        writer.interface.writeAll(body) catch return;
        writer.interface.flush() catch return;
    }
};

test "an answer past the limit is refused, and one at the limit is kept" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const body: [100]u8 = @splat('x');
    var url_buf: [64]u8 = undefined;
    for ([_]usize{ 99, 100 }) |limit| {
        var server = try address.listen(std.testing.io, .{ .reuse_address = true });
        defer server.deinit(std.testing.io);
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
        const thread = try std.Thread.spawn(.{}, TestPeer.run, .{ &server, &body });
        defer thread.join();
        var c = client(a, std.testing.io);
        defer c.deinit();
        const got = sendCapped(&c, a, .GET, url, null, &.{}, limit);
        if (limit == 99) {
            try std.testing.expectError(error.TooLarge, got);
        } else {
            const r = try got;
            defer a.free(r.body);
            try std.testing.expectEqualStrings(&body, r.body);
        }
    }
}

test "a download past the limit stops" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/part", .{tmp.sub_path});
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    const body: [100]u8 = @splat('x');
    const thread = try std.Thread.spawn(.{}, TestPeer.run, .{ &server, &body });
    defer thread.join();
    var progress: Progress = .{};
    try std.testing.expectError(error.TooLarge, downloadCapped(a, std.testing.io, url, url, path, &progress, 99));
}

test "a request sends its headers and does not follow a redirect with them" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const Peer = struct {
        fn run(s: *std.Io.net.Server, seen: *[1024]u8, len: *usize, accepted: *usize) void {
            const stream = s.accept(std.testing.io) catch return;
            defer stream.close(std.testing.io);
            accepted.* += 1;
            var in_buf: [1024]u8 = undefined;
            var reader = stream.reader(std.testing.io, &in_buf);
            while (!std.mem.endsWith(u8, seen[0..len.*], "\r\n\r\n")) {
                const line = reader.interface.takeDelimiterInclusive('\n') catch return;
                @memcpy(seen[len.*..][0..line.len], line);
                len.* += line.len;
            }
            var out_buf: [256]u8 = undefined;
            var writer = stream.writer(std.testing.io, &out_buf);
            writer.interface.writeAll("HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1:1/x\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch return;
            writer.interface.flush() catch return;
        }
    };
    var seen: [1024]u8 = undefined;
    var len: usize = 0;
    var accepted: usize = 0;
    const thread = try std.Thread.spawn(.{}, Peer.run, .{ &server, &seen, &len, &accepted });
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    const r = try request(a, std.testing.io, .GET, url, null, &.{.{ .name = "Authorization", .value = "Bearer t" }});
    defer a.free(r.body);
    thread.join();
    try std.testing.expectEqual(@as(u16, 302), r.status);
    try std.testing.expect(std.mem.indexOf(u8, seen[0..len], "Authorization: Bearer t\r\n") != null);
    try std.testing.expectEqual(@as(usize, 1), accepted);
}

test "one client sends two requests over one connection" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const Peer = struct {
        fn run(s: *std.Io.net.Server, answered: *usize) void {
            const stream = s.accept(std.testing.io) catch return;
            defer stream.close(std.testing.io);
            var in_buf: [1024]u8 = undefined;
            var reader = stream.reader(std.testing.io, &in_buf);
            var out_buf: [256]u8 = undefined;
            var writer = stream.writer(std.testing.io, &out_buf);
            while (answered.* < 2) {
                while (true) {
                    const line = reader.interface.takeDelimiterInclusive('\n') catch return;
                    if (line.len == 2) break;
                }
                writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n") catch return;
                writer.interface.flush() catch return;
                answered.* += 1;
            }
        }
    };
    var answered: usize = 0;
    const thread = try std.Thread.spawn(.{}, Peer.run, .{ &server, &answered });
    defer thread.join();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    var c = client(a, std.testing.io);
    defer c.deinit();
    for (0..2) |_| {
        const r = try send(&c, a, .GET, url, null, &.{});
        defer a.free(r.body);
        try std.testing.expectEqual(@as(u16, 200), r.status);
    }
}

test "a public GET refuses a name or a redirect that lands on the home network" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const port = server.socket.address.getPort();
    const Peer = struct {
        fn run(s: *std.Io.net.Server, p: u16, asked: *usize) void {
            for (0..4) |_| {
                const stream = s.accept(std.testing.io) catch return;
                defer stream.close(std.testing.io);
                var in_buf: [1024]u8 = undefined;
                var reader = stream.reader(std.testing.io, &in_buf);
                const first = reader.interface.takeDelimiterInclusive('\n') catch continue;
                const path = first[4 .. std.mem.indexOfScalarPos(u8, first, 4, ' ') orelse continue];
                while (true) {
                    const line = reader.interface.takeDelimiterInclusive('\n') catch return;
                    if (line.len == 2) break;
                }
                asked.* += 1;
                var out_buf: [256]u8 = undefined;
                var writer = stream.writer(std.testing.io, &out_buf);
                const w = &writer.interface;
                if (std.mem.eql(u8, path, "/home")) {
                    w.print("HTTP/1.1 302 Found\r\nlocation: http://localhost:{d}/x\r\ncontent-length: 0\r\n\r\n", .{p}) catch return;
                } else if (std.mem.eql(u8, path, "/same")) {
                    w.writeAll("HTTP/1.1 302 Found\r\nlocation: /d\r\ncontent-length: 0\r\n\r\n") catch return;
                } else w.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok") catch return;
                w.flush() catch return;
            }
        }
    };
    var asked: usize = 0;
    const thread = try std.Thread.spawn(.{}, Peer.run, .{ &server, port, &asked });
    var buf: [3][64]u8 = undefined;
    const own = try std.fmt.bufPrint(&buf[0], "http://127.0.0.1:{d}/t", .{port});
    try std.testing.expectError(error.PrivateAddress, getPublic(a, std.testing.io, try std.fmt.bufPrint(&buf[1], "http://localhost:{d}/", .{port}), "https://example.com/t"));
    try std.testing.expectError(error.PrivateAddress, getPublic(a, std.testing.io, try std.fmt.bufPrint(&buf[1], "http://127.0.0.1:{d}/home", .{port}), own));
    const body = try getPublic(a, std.testing.io, try std.fmt.bufPrint(&buf[2], "http://127.0.0.1:{d}/same", .{port}), own);
    defer a.free(body);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/part", .{tmp.sub_path});
    var progress: Progress = .{};
    try std.testing.expectError(error.PrivateAddress, download(a, std.testing.io, try std.fmt.bufPrint(&buf[1], "http://127.0.0.1:{d}/home", .{port}), own, path, &progress));
    thread.join();
    try std.testing.expectEqualStrings("ok", body);
    try std.testing.expectEqual(@as(usize, 4), asked);
}

test "only a host written as home network skips the address check" {
    try std.testing.expectEqualStrings("", homeHost("https://evil.example/t.html"));
    try std.testing.expectEqualStrings("192.168.0.5", homeHost("http://192.168.0.5/t.html"));
    try std.testing.expectEqualStrings("nas.local", homeHost("http://nas.local/t.html"));
}

test "a checked address is dialled under the name it was resolved for" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const port = server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, TestPeer.run, .{ &server, "ok" });
    defer thread.join();
    var c = client(a, std.testing.io);
    defer c.deinit();
    const conn = try connectAs(&c, .{ .bytes = "example.com" }, &.{try std.Io.net.IpAddress.parse("127.0.0.1", port)}, port, .plain);
    try std.testing.expectEqualStrings("example.com", conn.host().bytes);
    var url_buf: [64]u8 = undefined;
    var req = try c.request(.GET, try std.Uri.parse(try std.fmt.bufPrint(&url_buf, "http://example.com:{d}/", .{port})), .{ .connection = conn, .keep_alive = false });
    defer req.deinit();
    try req.sendBodiless();
    const res = try req.receiveHead(&.{});
    try std.testing.expectEqual(std.http.Status.ok, res.head.status);
}

test "url join" {
    const a = std.testing.allocator;
    const cases = [_][3][]const u8{
        .{ "https://x.y/st/table.html", "head.json", "https://x.y/st/head.json" },
        .{ "https://x.y/st/table.html", "./head.json", "https://x.y/st/head.json" },
        .{ "https://x.y/st/table.html", "/head.json", "https://x.y/head.json" },
        .{ "https://x.y", "head.json", "https://x.y/head.json" },
        .{ "https://x.y/a/", "https://z/d.json", "https://z/d.json" },
    };
    for (cases) |k| {
        const r = try join(a, k[0], k[1]);
        defer a.free(r);
        try std.testing.expectEqualStrings(k[2], r);
    }
}

pub const WebSocket = struct {
    req: std.http.Client.Request,

    const quiet_limit: std.Io.Duration = .fromSeconds(10);

    /// `ws` must stay where it is until `close`: the request holds the connection.
    pub fn open(ws: *WebSocket, c: *std.http.Client, url: []const u8, auth: []const std.http.Header) !void {
        return ws.openWithin(c, url, auth, quiet_limit);
    }

    fn openWithin(ws: *WebSocket, c: *std.http.Client, url: []const u8, auth: []const std.http.Header, timeout: std.Io.Duration) !void {
        var raw: [16]u8 = undefined;
        c.io.random(&raw);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &raw);
        var headers: [4]std.http.Header = undefined;
        if (auth.len > 1) return error.TooManyHeaders;
        headers[0] = .{ .name = "upgrade", .value = "websocket" };
        headers[1] = .{ .name = "sec-websocket-version", .value = "13" };
        headers[2] = .{ .name = "sec-websocket-key", .value = &key };
        @memcpy(headers[3..][0..auth.len], auth);
        ws.req = try c.request(.GET, try std.Uri.parse(url), .{
            .headers = .{ .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit },
            .extra_headers = headers[0 .. 3 + auth.len],
            .redirect_behavior = .unhandled,
        });
        errdefer ws.req.deinit();
        var watchdog = try c.io.concurrent(hangUpAfter, .{ c.io, ws.req.connection.?.stream_reader.stream, timeout });
        const shook = ws.handshake(&key);
        if (watchdog.cancel(c.io)) return error.Timeout;
        return shook;
    }

    fn handshake(ws: *WebSocket, key: *const [24]u8) !void {
        try ws.req.sendBodiless();
        const res = try ws.req.receiveHead(&.{});
        if (res.head.status != .switching_protocols) return error.Refused;
        const want = acceptKey(key);
        var it = res.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept") and std.mem.eql(u8, h.value, &want)) return;
        }
        return error.Refused;
    }

    pub fn send(ws: *WebSocket, text: []const u8) !void {
        const conn = ws.req.connection.?;
        var mask: [4]u8 = undefined;
        ws.req.client.io.random(&mask);
        try writeFrame(conn.writer(), 0x1, text, mask);
        try conn.flush();
    }

    pub fn receive(ws: *WebSocket, buf: []u8) ![]u8 {
        return ws.receiveWithin(buf, quiet_limit);
    }

    /// A network that drops silently would otherwise hold the read until TCP gives up, which can take many minutes.
    fn receiveWithin(ws: *WebSocket, buf: []u8, timeout: std.Io.Duration) ![]u8 {
        const io = ws.req.client.io;
        var watchdog = try io.concurrent(hangUpAfter, .{ io, ws.req.connection.?.stream_reader.stream, timeout });
        const got = ws.receiveFrame(buf);
        if (watchdog.cancel(io)) return error.Timeout;
        return got;
    }

    /// True when it hung up, which wakes the blocked read with the end of the stream.
    fn hangUpAfter(io: std.Io, stream: std.Io.net.Stream, timeout: std.Io.Duration) bool {
        io.sleep(timeout, .awake) catch return false;
        stream.shutdown(io, .both) catch {};
        return true;
    }

    fn receiveFrame(ws: *WebSocket, buf: []u8) ![]u8 {
        const conn = ws.req.connection.?;
        while (true) {
            const f = try readFrame(conn.reader(), buf);
            switch (f.opcode) {
                0x1, 0x2 => return f.payload,
                0x9 => {
                    var mask: [4]u8 = undefined;
                    ws.req.client.io.random(&mask);
                    try writeFrame(conn.writer(), 0xA, f.payload, mask);
                    try conn.flush();
                },
                0xA => {},
                0x8 => return error.Closed,
                else => return error.BadFrame,
            }
        }
    }

    pub fn close(ws: *WebSocket) void {
        const conn = ws.req.connection.?;
        writeFrame(conn.writer(), 0x8, "", @splat(0)) catch {};
        conn.flush() catch {};
        conn.closing = true;
        ws.req.deinit();
    }
};

fn acceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &sha.finalResult());
    return out;
}

/// A client's frame is always masked, and never split.
fn writeFrame(w: *std.Io.Writer, opcode: u4, payload: []const u8, mask: [4]u8) !void {
    try w.writeByte(0x80 | @as(u8, opcode));
    if (payload.len < 126) {
        try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 0xffff) {
        try w.writeByte(0x80 | 126);
        try w.writeInt(u16, @intCast(payload.len), .big);
    } else return error.TooLarge;
    try w.writeAll(&mask);
    for (payload, 0..) |b, i| try w.writeByte(b ^ mask[i % 4]);
}

const Frame = struct { opcode: u4, payload: []u8 };

/// The server is untrusted: a frame larger than `buf`, split, or masked is refused.
fn readFrame(r: *std.Io.Reader, buf: []u8) !Frame {
    var head: [2]u8 = undefined;
    try r.readSliceAll(&head);
    if (head[0] & 0x80 == 0) return error.BadFrame;
    if (head[1] & 0x80 != 0) return error.BadFrame;
    var len: u64 = head[1] & 0x7f;
    if (len == 126) {
        var ext: [2]u8 = undefined;
        try r.readSliceAll(&ext);
        len = std.mem.readInt(u16, &ext, .big);
    } else if (len == 127) {
        var ext: [8]u8 = undefined;
        try r.readSliceAll(&ext);
        len = std.mem.readInt(u64, &ext, .big);
    }
    if (len > buf.len) return error.TooLarge;
    const payload = buf[0..@intCast(len)];
    try r.readSliceAll(payload);
    return .{ .opcode = @truncate(head[0]), .payload = payload };
}

test "the WebSocket accept key matches RFC 6455's example" {
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "a client frame is masked, and a server frame too large, split or masked is refused" {
    var out: [300]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try writeFrame(&w, 0x1, "Hello", .{ 0x37, 0xfa, 0x21, 0x3d });
    // RFC 6455, section 5.7.
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, w.buffered());
    var buf: [200]u8 = undefined;
    var long: [4 + 130]u8 = @splat('a');
    long[0..4].* = .{ 0x82, 126, 0, 130 };
    var r: std.Io.Reader = .fixed(&long);
    const f = try readFrame(&r, &buf);
    try std.testing.expectEqual(@as(u4, 2), f.opcode);
    try std.testing.expectEqual(@as(usize, 130), f.payload.len);
    r = .fixed(&long);
    try std.testing.expectError(error.TooLarge, readFrame(&r, buf[0..100]));
    r = .fixed(&.{ 0x01, 0x00 });
    try std.testing.expectError(error.BadFrame, readFrame(&r, &buf));
    r = .fixed(&.{ 0x81, 0x80, 0, 0, 0, 0 });
    try std.testing.expectError(error.BadFrame, readFrame(&r, &buf));
}

const WebSocketPeer = struct {
    fn run(s: *std.Io.net.Server, ponged: *bool, silent: bool) void {
        const stream = s.accept(std.testing.io) catch return;
        defer stream.close(std.testing.io);
        var in_buf: [1024]u8 = undefined;
        var reader = stream.reader(std.testing.io, &in_buf);
        var key_buf: [24]u8 = undefined;
        while (true) {
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            if (line.len == 2) break;
            if (std.ascii.startsWithIgnoreCase(line, "sec-websocket-key: ") and line.len == 19 + 24 + 2) key_buf = line[19..][0..24].*;
        }
        var out_buf: [256]u8 = undefined;
        var writer = stream.writer(std.testing.io, &out_buf);
        const w = &writer.interface;
        w.print("HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: {s}\r\n\r\n", .{&acceptKey(&key_buf)}) catch return;
        w.flush() catch return;
        if (silent) {
            _ = reader.interface.discardRemaining() catch {};
            return;
        }
        var text: [8]u8 = undefined;
        const n = readMasked(&reader.interface, 0x81, &text) orelse return;
        w.writeAll(&.{ 0x89, 1, 'p', 0x81, @intCast(n) }) catch return;
        w.writeAll(text[0..n]) catch return;
        w.flush() catch return;
        var pong: [1]u8 = undefined;
        ponged.* = readMasked(&reader.interface, 0x8A, &pong) == 1 and pong[0] == 'p';
    }

    fn readMasked(r: *std.Io.Reader, want: u8, out: []u8) ?usize {
        var head: [6]u8 = undefined;
        r.readSliceAll(&head) catch return null;
        const n = head[1] & 0x7f;
        if (head[0] != want or head[1] & 0x80 == 0 or n > out.len) return null;
        r.readSliceAll(out[0..n]) catch return null;
        for (out[0..n], 0..) |*b, i| b.* ^= head[2 + i % 4];
        return n;
    }
};

test "a WebSocket opens over the HTTP client, sends, receives and answers a ping" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/play", .{server.socket.address.getPort()});
    var ponged = false;
    const thread = try std.Thread.spawn(.{}, WebSocketPeer.run, .{ &server, &ponged, false });
    var c = client(a, std.testing.io);
    defer c.deinit();
    var ws: WebSocket = undefined;
    try ws.open(&c, url, &.{});
    try ws.send("hello");
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello", try ws.receive(&buf));
    thread.join();
    ws.close();
    try std.testing.expect(ponged);
}

test "a WebSocket whose server goes silent times out instead of waiting forever" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/play", .{server.socket.address.getPort()});
    var ponged = false;
    const thread = try std.Thread.spawn(.{}, WebSocketPeer.run, .{ &server, &ponged, true });
    defer thread.join();
    var c = client(a, std.testing.io);
    defer c.deinit();
    var ws: WebSocket = undefined;
    try ws.open(&c, url, &.{});
    defer ws.close();
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.Timeout, ws.receiveWithin(&buf, .fromMilliseconds(100)));
}

test "a WebSocket handshake that never gets an answer times out" {
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    // Never accepted: the kernel completes the connection, then nothing answers.
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/play", .{server.socket.address.getPort()});
    var c = client(a, std.testing.io);
    defer c.deinit();
    var ws: WebSocket = undefined;
    try std.testing.expectError(error.Timeout, ws.openWithin(&c, url, &.{}, .fromMilliseconds(100)));
}
