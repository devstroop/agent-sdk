const std = @import("std");
const tool = @import("../../tool.zig");
const llm = @import("../../llm.zig");

/// Build a JSON-RPC 2.0 request body string.
fn buildRequestBody(allocator: std.mem.Allocator, method: []const u8, params: ?[]const u8, id: u32) ![]u8 {
    for (method) |c| {
        if (c < 0x20 or c == 0x7f) return error.McpInvalidName;
    }
    if (std.mem.indexOfAny(u8, method, "\"\\") != null) return error.McpInvalidName;
    if (params) |p| {
        return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, p });
    }
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\"}}", .{ id, method });
}

/// JSON-RPC error details extracted from an error response. `message` points
/// into the response arena — it is only valid while that arena is alive.
pub const RpcError = struct {
    code: i64 = 0,
    message: []const u8 = "",
};

/// Extract a JSON-RPC result from a parsed response object. When the response
/// carries an error object, its code/message are written to `rpc_err` (if
/// non-null) before returning error.McpError, so callers can surface the
/// server's actual error instead of a bare enum value.
fn extractResult(root: std.json.Value, rpc_err: ?*RpcError) !std.json.Value {
    if (root != .object) return error.McpInvalidResponse;
    if (root.object.get("error")) |err_val| {
        if (err_val == .object) {
            if (rpc_err) |re| {
                if (err_val.object.get("code")) |c| {
                    if (c == .integer) re.code = c.integer;
                }
                if (err_val.object.get("message")) |m| {
                    if (m == .string) re.message = m.string;
                }
            }
            return error.McpError;
        }
    }
    return root.object.get("result") orelse return error.McpInvalidResponse;
}

/// Parse MCP tool content array into a single string.
fn parseContent(allocator: std.mem.Allocator, result: std.json.Value) ![]const u8 {
    if (result != .object) return error.McpInvalidResponse;
    const content_arr = result.object.get("content") orelse {
        return error.McpMissingContent;
    };
    if (content_arr != .array) return error.McpInvalidResponse;

    var output = try std.ArrayList(u8).initCapacity(allocator, 4096);
    errdefer output.deinit(allocator);
    for (content_arr.array.items) |item| {
        if (item != .object) continue;
        const ctype = item.object.get("type") orelse continue;
        if (ctype != .string) continue;
        if (std.mem.eql(u8, ctype.string, "text")) {
            if (item.object.get("text")) |text| {
                if (text == .string) {
                    try output.appendSlice(allocator, text.string);
                }
            }
        }
    }
    return output.toOwnedSlice(allocator);
}

/// Read entire HTTP response body.
fn readBody(response: *std.http.Client.Response, max_size: usize, allocator: std.mem.Allocator) ![]const u8 {
    var transfer_buf: [4096]u8 = undefined;
    var reader = response.reader(&transfer_buf);
    return try reader.allocRemaining(allocator, std.Io.Limit.limited(max_size));
}

// ── Transport-specific implementations ─────────────────────────────────────

/// Read a single line (up to \n) from an Io.Reader into an ArrayList.
/// Returns the line without the trailing \n. Null on EOF.
fn readLine(allocator: std.mem.Allocator, reader: *std.Io.Reader, buf: []u8) !?[]u8 {
    _ = buf;
    var line = try std.ArrayList(u8).initCapacity(allocator, 256);
    errdefer line.deinit(allocator);

    while (true) {
        const byte = reader.readByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (line.items.len == 0) return null;
                // strip trailing CR
                if (line.items.len > 0 and line.items[line.items.len - 1] == '\r') _ = line.pop();
                const owned = try line.toOwnedSlice(allocator);
                return owned;
            },
            else => return err,
        };
        if (byte == '\n') {
            if (line.items.len > 0 and line.items[line.items.len - 1] == '\r') _ = line.pop();
            const owned = try line.toOwnedSlice(allocator);
            return owned;
        }
        if (line.items.len >= 1024 * 1024) return error.LineTooLong;
        try line.append(allocator, byte);
    }
}

