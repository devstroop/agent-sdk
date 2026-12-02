//! Session JSON serialization/deserialization.
//!
//! Pure data transform — no filesystem I/O. Converts between `Session` structs
//! and minified JSON strings for persistence. Used by agent-cli's persistence.zig.
//!
//! ## JSON Format
//! ```json
//! {
//!   "id": "1748123456789",
//!   "title": "Fix login bug",
//!   "agent": "build",
//!   "model": { "providerID": "opencode", "id": "deepseek-v4-flash-free" },
//!   "created": 1748123456,
//!   "updated": 1748123500,
//!   "messages": [
//!     { "role": "system", "content": "..." },
//!     { "role": "user", "content": "..." },
//!     { "role": "assistant", "content": "...", "tool_calls": [...] },
//!     { "role": "tool", "tool_call_id": "...", "content": "..." }
//!   ],
//!   "tokens": { "input": 1500, "output": 800 }
//! }
//! ```

const std = @import("std");
const json = std.json;
const session_mod = @import("session.zig");
const llm = @import("llm.zig");

/// Parse a session from JSON text.
/// The returned Session owns all its memory — caller must call session.deinit().
pub fn parse(allocator: std.mem.Allocator, content: []const u8) !session_mod.Session {
    const parsed = try json.parseFromSlice(json.Value, allocator, content, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidSession;

    const obj = root.object;

    var id: ?[]u8 = null;
    var title: ?[]u8 = null;
    var agent: ?[]u8 = null;
    var provider_id: ?[]u8 = null;
    var model_id: ?[]u8 = null;

    errdefer {
        if (id) |v| allocator.free(v);
        if (title) |v| allocator.free(v);
        if (agent) |v| allocator.free(v);
        if (provider_id) |v| allocator.free(v);
        if (model_id) |v| allocator.free(v);
    }

    id = try allocator.dupe(u8, getString(obj, "id") orelse return error.InvalidSession);
    title = try allocator.dupe(u8, getString(obj, "title") orelse "New session");
    if (getString(obj, "agent")) |a| {
        agent = try allocator.dupe(u8, a);
    }

    if (obj.get("model")) |m| {
        if (m == .object) {
            if (getString(m.object, "providerID")) |p| {
                provider_id = try allocator.dupe(u8, p);
            }
            if (getString(m.object, "id")) |mid| {
                model_id = try allocator.dupe(u8, mid);
            }
        }
    }

    var messages = try std.ArrayList(llm.Message).initCapacity(allocator, 0);
    errdefer {
        for (messages.items) |*msg| msg.deinit(allocator);
        messages.deinit(allocator);
    }

    if (obj.get("messages")) |msgs_val| {
        if (msgs_val == .array) {
            for (msgs_val.array.items) |item| {
                if (item != .object) continue;
                const mo = item.object;
                const role = try allocator.dupe(u8, getString(mo, "role") orelse "user");
                var role_owned = true;
                errdefer if (role_owned) allocator.free(role);
                const content_str = try allocator.dupe(u8, getString(mo, "content") orelse "");
                var content_owned = true;
                errdefer if (content_owned) allocator.free(content_str);

                var tool_calls: ?[]llm.ToolCall = null;
                errdefer if (tool_calls) |tc| {
                    for (tc) |*t| t.deinit(allocator);
                    allocator.free(tc);
                };
                if (mo.get("tool_calls")) |tcs_val| {
                    if (tcs_val == .array and tcs_val.array.items.len > 0) {
                        const tcs = try allocator.alloc(llm.ToolCall, tcs_val.array.items.len);
                        var tcs_done: usize = 0;
                        errdefer {
                            for (tcs[0..tcs_done]) |*tc| tc.deinit(allocator);
                            allocator.free(tcs);
                        }
                        for (tcs_val.array.items, 0..) |tc_item, i| {
                            // On malformed entries just return: the errdefer
                            // above frees tcs[0..tcs_done] and the allocation
                            // itself, so manual cleanup here would double-free.
                            if (tc_item != .object) return error.InvalidSession;
                            const tc_obj = tc_item.object;
                            const func_val = tc_obj.get("function") orelse return error.InvalidSession;
                            if (func_val != .object) return error.InvalidSession;
                            const func_obj = func_val.object;
                            const id_d = try allocator.dupe(u8, getString(tc_obj, "id") orelse "");
                            errdefer allocator.free(id_d);
                            const name_d = try allocator.dupe(u8, getString(func_obj, "name") orelse "");
                            errdefer allocator.free(name_d);
                            const args_d = try allocator.dupe(u8, getString(func_obj, "arguments") orelse "");
                            errdefer allocator.free(args_d);
                            tcs[i] = .{
                                .id = id_d,
                                .name = name_d,
                                .arguments = args_d,
                            };
                            tcs_done = i + 1;
                        }
                        tool_calls = tcs;
                    }
                }

                const tool_call_id = if (getString(mo, "tool_call_id")) |tcid| try allocator.dupe(u8, tcid) else null;
                var tcid_owned = true;
                errdefer {
                    if (tcid_owned) if (tool_call_id) |t| allocator.free(t);
                }

                try messages.append(allocator, .{
                    .role = role,
                    .content = content_str,
                    .tool_calls = tool_calls,
                    .tool_call_id = tool_call_id,
                });
                role_owned = false;
                content_owned = false;
                tcid_owned = false;
            }
        }
    }

    var total_input_tokens: u64 = 0;
    var total_output_tokens: u64 = 0;
    if (obj.get("tokens")) |tokens_val| {
        if (tokens_val == .object) {
            if (tokens_val.object.get("input")) |v| {
                if (v == .integer and v.integer >= 0) total_input_tokens = @intCast(v.integer);
            }
            if (tokens_val.object.get("output")) |v| {
                if (v == .integer and v.integer >= 0) total_output_tokens = @intCast(v.integer);
            }
        }
    }

    const id_val = id.?;
    const title_val = title.?;
    const slug_val = try allocator.dupe(u8, id_val);
    return session_mod.Session{
        .allocator = allocator,
        .id = id_val,
        .slug = slug_val,
        .title = title_val,
        .agent = agent,
        .model_id = model_id,
        .provider_id = provider_id,
        .messages = messages,
        .total_input_tokens = total_input_tokens,
        .total_output_tokens = total_output_tokens,
        .loaded_skills = std.StringHashMap(void).init(allocator),
    };
}

/// Serialize a session to a minified JSON string.
/// Caller owns returned string — free with allocator.free().
pub fn serialize(allocator: std.mem.Allocator, session: *const session_mod.Session) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ja = arena.allocator();

    var root = try json.ObjectMap.init(ja, &.{}, &.{});
    try root.put(ja, "id", .{ .string = session.id });
    try root.put(ja, "title", .{ .string = session.title });
    if (session.agent) |a| try root.put(ja, "agent", .{ .string = a });

    var model_obj = try json.ObjectMap.init(ja, &.{}, &.{});
    if (session.provider_id) |pid| try model_obj.put(ja, "providerID", .{ .string = pid });
    if (session.model_id) |mid| try model_obj.put(ja, "id", .{ .string = mid });
    if (model_obj.count() > 0) try root.put(ja, "model", .{ .object = model_obj });

    var msgs_arr = json.Array.init(ja);
    for (session.messages.items) |msg| {
        var msg_obj = try json.ObjectMap.init(ja, &.{}, &.{});
        try msg_obj.put(ja, "role", .{ .string = msg.role });
        try msg_obj.put(ja, "content", .{ .string = msg.content });
        if (msg.tool_call_id) |tcid| {
            try msg_obj.put(ja, "tool_call_id", .{ .string = tcid });
        }
        if (msg.tool_calls) |tcs| {
            var tc_arr = json.Array.init(ja);
            for (tcs) |tc| {
                var tc_obj = try json.ObjectMap.init(ja, &.{}, &.{});
                try tc_obj.put(ja, "id", .{ .string = tc.id });
                try tc_obj.put(ja, "type", .{ .string = "function" });
                var func_obj = try json.ObjectMap.init(ja, &.{}, &.{});
                try func_obj.put(ja, "name", .{ .string = tc.name });
                try func_obj.put(ja, "arguments", .{ .string = tc.arguments });
                try tc_obj.put(ja, "function", .{ .object = func_obj });
                try tc_arr.append(.{ .object = tc_obj });
            }
            try msg_obj.put(ja, "tool_calls", .{ .array = tc_arr });
        }
        try msgs_arr.append(.{ .object = msg_obj });
    }
    try root.put(ja, "messages", .{ .array = msgs_arr });

    var tokens_obj = try json.ObjectMap.init(ja, &.{}, &.{});
    try tokens_obj.put(ja, "input", .{ .integer = std.math.cast(i64, session.total_input_tokens) orelse std.math.maxInt(i64) });
    try tokens_obj.put(ja, "output", .{ .integer = std.math.cast(i64, session.total_output_tokens) orelse std.math.maxInt(i64) });
    try root.put(ja, "tokens", .{ .object = tokens_obj });

    const json_val = json.Value{ .object = root };
    return json.Stringify.valueAlloc(allocator, json_val, .{ .whitespace = .minified });
}

