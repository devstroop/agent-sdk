const std = @import("std");
const common = @import("common.zig");

/// True if `addr` is loopback, link-local, private (RFC1918/CGNAT), or
/// otherwise not a routable public address. Prevents SSRF against internal
/// services.
fn isPrivateIp4(bytes: [4]u8) bool {
    const a = bytes[0];
    const b = bytes[1];
    if (a == 127 or a == 10 or a == 0) return true; // loopback, private, this-network
    if (a == 172 and b >= 16 and b <= 31) return true; // RFC1918
    if (a == 192 and b == 168) return true; // RFC1918
    if (a == 169 and b == 254) return true; // link-local
    if (a == 100 and b >= 64 and b <= 127) return true; // CGNAT
    return false;
}

fn isPrivateIp6(bytes: [16]u8) bool {
    // Loopback ::1.
    const zeros15 = [15]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const zeros16 = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const v4mapped_prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (std.mem.eql(u8, bytes[0..15], &zeros15) and bytes[15] == 1) return true;
    // Unspecified ::.
    if (std.mem.eql(u8, &bytes, &zeros16)) return true;
    // IPv4-mapped ::ffff:a.b.c.d — check the embedded IPv4 address.
    if (std.mem.eql(u8, bytes[0..12], &v4mapped_prefix)) {
        return isPrivateIp4(bytes[12..16].*);
    }
    // IPv4-compatible (deprecated, ::a.b.c.d) — also embeds an IPv4 address.
    if (std.mem.eql(u8, bytes[0..12], &zeros16[0..12].*)) {
        return isPrivateIp4(bytes[12..16].*);
    }
    // Link-local fe80::/10.
    if (bytes[0] == 0xfe and (bytes[1] & 0xc0) == 0x80) return true;
    // Unique-local fc00::/7.
    if ((bytes[0] & 0xfe) == 0xfc) return true;
    // Site-local fec0::/10 (deprecated but still internal).
    if (bytes[0] == 0xfe and (bytes[1] & 0xc0) == 0xc0) return true;
    return false;
}

/// Classification of the host component of a URL.
const HostKind = enum {
    /// The host itself denotes a non-routable address (or would after
    /// inet_aton-style decoding): reject outright.
    private_literal,
    /// The host is a canonical public IP literal: no DNS is involved.
    public_literal,
    /// The host is a name that must be resolved before it can be judged.
    name,
};

/// True for inet_aton-style numeric spellings that `parseLiteral` rejects but
/// curl would still decode to an IPv4 address: integer form ("2130706433"),
/// shortened quads ("127.1"), octal-ish quads ("0177.0.0.1"), and hex
/// components ("0x7f.0.0.1"). None of these are valid DNS hostnames, so
/// treating them as names would let them bypass the literal check.
fn isNumericHostForm(host: []const u8) bool {
    // Digits and dots only: covers integer, shortened, and octal-ish forms.
    var digits_and_dots_only = host.len > 0;
    for (host) |c| {
        if (!(c >= '0' and c <= '9') and c != '.') {
            digits_and_dots_only = false;
            break;
        }
    }
    if (digits_and_dots_only) return true;
    // Any label with a 0x/0X prefix is inet_aton hex syntax, never a real
    // hostname label.
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len >= 3 and label[0] == '0' and (label[1] == 'x' or label[1] == 'X')) return true;
    }
    return false;
}

fn classifyHost(host: []const u8) HostKind {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .private_literal;
    if (std.Io.net.IpAddress.parseLiteral(host)) |addr| {
        const private = switch (addr) {
            .ip4 => |ip4| isPrivateIp4(ip4.bytes),
            .ip6 => |ip6| isPrivateIp6(ip6.bytes),
        };
        return if (private) .private_literal else .public_literal;
    } else |_| {}
    if (isNumericHostForm(host)) return .private_literal;
    return .name;
}

const ParsedUrl = struct { host: []const u8, port: u16 };

/// Extract the host (brackets kept for IPv6 literals) and port from a URL.
/// The port defaults to 443 for https and 80 otherwise.
fn parseUrlHost(url: []const u8) !ParsedUrl {
    // Extract host between scheme:// and the next '/', '?', or '#'.
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return error.UnsupportedUrlScheme;
    const rest = url[scheme_end + 3 ..];
    const host_end = for (rest, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#') break i;
    } else rest.len;
    const hostport = rest[0..host_end];
    // Strip userinfo if present (user@host).
    const host = if (std.mem.lastIndexOfScalar(u8, hostport, '@')) |at| hostport[at + 1 ..] else hostport;
    const default_port: u16 = if (std.mem.startsWith(u8, url, "https://")) 443 else 80;
    // Strip :port. For bracketed IPv6 the colon sits inside the brackets, so
    // only strip a colon that appears after the closing bracket.
    if (host.len > 0 and host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return error.InvalidUrl;
        if (close + 1 < host.len) {
            if (host[close + 1] != ':') return error.InvalidUrl;
            const port = std.fmt.parseInt(u16, host[close + 2 ..], 10) catch return error.InvalidUrl;
            return .{ .host = host[0 .. close + 1], .port = port };
        }
        return .{ .host = host[0 .. close + 1], .port = default_port };
    }
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        if (colon == 0) return error.InvalidUrl;
        const port = std.fmt.parseInt(u16, host[colon + 1 ..], 10) catch return error.InvalidUrl;
        return .{ .host = host[0..colon], .port = port };
    }
    if (host.len == 0) return error.InvalidUrl;
    return .{ .host = host, .port = default_port };
}