/// Simple SSE event parser: reads until double-newline, returns (event_type, data).
fn readSseEvent(allocator: std.mem.Allocator, reader: *std.Io.Reader, buf: []u8) !?struct { event: ?[]const u8, data: ?[]const u8 } {
    var event_type: ?[]const u8 = null;
    var data: ?[]const u8 = null;

    while (true) {
        const maybe_line = try readLine(allocator, reader, buf);
        const line = maybe_line orelse {
            if (event_type) |et| allocator.free(et);
            if (data) |d| allocator.free(d);
            return null;
        };
        defer allocator.free(line);
        if (line.len == 0) {
            // Empty line = end of event
            if (data != null or event_type != null) {
                return .{ .event = event_type, .data = data };
            }
            // Skip empty keepalive
            continue;
        }
        if (line[0] == ':') continue; // comment
        if (std.mem.startsWith(u8, line, "event:")) {
            if (event_type) |et| allocator.free(et);
            event_type = try allocator.dupe(u8, std.mem.trim(u8, line["event:".len..], " \t"));
            continue;
        }
        if (std.mem.startsWith(u8, line, "data:")) {
            if (data) |d| {
                // Append to existing data with \n
                const merged = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ d, std.mem.trim(u8, line["data:".len..], " \t") });
                allocator.free(d);
                data = merged;
            } else {
                data = try allocator.dupe(u8, std.mem.trim(u8, line["data:".len..], " \t"));
            }
            continue;
        }
    }
}

