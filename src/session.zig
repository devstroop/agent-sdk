const std = @import("std");
const llm = @import("llm.zig");
const sandbox_mod = @import("core/sandbox.zig");
const core_run = @import("core/run.zig");
const event_mod = @import("core/event.zig");
const run_store_mod = @import("state/run_store.zig");
const permission_mod = @import("control/permission.zig");

pub const Session = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    slug: []const u8,
    title: []const u8,
    agent: ?[]const u8,
    model_id: ?[]const u8,
    provider_id: ?[]const u8,
    messages: std.ArrayList(llm.Message) = .empty,
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    /// Skills already loaded this session (prevents re-loading same skill body)
    loaded_skills: std.StringHashMap(void) = undefined,
    /// Permission rules for this session (created lazily by the runtime).
    /// User-granted "always allow" rules persist across turns.
    permissions: ?permission_mod.Manager = null,
    sandbox: ?sandbox_mod.ExecutionEnvironment = null,
    run: ?*core_run.Run = null,
    event_sink: ?event_mod.EventSink = null,
    run_store: ?*run_store_mod.RunStore = null,
    checkpoint_dir: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, opts: CreateOptions) !Session {
        const id = if (opts.id) |sid|
            try allocator.dupe(u8, sid)
        else
            try allocator.dupe(u8, "agent-session");
        errdefer allocator.free(id);
        const slug = try allocator.dupe(u8, opts.slug orelse "agent-session");
        errdefer allocator.free(slug);
        const title = try allocator.dupe(u8, opts.title orelse "New session");
        errdefer allocator.free(title);
        const agent = if (opts.agent) |a| try allocator.dupe(u8, a) else null;
        errdefer if (agent) |a| allocator.free(a);
        const model_id = if (opts.model_id) |m| try allocator.dupe(u8, m) else null;
        errdefer if (model_id) |m| allocator.free(m);
        const provider_id = if (opts.provider_id) |p| try allocator.dupe(u8, p) else null;
        errdefer if (provider_id) |p| allocator.free(p);
        return Session{
            .allocator = allocator,
            .id = id,
            .slug = slug,
            .title = title,
            .agent = agent,
            .model_id = model_id,
            .provider_id = provider_id,
            .loaded_skills = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *Session) void {
        const a = self.allocator;
        a.free(self.id);
        a.free(self.slug);
        a.free(self.title);
        if (self.agent) |v| a.free(v);
        if (self.model_id) |v| a.free(v);
        if (self.provider_id) |v| a.free(v);
        if (self.checkpoint_dir) |v| a.free(v);
        if (self.sandbox) |env| env.deinit(a);
        self.sandbox = null;
        if (self.permissions) |*pm| {
            pm.deinit();
            self.permissions = null;
        }
        // Free loaded_skills keys (values are void, no deinit needed)
        {
            var it = self.loaded_skills.keyIterator();
            while (it.next()) |key| a.free(key.*);
            self.loaded_skills.deinit();
        }
        for (self.messages.items) |*msg| msg.deinit(a);
        self.messages.deinit(a);
    }

    pub fn addMessage(self: *Session, msg: llm.Message) !void {
        try self.messages.append(self.allocator, msg);
    }

    pub fn addToolResult(self: *Session, call_id: []const u8, output: []const u8, is_error: bool) !void {
        const prefix = if (is_error) "Error: " else "";
        const full = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ prefix, output });
        errdefer self.allocator.free(full);
        const role = try self.allocator.dupe(u8, "tool");
        errdefer self.allocator.free(role);
        const cid = try self.allocator.dupe(u8, call_id);
        errdefer self.allocator.free(cid);
        const msg = llm.Message{
            .role = role,
            .content = full,
            .tool_call_id = cid,
        };
        try self.messages.append(self.allocator, msg);
    }

    /// Estimate the serialized size of a message in approximate tokens,
    /// including tool_calls ids/names/arguments and tool_call_id payloads.
    fn messageTokenEstimate(msg: *const llm.Message) u64 {
        var est: u64 = @as(u64, msg.role.len) + @as(u64, msg.content.len);
        if (msg.tool_call_id) |id| est += id.len;
        if (msg.tool_calls) |tcs| {
            for (tcs) |tc| {
                est += tc.id.len + tc.name.len + tc.arguments.len;
            }
        }
        return est / 4 + 1;
    }

    pub fn buildMessages(self: *Session, max_tokens: ?u64) []const llm.Message {
        const items = self.messages.items;
        const limit = max_tokens orelse return items;
        if (items.len == 0) return items;
        // Select the most recent messages that fit within the token budget.
        var used: u64 = 0;
        var start: usize = items.len;
        var i: usize = items.len;
        while (i > 0) {
            i -= 1;
            const msg = &items[i];
            const est = messageTokenEstimate(msg);
            const would_exceed = if (used <= limit) est > limit - used else true;
            if (would_exceed and start != items.len) break;
            used += est;
            start = i;
            if (used >= limit) break;
        }
        if (start > items.len) start = items.len;
        // Never cut in the middle of a tool-call sequence: extend the window
        // backwards until the boundary sits between a user/system message and
        // the next message, so an assistant tool_calls message is always
        // accompanied by its tool results (providers reject orphaned halves).
        while (start > 0) {
            const prev = &items[start - 1];
            const cur = &items[start];
            const prev_is_boundary = std.mem.eql(u8, prev.role, "user") or std.mem.eql(u8, prev.role, "system");
            if (prev_is_boundary) break;
            // A "tool" result must be preceded by its assistant tool_calls
            // message; an assistant tool_calls message must be followed by its
            // results. Extending backwards keeps each group intact.
            if (std.mem.eql(u8, cur.role, "tool") or
                (std.mem.eql(u8, prev.role, "assistant") and prev.tool_calls != null))
            {
                start -= 1;
                continue;
            }
            break;
        }
        return items[start..];
    }

    pub fn estimatedTokens(self: *const Session) u64 {
        var total: u64 = 0;
        for (self.messages.items) |*msg| {
            total += messageTokenEstimate(msg);
        }
        return total;
    }

    /// Create an isolated sub-agent session inheriting provider/model from a parent session.
    /// The sub-agent session starts with the system prompt already injected as the first message.
    pub fn initSubAgent(
        allocator: std.mem.Allocator,
        parent: *const Session,
        agent_name: []const u8,
        system_prompt: []const u8,
        task_id: []const u8,
    ) !Session {
        const title = try std.fmt.allocPrint(allocator, "sub:{s}:{s}", .{ agent_name, task_id });
        defer allocator.free(title);
        var s = try Session.init(allocator, .{
            .id = task_id,
            .slug = task_id,
            .title = title,
            .agent = agent_name,
            .model_id = parent.model_id,
            .provider_id = parent.provider_id,
        });
        errdefer s.deinit();
        // Inject the sub-agent's system prompt as the first message.
        const role = try allocator.dupe(u8, "system");
        const content = try allocator.dupe(u8, system_prompt);
        s.addMessage(.{
            .role = role,
            .content = content,
        }) catch |err| {
            allocator.free(role);
            allocator.free(content);
            return err;
        };
        return s;
    }
};