/// Resolve `host_name` and reject it if ANY address it resolves to is
/// loopback, link-local, private (RFC1918/CGNAT), or otherwise non-routable.
/// Prevents SSRF against internal services reached by hostname.
fn validateResolvedHost(io: std.Io, host_name: []const u8, port: u16) !void {
    const hn = std.Io.net.HostName.init(host_name) catch return error.InvalidUrl;
    var results: [16]std.Io.net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&results);
    var future = std.Io.async(io, std.Io.net.HostName.lookup, .{ hn, io, &queue, .{
        .port = port,
    } });
    defer future.cancel(io) catch {};
    while (queue.getOne(io)) |result| switch (result) {
        .address => |addr| switch (addr) {
            .ip4 => |ip4| if (isPrivateIp4(ip4.bytes)) return error.PrivateAddressBlocked,
            .ip6 => |ip6| if (isPrivateIp6(ip6.bytes)) return error.PrivateAddressBlocked,
        },
        .canonical_name => continue,
    } else |err| switch (err) {
        // The lookup closes the queue before returning; the final outcome
        // (including its error, if any) comes from the future.
        error.Closed => {},
        else => |e| return e,
    }
    try future.await(io);
}

pub fn webFetch(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !common.Result {
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) {
        const err_msg = try std.fmt.allocPrint(allocator, "Unsupported URL scheme: {s}", .{url});
        return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
    }
    const parsed = parseUrlHost(url) catch |err| {
        const err_msg = try std.fmt.allocPrint(allocator, "URL rejected ({s}): {s}", .{ @errorName(err), url });
        return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
    };
    switch (classifyHost(parsed.host)) {
        .private_literal => {
            const err_msg = try std.fmt.allocPrint(allocator, "URL rejected (PrivateAddressBlocked): {s}", .{url});
            return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
        },
        // Public IP literal: the address itself was checked; no DNS involved.
        .public_literal => {},
        // Name: resolve it and check every address curl could connect to.
        // Residual TOCTOU: curl re-resolves independently, so hostile
        // authoritative DNS could still rebind between this check and the
        // connection (mitigating that would need --resolve pinning).
        .name => validateResolvedHost(io, parsed.host, parsed.port) catch |err| {
            const err_msg = try std.fmt.allocPrint(allocator, "URL rejected ({s}): {s}", .{ @errorName(err), url });
            return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
        },
    }
    const qu = try common.shellQuote(allocator, url);
    defer allocator.free(qu);
    // --max-time bounds the request. Redirects are NOT followed (no -L):
    // following them would let a public URL redirect to a private host that
    // was never validated. Callers see the 3xx body/headers instead.
    // `set -o pipefail` keeps curl's exit status alive through the `head -c`
    // cap (without it head's success masks every curl failure) and -sS puts
    // curl's error message on stderr.
    const arg = try std.fmt.allocPrint(allocator, "set -o pipefail; curl -sS --proto =http,https --max-time 30 -- {s} | head -c 65536", .{qu});
    defer allocator.free(arg);
    var result = try common.hostBash(allocator, io, arg);
    // Exit 23 (curl write error) or 141 (SIGPIPE) is how the truncating
    // `head -c` cap surfaces under pipefail; the fetch itself succeeded and
    // stdout holds the capped body, so report success.
    if (result.exit_code == 23 or result.exit_code == 141) result.exit_code = 0;
    return result;
}

pub fn webSearch(allocator: std.mem.Allocator, io: std.Io, query: []const u8) !common.Result {
    // Percent-encode the query parameter.
    var enc_len: usize = 0;
    for (query) |ch| {
        enc_len += switch (ch) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '~' => 1,
            else => 3,
        };
    }
    const encoded = try allocator.alloc(u8, enc_len);
    defer allocator.free(encoded);
    var wi: usize = 0;
    const hex = "0123456789ABCDEF";
    for (query) |ch| {
        switch (ch) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '~' => {
                encoded[wi] = ch;
                wi += 1;
            },
            else => {
                encoded[wi] = '%';
                encoded[wi + 1] = hex[ch >> 4];
                encoded[wi + 2] = hex[ch & 0xF];
                wi += 3;
            },
        }
    }
    const url = try std.fmt.allocPrint(allocator, "https://api.duckduckgo.com/?q={s}&format=json", .{encoded});
    defer allocator.free(url);
    // The endpoint is a fixed public host, but the query is attacker
    // controlled: run it through the same private-address validation so a
    // tampered DNS entry cannot turn the search into an exfil channel.
    validateResolvedHost(io, "api.duckduckgo.com", 443) catch |err| {
        const err_msg = try std.fmt.allocPrint(allocator, "Search endpoint rejected ({s})", .{@errorName(err)});
        return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
    };
    const qu = try common.shellQuote(allocator, url);
    defer allocator.free(qu);
    const arg = try std.fmt.allocPrint(allocator, "set -o pipefail; curl -sS --proto =https --max-time 30 -- {s} | head -c 32768", .{qu});
    defer allocator.free(arg);
    var result = try common.hostBash(allocator, io, arg);
    // Same truncation tolerance as webFetch.
    if (result.exit_code == 23 or result.exit_code == 141) result.exit_code = 0;
    return result;
}