// ── Client with transport dispatch ─────────────────────────────────────────

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server_name: []const u8,
    transport: Transport,
    /// Per-request ID counter for matching SSE responses
    request_id: u32 = 1,

    const Transport = union(enum) {
        http: []const u8, // URL
        stdio: StdioState,
        sse: SseState,
    };

    const StdioState = struct {
        command: []const u8,
        args: []const []const u8,
        env: ?std.StringHashMap([]const u8),
        env_map: ?std.process.Environ.Map = null,
        child: ?std.process.Child,
        stdin_file: ?std.Io.File,
        stdout_file: ?std.Io.File,
        /// Persisted buffered writer over stdin_file — the buffer may hold
        /// unflushed bytes across requests, so it must outlive one call.
        stdin_writer: ?std.Io.File.Writer = null,
        stdin_wbuf: [4096]u8 = undefined,
        /// Persisted buffered reader over stdout_file — a fresh reader per
        /// request would discard bytes prefetched into the previous buffer,
        /// corrupting the protocol stream.
        stdout_reader: ?std.Io.File.Reader = null,
        stdout_rbuf: [4096]u8 = undefined,
        /// True once the MCP `initialize` handshake completed.
        initialized: bool = false,
    };

    const SseState = struct {
        base_url: []const u8, // original SSE endpoint URL
        endpoint_url: ?[]const u8, // discovered via `endpoint` event
        http_client: ?std.http.Client,
        sse_request: ?*std.http.Client.Request,
        sse_response: ?std.http.Client.Response,
        sse_reader: ?*std.Io.Reader,
        sse_buf: [4096]u8,
        transfer_buf: [4096]u8,
    };

    // ── Factory methods per transport ───────────────────────────────────

    pub fn initHttp(allocator: std.mem.Allocator, io: std.Io, url: []const u8, server_name: []const u8) !Client {
        return Client{
            .allocator = allocator,
            .io = io,
            .server_name = try allocator.dupe(u8, server_name),
            .transport = .{ .http = try allocator.dupe(u8, url) },
        };
    }

    pub fn initStdio(allocator: std.mem.Allocator, io: std.Io, command: []const u8, args: []const []const u8, env: ?std.StringHashMap([]const u8), server_name: []const u8) !Client {
        // Dup args array
        const args_copy = try allocator.alloc([]const u8, args.len);
        errdefer allocator.free(args_copy);
        for (args, 0..) |arg, i| {
            args_copy[i] = try allocator.dupe(u8, arg);
        }

        // Duplicate the configured environment so the client owns it independently
        // of the caller's config lifetime.
        var env_copy: ?std.StringHashMap([]const u8) = null;
        if (env) |cfg_env| {
            var em = std.StringHashMap([]const u8).init(allocator);
            errdefer {
                var it = em.iterator();
                while (it.next()) |e| {
                    allocator.free(e.key_ptr.*);
                    allocator.free(e.value_ptr.*);
                }
                em.deinit();
            }
            var it = cfg_env.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                const value = try allocator.dupe(u8, entry.value_ptr.*);
                errdefer allocator.free(value);
                try em.put(key, value);
            }
            env_copy = em;
        }
        errdefer if (env_copy) |*em| {
            var it = em.iterator();
            while (it.next()) |e| {
                allocator.free(e.key_ptr.*);
                allocator.free(e.value_ptr.*);
            }
            em.deinit();
        };

        const server_name_copy = try allocator.dupe(u8, server_name);
        errdefer allocator.free(server_name_copy);
        const command_copy = try allocator.dupe(u8, command);
        errdefer allocator.free(command_copy);

        return Client{
            .allocator = allocator,
            .io = io,
            .server_name = server_name_copy,
            .transport = .{
                .stdio = .{
                    .command = command_copy,
                    .args = args_copy,
                    .env = env_copy,
                    .child = null,
                    .stdin_file = null,
                    .stdout_file = null,
                    .stdin_writer = null,
                    .stdout_reader = null,
                    .initialized = false,
                },
            },
        };
    }

    pub fn initSse(allocator: std.mem.Allocator, io: std.Io, url: []const u8, server_name: []const u8) !Client {
        return Client{
            .allocator = allocator,
            .io = io,
            .server_name = try allocator.dupe(u8, server_name),
            .transport = .{ .sse = .{
                .base_url = try allocator.dupe(u8, url),
                .endpoint_url = null,
                .http_client = null,
                .sse_request = null,
                .sse_response = null,
                .sse_reader = null,
                .sse_buf = undefined,
                .transfer_buf = undefined,
            } },
        };
    }

    pub fn deinit(self: *Client) void {
        self.allocator.free(self.server_name);
        switch (self.transport) {
            .http => |url| self.allocator.free(url),
            .stdio => |*state| {
                // Close pipe files so repeated create/destroy cycles do not
                // leak file descriptors.
                if (state.stdin_file) |f| f.close();
                state.stdin_file = null;
                if (state.stdout_file) |f| f.close();
                state.stdout_file = null;
                // Kill child process if alive, then reap it so no zombie is
                // left behind.
                if (state.child) |*child| {
                    _ = child.kill(self.io) catch {};
                    _ = child.wait() catch {};
                    state.child = null;
                }
                self.allocator.free(state.command);
                for (state.args) |a| self.allocator.free(a);
                self.allocator.free(state.args);
                if (state.env) |*em| {
                    var it = em.iterator();
                    while (it.next()) |e| {
                        self.allocator.free(e.key_ptr.*);
                        self.allocator.free(e.value_ptr.*);
                    }
                    em.deinit();
                }
                if (state.env_map) |*em| em.deinit();
            },
            .sse => |*state| {
                self.allocator.free(state.base_url);
                if (state.endpoint_url) |eu| self.allocator.free(eu);
                if (state.sse_request) |req| {
                    req.deinit();
                    self.allocator.destroy(req);
                }
                if (state.http_client) |*hc| hc.deinit();
            },
        }
    }

    // ── sendRequest dispatches to transport-specific impl ───────────────

    /// Allocate the next unique JSON-RPC request id. Ids must be unique per
    /// connection so responses can be correlated with requests.
    fn nextRequestId(self: *Client) u32 {
        const rid = self.request_id;
        self.request_id += 1;
        return rid;
    }

    fn sendRequest(self: *Client, method: []const u8, params_json: ?[]const u8, resp_arena: std.mem.Allocator, rpc_err: ?*RpcError) !std.json.Value {
        return switch (self.transport) {
            .http => self.sendRequestHttp(method, params_json, resp_arena, rpc_err),
            .stdio => self.sendRequestStdio(method, params_json, resp_arena, rpc_err),
            .sse => self.sendRequestSse(method, params_json, resp_arena, rpc_err),
        };
    }

    // ── HTTP transport (existing behavior) ─────────────────────────────

    fn sendRequestHttp(self: *Client, method: []const u8, params_json: ?[]const u8, resp_arena: std.mem.Allocator, rpc_err: ?*RpcError) !std.json.Value {
        const url = self.transport.http;
        const body = try buildRequestBody(self.allocator, method, params_json, self.nextRequestId());
        defer self.allocator.free(body);

        var client = std.http.Client{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();

        const uri = try std.Uri.parse(url);
        var headers: std.http.Client.Request.Headers = .{};
        headers.content_type = .{ .override = "application/json" };

        var redirect_buf: [4096]u8 = undefined;
        var request = try client.request(.POST, uri, .{ .headers = headers });
        defer request.deinit();

        try request.sendBodyComplete(@constCast(body));
        var response = try request.receiveHead(&redirect_buf);

        if (response.head.status != .ok) {
            return error.McpHttpError;
        }

        const resp_body = try readBody(&response, 10 * 1024 * 1024, self.allocator);
        defer self.allocator.free(resp_body);

        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, resp_arena, resp_body, .{ .allocate = .alloc_always });
        return extractResult(parsed, rpc_err);
    }

    // ── Stdio transport ────────────────────────────────────────────────

    fn ensureStdioSpawned(self: *Client) !void {
        const state = &self.transport.stdio;
        if (state.child != null) return;

        // Build argv: command + args
        const total_args = 1 + state.args.len;
        const argv = try self.allocator.alloc([]const u8, total_args);
        errdefer self.allocator.free(argv);
        argv[0] = state.command;
        for (state.args, 0..) |arg, i| {
            argv[i + 1] = arg;
        }

        // Build environ map by merging configured variables over the current
        // process environment, so inherited variables such as PATH survive.
        var env_map_ptr: ?*const std.process.Environ.Map = null;
        if (state.env != null) {
            var em = try std.process.Environ.createMap(.{ .block = .{ .slice = std.mem.span(std.c.environ) } }, self.allocator);
            errdefer em.deinit();
            if (state.env) |*cfg_env| {
                var it = cfg_env.iterator();
                while (it.next()) |entry| {
                    try em.put(entry.key_ptr.*, entry.value_ptr.*);
                }
            }
            state.env_map = em;
            errdefer {
                if (state.env_map) |*m| m.deinit();
                state.env_map = null;
            }
            env_map_ptr = &state.env_map.?;
        }

        const spawn_opts: std.process.SpawnOptions = .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .environ_map = env_map_ptr,
        };

        const child = try std.process.spawn(self.io, spawn_opts);
        self.allocator.free(argv);
        state.stdin_file = child.stdin.?;
        state.stdout_file = child.stdout.?;
        state.child = child;
        // Persist buffered reader/writer for the lifetime of the connection:
        // a fresh reader per request would silently discard any bytes the
        // previous buffer had already prefetched from the pipe.
        state.stdin_writer = state.stdin_file.?.writer(self.io, &state.stdin_wbuf);
        state.stdout_reader = state.stdout_file.?.reader(self.io, &state.stdout_rbuf);
    }

    /// Send one JSON-RPC request over the persisted stdio pipes and read
    /// lines until the matching response arrives. Notifications and responses
    /// for other ids are skipped; non-JSON lines are tolerated (servers may
    /// print warnings to stdout).
    fn stdioRpcCall(self: *Client, method: []const u8, params_json: ?[]const u8, resp_arena: std.mem.Allocator, rpc_err: ?*RpcError) !std.json.Value {
        const state = &self.transport.stdio;
        const rid = self.nextRequestId();

        const body = try buildRequestBody(self.allocator, method, params_json, rid);
        defer self.allocator.free(body);

        const writer = &state.stdin_writer.?.interface;
        try writer.writeAll(body);
        try writer.writeAll("\n");
        try writer.flush();

        const reader = &state.stdout_reader.?.interface;
        while (true) {
            const line = try readLine(self.allocator, reader, &state.stdout_rbuf) orelse {
                return error.McpStdioEof;
            };
            defer self.allocator.free(line);
            if (line.len == 0) continue;

            // Non-JSON output on stdout (banners, warnings) must not abort the
            // request — skip it and keep reading.
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, resp_arena, line, .{ .allocate = .alloc_always }) catch continue;
            if (parsed != .object) continue;

            // Skip messages whose id does not match our request id.
            if (parsed.object.get("id")) |idv| {
                const matches = switch (idv) {
                    .integer => idv.integer == rid,
                    .string => blk: {
                        var id_buf: [32]u8 = undefined;
                        const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{rid}) catch break :blk false;
                        break :blk std.mem.eql(u8, idv.string, id_str);
                    },
                    else => false,
                };
                if (!matches) continue;
            } else {
                // Notifications have no id — skip them.
                continue;
            }

            // Only return messages carrying a result or error.
            if (parsed.object.get("result") == null and parsed.object.get("error") == null) continue;
            return extractResult(parsed, rpc_err);
        }
    }

    /// Perform the MCP initialize handshake (lazily, before the first real
    /// request). Sends `initialize` and the `notifications/initialized`
    /// notification per the MCP spec.
    fn ensureStdioInitialized(self: *Client) !void {
        const state = &self.transport.stdio;
        if (state.initialized) return;

        const init_params =
            \\{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"agent-sdk","version":"0.1.0"}}
        ;
        // Handshake failures are fatal for the connection: without it the
        // server will reject subsequent requests. The response is parsed into
        // a throwaway arena; rpc_err captures the server's error details so
        // failures surface a meaningful message instead of a bare enum name.
        var hs_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer hs_arena.deinit();
        var rpc_err = RpcError{};
        const init_result = self.stdioRpcCall("initialize", init_params, hs_arena.allocator(), &rpc_err) catch |err| {
            if (err == error.McpError and rpc_err.message.len > 0) {
                std.log.err("MCP '{s}' initialize rejected: {d} {s}", .{ self.server_name, rpc_err.code, rpc_err.message });
            }
            return err;
        };

        // Verify the server accepted our protocol version. A mismatch means
        // the server speaks a different protocol revision and later requests
        // may be misinterpreted.
        if (init_result == .object) {
            if (init_result.object.get("protocolVersion")) |pv| {
                if (pv == .string and !std.mem.eql(u8, pv.string, "2024-11-05")) {
                    std.log.warn("MCP '{s}' negotiated protocol version '{s}' (client requested '2024-11-05')", .{ self.server_name, pv.string });
                }
            }
        }

        // Notify the server that initialization completed. Notifications get
        // no response, so this cannot block on a matching id. A failed write
        // means the pipe is broken — the next request will surface the error,
        // but the handshake itself is considered done.
        const note_body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        const writer = &state.stdin_writer.?.interface;
        var note_ok = true;
        writer.writeAll(note_body) catch |e| {
            note_ok = false;
            _ = e;
        };
        if (note_ok) {
            writer.writeAll("\n") catch |e| {
                note_ok = false;
                _ = e;
            };
        }
        if (note_ok) {
            writer.flush() catch |e| {
                note_ok = false;
                _ = e;
            };
        }
        if (!note_ok) {
            std.log.warn("MCP '{s}': failed to send notifications/initialized", .{self.server_name});
        }

        state.initialized = true;
    }

    fn sendRequestStdio(self: *Client, method: []const u8, params_json: ?[]const u8, resp_arena: std.mem.Allocator, rpc_err: ?*RpcError) !std.json.Value {
        try self.ensureStdioSpawned();
        try self.ensureStdioInitialized();
        return self.stdioRpcCall(method, params_json, resp_arena, rpc_err);
    }

    // ── SSE transport ──────────────────────────────────────────────────

    fn ensureSseConnected(self: *Client) !void {
        const state = &self.transport.sse;
        if (state.endpoint_url != null) return;

        // 1. Connect SSE stream to discover endpoint
        state.http_client = std.http.Client{ .allocator = self.allocator, .io = self.io };
        errdefer {
            if (state.http_client) |*hc| hc.deinit();
            state.http_client = null;
        }
        const client = &state.http_client.?;

        const uri = try std.Uri.parse(state.base_url);
        const headers: std.http.Client.Request.Headers = .{};

        var redirect_buf: [4096]u8 = undefined;
        var request = try client.request(.GET, uri, .{
            .headers = headers,
            .extra_headers = &.{.{ .name = "accept", .value = "text/event-stream" }},
        });

        try request.sendBodiless();
        const response = try request.receiveHead(&redirect_buf);

        if (response.head.status != .ok) {
            request.deinit();
            return error.McpSseConnectError;
        }

        // Persist the request/response so the SSE stream stays open.
        const req_ptr = try self.allocator.create(std.http.Client.Request);
        req_ptr.* = request;
        state.sse_request = req_ptr;
        state.sse_response = response;
        const reader = state.sse_response.?.reader(&state.transfer_buf);
        state.sse_reader = reader;

        errdefer {
            if (state.sse_request) |r| {
                r.deinit();
                self.allocator.destroy(r);
                state.sse_request = null;
            }
        }

        // 2. Parse SSE events to find the `endpoint` event
        while (true) {
            const evt = try readSseEvent(self.allocator, reader, &state.sse_buf) orelse {
                return error.McpSseNoEndpoint;
            };
            defer {
                if (evt.event) |e| self.allocator.free(e);
                if (evt.data) |d| self.allocator.free(d);
            }
            if (evt.event) |et| {
                if (std.mem.eql(u8, et, "endpoint")) {
                    if (evt.data) |d| {
                        // Build absolute URL from base if needed
                        if (std.mem.startsWith(u8, d, "http://") or std.mem.startsWith(u8, d, "https://")) {
                            // Only trust endpoints on the configured server origin.
                            const base_origin_end = blk: {
                                const se = std.mem.indexOf(u8, state.base_url, "://") orelse return error.McpSseInvalidUrl;
                                const hs = se + 3;
                                const ps = std.mem.indexOfScalar(u8, state.base_url[hs..], '/') orelse (state.base_url.len - hs);
                                break :blk hs + ps;
                            };
                            const base_origin = state.base_url[0..base_origin_end];
                            const ep_origin_end = blk: {
                                const se = std.mem.indexOf(u8, d, "://") orelse return error.McpSseInvalidUrl;
                                const hs = se + 3;
                                const ps = std.mem.indexOfScalar(u8, d[hs..], '/') orelse (d.len - hs);
                                break :blk hs + ps;
                            };
                            const ep_origin = d[0..ep_origin_end];
                            if (!std.mem.eql(u8, base_origin, ep_origin)) {
                                return error.McpSseUntrustedEndpoint;
                            }
                            state.endpoint_url = try self.allocator.dupe(u8, d);
                        } else {
                            const scheme_end = std.mem.indexOf(u8, state.base_url, "://") orelse return error.McpSseInvalidUrl;
                            const host_start = scheme_end + 3;
                            if (d.len > 0 and d[0] == '/') {
                                // Absolute path on same origin
                                const path_start = std.mem.indexOfScalar(u8, state.base_url[host_start..], '/') orelse (state.base_url.len - host_start);
                                const base_origin = state.base_url[0 .. host_start + path_start];
                                state.endpoint_url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base_origin, d });
                            } else {
                                // Relative reference resolved against the full base URL
                                var base_dir: []const u8 = state.base_url;
                                if (!std.mem.endsWith(u8, state.base_url, "/")) {
                                    if (std.mem.lastIndexOfScalar(u8, state.base_url, '/')) |idx| {
                                        if (idx >= host_start) {
                                            base_dir = state.base_url[0 .. idx + 1];
                                        }
                                    }
                                }
                                state.endpoint_url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base_dir, d });
                            }
                        }
                        // HTTP client already stored in state
                        return;
                    }
                }
            }
        }
    }

    fn sendRequestSse(self: *Client, method: []const u8, params_json: ?[]const u8, resp_arena: std.mem.Allocator, rpc_err: ?*RpcError) !std.json.Value {
        for (method) |c| {
            if (c < 0x20 or c == 0x7f) return error.McpInvalidName;
        }
        if (std.mem.indexOfAny(u8, method, "\"\\") != null) return error.McpInvalidName;
        try self.ensureSseConnected();

        const state = &self.transport.sse;
        const endpoint = state.endpoint_url orelse return error.McpSseNotConnected;

        const rid = self.nextRequestId();

        // Build request with unique ID
        const body = if (params_json) |p|
            try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ rid, method, p })
        else
            try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\"}}", .{ rid, method });
        defer self.allocator.free(body);

        // POST to endpoint — take a pointer to the stored client so the
        // connection is released back into the *stored* client's pool on
        // request.deinit(), not into a discarded local copy.
        const client = &(state.http_client orelse return error.McpSseNotConnected);

        const uri = try std.Uri.parse(endpoint);
        var headers: std.http.Client.Request.Headers = .{};
        headers.content_type = .{ .override = "application/json" };

        var redirect_buf: [4096]u8 = undefined;
        var request = try client.request(.POST, uri, .{ .headers = headers });
        defer request.deinit();

        try request.sendBodyComplete(@constCast(body));
        var response = try request.receiveHead(&redirect_buf);

        // SSE transport: POST may return 202 (Accepted) with no body,
        // or 200 with the JSON-RPC response inline.
        if (response.head.status == .accepted) {
            // Response will come via the persistent SSE stream.
            const reader = state.sse_reader orelse return error.McpSseDisconnected;
            while (true) {
                const evt = try readSseEvent(self.allocator, reader, &state.sse_buf) orelse {
                    return error.McpSseDisconnected;
                };
                defer {
                    if (evt.event) |e| self.allocator.free(e);
                    if (evt.data) |d| self.allocator.free(d);
                }
                // Per the SSE spec, an event with no `event:` field defaults
                // to type "message" — JSON-RPC responses are commonly sent
                // that way, so a null event type must be accepted too.
                const is_message = if (evt.event) |et| std.mem.eql(u8, et, "message") else true;
                if (is_message) {
                    if (evt.data) |d| {
                        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, resp_arena, d, .{ .allocate = .alloc_always });
                        // Match the response to our request id when present.
                        if (parsed == .object) {
                            if (parsed.object.get("id")) |idv| {
                                var id_buf: [32]u8 = undefined;
                                const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{rid}) catch "";
                                const matches = switch (idv) {
                                    .integer => idv.integer == rid,
                                    .string => std.mem.eql(u8, idv.string, id_str),
                                    else => false,
                                };
                                if (!matches) continue;
                            } else {
                                // No id: skip to avoid matching unrelated messages
                                continue;
                            }
                        } else {
                            continue;
                        }
                        return extractResult(parsed, rpc_err);
                    }
                }
            }
        }

        if (response.head.status != .ok) {
            return error.McpSseHttpError;
        }

        // Response has body — parse directly
        const resp_body = try readBody(&response, 10 * 1024 * 1024, self.allocator);
        defer self.allocator.free(resp_body);

        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, resp_arena, resp_body, .{ .allocate = .alloc_always });
        return extractResult(parsed, rpc_err);
    }

    // ── High-level MCP operations ──────────────────────────────────────

    pub fn listTools(self: *Client, allocator: std.mem.Allocator, params_arena: std.mem.Allocator) ![]llm.ToolDef {
        const result = self.sendRequest("tools/list", null, params_arena, null) catch |err| {
            std.log.warn("MCP '{s}' tools/list failed: {}", .{ self.server_name, err });
            return try allocator.alloc(llm.ToolDef, 0);
        };
        if (result != .object) return try allocator.alloc(llm.ToolDef, 0);
        const tools_arr = result.object.get("tools") orelse return try allocator.alloc(llm.ToolDef, 0);
        if (tools_arr != .array) return try allocator.alloc(llm.ToolDef, 0);

        const prefix = try std.fmt.allocPrint(allocator, "mcp/{s}/", .{self.server_name});
        defer allocator.free(prefix);

        var defs = try std.ArrayList(llm.ToolDef).initCapacity(allocator, tools_arr.array.items.len);
        errdefer {
            for (defs.items) |*d| d.deinit(allocator);
            defs.deinit(allocator);
        }
        for (tools_arr.array.items) |item| {
            if (item != .object) continue;
            const name_val = item.object.get("name") orelse continue;
            if (name_val != .string or name_val.string.len == 0) continue;
            const desc_str = if (item.object.get("description")) |dv| (if (dv == .string) dv.string else "") else "";
            const schema_val = item.object.get("inputSchema") orelse continue;

            const prefixed_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, name_val.string });
            const full_desc = try std.fmt.allocPrint(allocator, "{s} (MCP server: {s})", .{ desc_str, self.server_name });

            try defs.append(allocator, .{
                .name = prefixed_name,
                .description = full_desc,
                .parameters = schema_val,
            });
        }
        return defs.toOwnedSlice(allocator);
    }

    pub fn callTool(self: *Client, tool_name: []const u8, arguments_json: []const u8, allocator: std.mem.Allocator) !tool.Result {
        const prefix = try std.fmt.allocPrint(allocator, "mcp/{s}/", .{self.server_name});
        defer allocator.free(prefix);
        if (!std.mem.startsWith(u8, tool_name, prefix)) return error.McpInvalidToolName;
        const actual_name = tool_name[prefix.len..];
        for (actual_name) |c| {
            if (c < 0x20 or c == 0x7f) return error.McpInvalidToolName;
        }
        if (std.mem.indexOfAny(u8, actual_name, "\"\\") != null) return error.McpInvalidToolName;

        // Build params JSON: {"name":"...","arguments":<value>} when arguments present
        const trimmed = std.mem.trim(u8, arguments_json, " \t\r\n");
        const has_args = trimmed.len > 0 and !std.mem.eql(u8, trimmed, "null");
        const params_json = if (has_args)
            try std.fmt.allocPrint(allocator, "{{\"name\":\"{s}\",\"arguments\":{s}}}", .{ actual_name, trimmed })
        else
            try std.fmt.allocPrint(allocator, "{{\"name\":\"{s}\"}}", .{actual_name});
        defer allocator.free(params_json);

        var resp_arena = std.heap.ArenaAllocator.init(allocator);
        defer resp_arena.deinit();
        var rpc_err = RpcError{};
        const result = self.sendRequest("tools/call", params_json, resp_arena.allocator(), &rpc_err) catch |err| {
            // JSON-RPC error responses carry the server's message — surface it
            // instead of a bare enum name.
            if (err == error.McpError and rpc_err.message.len > 0) {
                const err_msg = try std.fmt.allocPrint(allocator, "MCP error {d} from '{s}/{s}': {s}", .{ rpc_err.code, self.server_name, actual_name, rpc_err.message });
                return tool.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
            }
            const err_msg = try std.fmt.allocPrint(allocator, "MCP call '{s}/{s}' failed: {}", .{ self.server_name, actual_name, err });
            return tool.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
        };

        const content = parseContent(allocator, result) catch |err| {
            const err_msg = try std.fmt.allocPrint(allocator, "MCP parse failed: {}", .{err});
            return tool.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
        };
        return tool.Result{ .stdout = content, .stderr = "", .exit_code = 0, .owns_stdout = true, .owns_stderr = false };
    }
};