pub const CreateOptions = struct {
    id: ?[]const u8 = null,
    slug: ?[]const u8 = null,
    title: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    model_id: ?[]const u8 = null,
    provider_id: ?[]const u8 = null,
};

test "init: all fields set" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var s = try Session.init(allocator, .{
        .id = "test-id",
        .slug = "test-slug",
        .title = "test-title",
        .agent = "test-agent",
        .model_id = "test-model",
        .provider_id = "test-provider",
    });
    defer s.deinit();
    try testing.expectEqualStrings(s.id, "test-id");
    try testing.expectEqualStrings(s.slug, "test-slug");
    try testing.expectEqualStrings(s.title, "test-title");
    try testing.expectEqualStrings(s.agent.?, "test-agent");
    try testing.expectEqualStrings(s.model_id.?, "test-model");
    try testing.expectEqualStrings(s.provider_id.?, "test-provider");
    try testing.expectEqual(s.messages.items.len, 0);
}

test "init: defaults" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var s = try Session.init(allocator, .{});
    defer s.deinit();
    try testing.expect(s.agent == null);
    try testing.expect(s.model_id == null);
    try testing.expect(s.provider_id == null);
    try testing.expectEqualStrings(s.title, "New session");
}

test "addMessage: appends and deinit cleans up" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var s = try Session.init(allocator, .{});
    defer s.deinit();
    try s.addMessage(.{ .role = try allocator.dupe(u8, "user"), .content = try allocator.dupe(u8, "hello") });
    try s.addMessage(.{ .role = try allocator.dupe(u8, "assistant"), .content = try allocator.dupe(u8, "hi") });
    try testing.expectEqual(s.messages.items.len, 2);
    try testing.expectEqualStrings(s.messages.items[0].content, "hello");
    try testing.expectEqualStrings(s.messages.items[1].content, "hi");
}