fn getString(obj: json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "parseSession round-trip" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    const json_text =
        \\{
        \\  "id": "test-123",
        \\  "title": "Test Session",
        \\  "agent": "build",
        \\  "model": { "providerID": "opencode", "id": "deepseek-v4-flash-free" },
        \\  "created": 1718000000,
        \\  "updated": 1718000500,
        \\  "messages": [
        \\    { "role": "system", "content": "You are a helpful assistant." },
        \\    { "role": "user", "content": "Hello!" },
        \\    { "role": "assistant", "content": "", "tool_calls": [{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}] },
        \\    { "role": "tool", "content": "file1.txt", "tool_call_id": "call_1" }
        \\  ],
        \\  "tokens": { "input": 100, "output": 50 }
        \\}
    ;

    var session = try parse(allocator, json_text);
    defer session.deinit();

    try testing.expectEqualStrings(session.id, "test-123");
    try testing.expectEqualStrings(session.title, "Test Session");
    try testing.expectEqualStrings(session.agent.?, "build");
    try testing.expectEqualStrings(session.provider_id.?, "opencode");
    try testing.expectEqualStrings(session.model_id.?, "deepseek-v4-flash-free");
    try testing.expectEqual(session.messages.items.len, 4);
    try testing.expectEqualStrings(session.messages.items[0].role, "system");
    try testing.expectEqualStrings(session.messages.items[0].content, "You are a helpful assistant.");
    try testing.expectEqualStrings(session.messages.items[1].role, "user");
    try testing.expectEqualStrings(session.messages.items[1].content, "Hello!");
    try testing.expectEqualStrings(session.messages.items[2].role, "assistant");
    try testing.expect(session.messages.items[2].tool_calls != null);
    try testing.expectEqual(session.messages.items[2].tool_calls.?.len, 1);
    try testing.expectEqualStrings(session.messages.items[2].tool_calls.?[0].name, "bash");
    try testing.expectEqualStrings(session.messages.items[3].role, "tool");
    try testing.expectEqualStrings(session.messages.items[3].content, "file1.txt");
    try testing.expectEqualStrings(session.messages.items[3].tool_call_id.?, "call_1");
    try testing.expectEqual(session.total_input_tokens, 100);
    try testing.expectEqual(session.total_output_tokens, 50);
}