// ── Tests ──────────────────────────────────────────────────────────────────

test "buildRequestBody without params" {
    const allocator = std.testing.allocator;
    const body = try buildRequestBody(allocator, "tools/list", null, 1);
    defer allocator.free(body);
    try std.testing.expect(std.mem.containsAtLeast(u8, body, 1, "\"method\":\"tools/list\""));
    try std.testing.expect(!std.mem.containsAtLeast(u8, body, 1, "params"));
}

test "buildRequestBody with params" {
    const allocator = std.testing.allocator;
    const body = try buildRequestBody(allocator, "tools/call", "{\"name\":\"test\"}", 1);
    defer allocator.free(body);
    try std.testing.expect(std.mem.containsAtLeast(u8, body, 1, "\"method\":\"tools/call\""));
    try std.testing.expect(std.mem.containsAtLeast(u8, body, 1, "\"params\":{\"name\":\"test\"}"));
}

test "extractResult valid response" {
    const allocator = std.testing.allocator;
    const json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}]}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const result = try extractResult(parsed.value, null);
    try std.testing.expect(result == .object);
    try std.testing.expect(result.object.get("content") != null);
}

test "extractResult error response" {
    const allocator = std.testing.allocator;
    const json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectError(error.McpError, extractResult(parsed.value, null));
}