test "addToolResult: formats output" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var s = try Session.init(allocator, .{});
    defer s.deinit();
    try s.addToolResult("call_1", "ls output", false);
    try testing.expectEqual(s.messages.items.len, 1);
    try testing.expectEqualStrings(s.messages.items[0].role, "tool");
    try testing.expectEqualStrings(s.messages.items[0].content, "ls output");
    try testing.expectEqualStrings(s.messages.items[0].tool_call_id.?, "call_1");
}

test "addToolResult: formats error" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var s = try Session.init(allocator, .{});
    defer s.deinit();
    try s.addToolResult("call_2", "command not found", true);
    try testing.expectEqualStrings(s.messages.items[0].content, "Error: command not found");
}

test "estimatedTokens: basic" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var s = try Session.init(allocator, .{});
    defer s.deinit();
    try s.addMessage(.{ .role = try allocator.dupe(u8, "user"), .content = try allocator.dupe(u8, "four") });
    // role="user" (4) + content="four" (4) = 8 bytes; estimate = 8/4 + 1 = 3
    // (the +1 accounts for per-message framing overhead).
    try testing.expectEqual(s.estimatedTokens(), 3);
}

test "initSubAgent: inherits parent model and has system prompt" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var parent = try Session.init(allocator, .{
        .id = "parent-session",
        .model_id = "claude-sonnet",
        .provider_id = "anthropic",
    });
    defer parent.deinit();

    var sub = try Session.initSubAgent(allocator, &parent, "explore", "You are an explorer.", "task-001");
    defer sub.deinit();

    try testing.expectEqualStrings(sub.agent.?, "explore");
    try testing.expectEqualStrings(sub.model_id.?, "claude-sonnet");
    try testing.expectEqualStrings(sub.provider_id.?, "anthropic");
    try testing.expectEqual(sub.messages.items.len, 1);
    try testing.expectEqualStrings(sub.messages.items[0].role, "system");
    try testing.expectEqualStrings(sub.messages.items[0].content, "You are an explorer.");
}

test "initSubAgent: isolation from parent" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var parent = try Session.init(allocator, .{ .id = "parent" });
    defer parent.deinit();
    try parent.addMessage(.{ .role = try allocator.dupe(u8, "user"), .content = try allocator.dupe(u8, "hello") });

    var sub = try Session.initSubAgent(allocator, &parent, "general", "You are a helper.", "task-002");
    defer sub.deinit();

    // Sub-agent session should be isolated — no parent messages
    try testing.expectEqual(sub.messages.items.len, 1);
    try testing.expectEqualStrings(sub.messages.items[0].role, "system");
    // Parent should still have its own messages
    try testing.expectEqual(parent.messages.items.len, 1);
}