test "parseSession minimal" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    const json_text =
        \\{ "id": "minimal", "title": "", "messages": [] }
    ;

    var session = try parse(allocator, json_text);
    defer session.deinit();
    try testing.expectEqualStrings(session.id, "minimal");
    try testing.expectEqual(session.messages.items.len, 0);
    try testing.expect(session.agent == null);
}

test "parseSession preserves tool_call_id on tool messages" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    // Regression: tool_call_id was dropped in some codepaths, causing DeepSeek 400 errors.
    const json_text =
        \\{
        \\  "id": "tc-test",
        \\  "title": "Tool Call ID Test",
        \\  "messages": [
        \\    { "role": "user", "content": "run ls" },
        \\    { "role": "assistant", "content": "", "tool_calls": [{"id":"call_abc","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}] },
        \\    { "role": "tool", "content": "file1.txt\nfile2.txt", "tool_call_id": "call_abc" }
        \\  ]
        \\}
    ;

    var session = try parse(allocator, json_text);
    defer session.deinit();

    try testing.expectEqual(session.messages.items.len, 3);

    // Assistant message: tool_calls present with correct fields
    const asst = session.messages.items[1];
    try testing.expectEqualStrings(asst.role, "assistant");
    try testing.expect(asst.tool_calls != null);
    try testing.expectEqual(asst.tool_calls.?.len, 1);
    try testing.expectEqualStrings(asst.tool_calls.?[0].id, "call_abc");
    try testing.expectEqualStrings(asst.tool_calls.?[0].name, "bash");
    try testing.expectEqualStrings(asst.tool_calls.?[0].arguments, "{\"command\":\"ls\"}");

    // Tool message: tool_call_id MUST be present
    const tool_msg = session.messages.items[2];
    try testing.expectEqualStrings(tool_msg.role, "tool");
    try testing.expect(tool_msg.tool_call_id != null);
    try testing.expectEqualStrings(tool_msg.tool_call_id.?, "call_abc");
    try testing.expectEqualStrings(tool_msg.content, "file1.txt\nfile2.txt");
}

test "parseSession: tool message missing tool_call_id still parses" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    // Graceful: tool message without tool_call_id should parse (even if LLM rejects it)
    const json_text =
        \\{
        \\  "id": "no-tcid",
        \\  "title": "Missing ToolCallID",
        \\  "messages": [
        \\    { "role": "tool", "content": "some output" }
        \\  ]
        \\}
    ;

    var session = try parse(allocator, json_text);
    defer session.deinit();

    try testing.expectEqual(session.messages.items.len, 1);
    try testing.expectEqualStrings(session.messages.items[0].role, "tool");
    try testing.expect(session.messages.items[0].tool_call_id == null);
}

test "serialize: round-trip parse→serialize→parse preserves fields" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    // Parse, serialize, parse again — all fields must survive the round-trip
    const json_text =
        \\{
        \\  "id": "rt-test",
        \\  "title": "Roundtrip",
        \\  "agent": "plan",
        \\  "model": { "providerID": "test", "id": "test-model" },
        \\  "messages": [
        \\    { "role": "user", "content": "hi" },
        \\    { "role": "assistant", "content": "", "tool_calls": [{"id":"call_1","type":"function","function":{"name":"read","arguments":"{\"path\":\"/tmp\"}"}}] },
        \\    { "role": "tool", "content": "ok", "tool_call_id": "call_1" }
        \\  ],
        \\  "tokens": { "input": 10, "output": 5 }
        \\}
    ;

    var session1 = try parse(allocator, json_text);
    defer session1.deinit();

    const serialized = try serialize(allocator, &session1);
    defer allocator.free(serialized);

    var session2 = try parse(allocator, serialized);
    defer session2.deinit();

    try testing.expectEqualStrings(session2.id, session1.id);
    try testing.expectEqualStrings(session2.title, session1.title);
    try testing.expectEqualStrings(session2.agent.?, session1.agent.?);
    try testing.expectEqualStrings(session2.provider_id.?, session1.provider_id.?);
    try testing.expectEqualStrings(session2.model_id.?, session1.model_id.?);
    try testing.expectEqual(session2.messages.items.len, session1.messages.items.len);
    try testing.expectEqual(session2.total_input_tokens, session1.total_input_tokens);
    try testing.expectEqual(session2.total_output_tokens, session1.total_output_tokens);

    // Check tool_call_id preserved
    try testing.expectEqualStrings(session2.messages.items[2].tool_call_id.?, "call_1");
}