test "extractResult missing result" {
    const allocator = std.testing.allocator;
    const json = "{\"jsonrpc\":\"2.0\",\"id\":1}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectError(error.McpInvalidResponse, extractResult(parsed.value, null));
}

test "extractResult non-object" {
    const allocator = std.testing.allocator;
    const json = "[1,2,3]";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectError(error.McpInvalidResponse, extractResult(parsed.value, null));
}

test "extractResult surfaces rpc error details" {
    const allocator = std.testing.allocator;
    const json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    var rpc_err = RpcError{};
    try std.testing.expectError(error.McpError, extractResult(parsed.value, &rpc_err));
    try std.testing.expectEqual(@as(i64, -32600), rpc_err.code);
    try std.testing.expectEqualStrings("Invalid Request", rpc_err.message);
}

test "buildRequestBody uses provided id" {
    const allocator = std.testing.allocator;
    const body = try buildRequestBody(allocator, "tools/list", null, 42);
    defer allocator.free(body);
    try std.testing.expect(std.mem.containsAtLeast(u8, body, 1, "\"id\":42"));
}

test "parseContent text content" {
    const allocator = std.testing.allocator;
    const json = "{\"content\":[{\"type\":\"text\",\"text\":\"hello world\"}]}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const content = try parseContent(allocator, parsed.value);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("hello world", content);
}

test "parseContent empty content array" {
    const allocator = std.testing.allocator;
    const json = "{\"content\":[]}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const content = try parseContent(allocator, parsed.value);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("", content);
}

test "parseContent missing content" {
    const allocator = std.testing.allocator;
    const json = "{\"result\":\"no content here\"}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectError(error.McpMissingContent, parseContent(allocator, parsed.value));
}

test "parseContent non-object" {
    const allocator = std.testing.allocator;
    const json = "\"just a string\"";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectError(error.McpInvalidResponse, parseContent(allocator, parsed.value));
}
