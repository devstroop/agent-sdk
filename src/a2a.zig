const std = @import("std");
const llm = @import("llm.zig");
const tool = @import("tool.zig");
const session_mod = @import("session.zig");
const agent_mod = @import("agent.zig");
const processor = @import("processor.zig");

/// Lifecycle states for a sub-agent task.
pub const TaskState = enum {
    submitted,
    working,
    completed,
    failed,
    cancelled,
    rejected,
    input_required,

    pub fn isTerminal(self: TaskState) bool {
        return switch (self) {
            .completed, .failed, .cancelled, .rejected => true,
            else => false,
        };
    }

    pub fn isInterrupted(self: TaskState) bool {
        return switch (self) {
            .input_required => true,
            else => false,
        };
    }
};

/// Status container for a sub-agent task.
pub const TaskStatus = struct {
    state: TaskState,
    message: ?[]const u8,

    pub fn deinit(self: *const TaskStatus, allocator: std.mem.Allocator) void {
        if (self.message) |m| allocator.free(m);
    }
};

/// A typed content part within an artifact or message.
pub const Part = union(enum) {
    text: []const u8,
    file_path: []const u8,

    pub fn deinit(self: *Part, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .text => |t| allocator.free(t),
            .file_path => |f| allocator.free(f),
        }
    }
};

/// A named deliverable produced by a sub-agent.
pub const Artifact = struct {
    artifact_id: []const u8,
    name: ?[]const u8,
    description: ?[]const u8,
    parts: []Part,

    pub fn deinit(self: *const Artifact, allocator: std.mem.Allocator) void {
        allocator.free(self.artifact_id);
        if (self.name) |n| allocator.free(n);
        if (self.description) |d| allocator.free(d);
        for (self.parts) |*p| p.deinit(allocator);
        allocator.free(self.parts);
    }
};

/// A sub-agent task — the unit of delegation.
pub const SubAgentTask = struct {
    id: []const u8,
    status: TaskStatus,
    artifacts: []Artifact,
    history: []llm.Message,

    pub fn deinit(self: *const SubAgentTask, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        self.status.deinit(allocator);
        for (self.artifacts) |*a| a.deinit(allocator);
        allocator.free(self.artifacts);
        for (self.history) |*m| m.deinit(allocator);
        allocator.free(self.history);
    }
};

/// Callback interface for observing sub-agent progress.
pub const SubAgentCallback = struct {
    context: *anyopaque,

    onStatusChange: *const fn (ctx: *anyopaque, task_id: []const u8, state: TaskState, message: ?[]const u8) void,
    onArtifact: *const fn (ctx: *anyopaque, task_id: []const u8, artifact: *const Artifact) void,
    onToken: llm.OnToken,

    pub fn noop() SubAgentCallback {
        const nop = struct {
            fn statusChange(_: *anyopaque, _: []const u8, _: TaskState, _: ?[]const u8) void {}
            fn artifact(_: *anyopaque, _: []const u8, _: *const Artifact) void {}
            fn token(_: *anyopaque, _: []const u8) void {}
        };
        return SubAgentCallback{
            .context = undefined,
            .onStatusChange = nop.statusChange,
            .onArtifact = nop.artifact,
            .onToken = .{ .context = undefined, .callback = nop.token },
        };
    }
};

/// Options for spawning a sub-agent.
pub const SpawnOptions = struct {
    /// Tool names the sub-agent is allowed to use. Null means same tools as parent.
    allowed_tools: ?[]const []const u8 = null,
    /// Maximum turns before forced exit. Default 8.
    max_turns: u32 = 8,
    /// Token budget that triggers internal compaction. Default 4000.
    token_budget: u64 = 4000,
    /// Wall-clock timeout in milliseconds. Null means no timeout.
    timeout_ms: ?u64 = null,
};

// ─── spawnSubAgent ────────────────────────────────────────────────────────

/// Errors that can occur during sub-agent spawning.
pub const SpawnError = error{
    UnknownAgent,
    OutOfMemory,
    SpawnFailed,
};

/// Spawn a sub-agent with a full agentic loop (tools, iteration, callbacks).
///
/// Creates an isolated session, injects the agent's system prompt, filters tools
/// based on agent capabilities, and runs a full tool-calling loop. The sub-agent
/// operates in-process — no JSON-RPC or HTTP binding.
///
/// Progress is reported via `callback`: status changes, token streaming, and
/// artifact creation.
pub fn spawnSubAgent(
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: *llm.Provider,
    parent_session: *session_mod.Session,
    agent_name: []const u8,
    prompt: []const u8,
    model_id: []const u8,
    callback: SubAgentCallback,
    opts: SpawnOptions,
) SpawnError!SubAgentTask {
    // 1. Look up agent
    const agent = agent_mod.getBuiltin(allocator, agent_name) catch return error.UnknownAgent;
    if (agent == null) {
        callback.onStatusChange(callback.context, "", .rejected, "unknown agent");
        return error.UnknownAgent;
    }
    var a = agent.?;
    defer a.deinit(allocator);

    // 2. Generate unique task id
    const task_id = try std.fmt.allocPrint(allocator, "sub:{s}:{d}", .{ agent_name, @intFromPtr(provider) });
    errdefer allocator.free(task_id);

    // 3. Notify: submitted
    callback.onStatusChange(callback.context, task_id, .submitted, null);

    // 4. Create isolated sub-agent session
    var sub_session = try session_mod.Session.initSubAgent(allocator, parent_session, agent_name, a.system_prompt, task_id);
    defer sub_session.deinit();

    // 5. Determine allowed tools from agent capabilities
    const allowed_names: []const []const u8 = if (opts.allowed_tools) |names| names else blk: {
        const cap_names = if (a.capabilities.mcp) blk2: {
            // With MCP, include all mcp/ prefixed tools from parent session
            break :blk2 try a.capabilities.toolNames(allocator);
        } else try a.capabilities.toolNames(allocator);
        errdefer {
            for (cap_names) |n| allocator.free(n);
            allocator.free(cap_names);
        }
        break :blk cap_names;
    };
    defer if (opts.allowed_tools == null) {
        for (allowed_names) |n| allocator.free(n);
        allocator.free(allowed_names);
    };

    // 6. Build filtered tool defs
    var params_arena = std.heap.ArenaAllocator.init(allocator);
    defer params_arena.deinit();
    const tool_defs = processor.buildToolDefsFiltered(allocator, params_arena.allocator(), allowed_names) catch |err| {
        callback.onStatusChange(callback.context, task_id, .failed, @errorName(err));
        return error.SpawnFailed;
    };
    defer {
        for (tool_defs) |*t| t.deinit(allocator);
        allocator.free(tool_defs);
    }

    // 7. Inject user prompt into sub-agent session
    try sub_session.addMessage(.{
        .role = try allocator.dupe(u8, "user"),
        .content = try allocator.dupe(u8, prompt),
    });

    // 8. Notify: working
    callback.onStatusChange(callback.context, task_id, .working, null);

    // 9. Create a blackhole writer (sub-agent output captured via callbacks)
    var writer: std.Io.Writer = .{ .vtable = &blackhole_vtable, .buffer = &.{} };

    // 10. Run the full agentic loop
    const result = processor.processTurnWithTools(
        allocator,
        io,
        provider,
        &sub_session,
        model_id,
        true, // skip_perms: true — sub-agents inherit parent permissions
        false, // format_json: false — JSON output handled by parent
        .{ .context = callback.context, .callback = callback.onToken.callback },
        false, // show_thinking
        &writer,
        null, // reader: null — no interactive input for sub-agents
        null, // temperature
        if (opts.token_budget > 0) opts.token_budget else null, // max_tokens
        null, // top_p
        null, // variant
        tool_defs,
        &.{}, // mcp_clients: empty — MCP tools excluded from sub-agents
        SubAgentCallback.noop(), // sub_agent_callback: noop — prevent infinite nesting
        opts.max_turns,
    ) catch |err| {
        callback.onStatusChange(callback.context, task_id, .failed, @errorName(err));
        return error.SpawnFailed;
    };
    defer result.deinit(allocator);

    // 11. Build final status
    const final_state: TaskState = if (std.mem.eql(u8, result.exit_reason, "stop") or
        std.mem.eql(u8, result.exit_reason, "end_turn"))
        .completed
    else if (std.mem.eql(u8, result.exit_reason, "max_turns"))
        .cancelled
    else
        .failed;

    var status = TaskStatus{
        .state = final_state,
        .message = if (final_state == .failed) try allocator.dupe(u8, result.exit_reason) else null,
    };
    errdefer status.deinit(allocator);

    // 12. Build artifact from final response
    const artifacts = try buildArtifacts(allocator, result.text);
    errdefer {
        for (artifacts) |*art| art.deinit(allocator);
        allocator.free(artifacts);
    }

    // 13. Copy message history
    const history = try allocator.alloc(llm.Message, sub_session.messages.items.len);
    for (sub_session.messages.items, 0..) |msg, i| {
        history[i] = .{
            .role = try allocator.dupe(u8, msg.role),
            .content = try allocator.dupe(u8, msg.content),
            .tool_calls = null,
            .tool_call_id = null,
        };
    }
    errdefer {
        for (history) |*m| m.deinit(allocator);
        allocator.free(history);
    }

    // 14. Notify completion/failure
    callback.onStatusChange(callback.context, task_id, final_state, status.message);

    return SubAgentTask{
        .id = task_id,
        .status = status,
        .artifacts = artifacts,
        .history = history,
    };
}

// ─── Internal helpers ─────────────────────────────────────────────────────

/// Blackhole VTable — drain function that discards all data.
const blackhole_vtable = std.Io.Writer.VTable{
    .drain = struct {
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            _ = w;
            var total: usize = 0;
            for (data) |d| total += d.len;
            total *= if (splat > 0) splat else 1;
            return total;
        }
    }.drain,
    .flush = std.Io.Writer.noopFlush,
    .rebase = struct {
        fn rebase(w: *std.Io.Writer, preserve: usize, minimum_len: usize) std.Io.Writer.Error!void {
            _ = w;
            _ = preserve;
            _ = minimum_len;
        }
    }.rebase,
};

/// Build a single artifact containing the final response text.
fn buildArtifacts(allocator: std.mem.Allocator, content: []const u8) ![]Artifact {
    if (content.len == 0) return &.{};

    const art_id = try std.fmt.allocPrint(allocator, "art:{d}", .{@intFromPtr(content.ptr)});
    const parts = try allocator.alloc(Part, 1);
    parts[0] = .{ .text = try allocator.dupe(u8, content) };
    errdefer {
        for (parts) |*p| p.deinit(allocator);
        allocator.free(parts);
    }

    const artifacts = try allocator.alloc(Artifact, 1);
    artifacts[0] = Artifact{
        .artifact_id = art_id,
        .name = try allocator.dupe(u8, "response"),
        .description = null,
        .parts = parts,
    };
    return artifacts;
}

// ─── Tests ────────────────────────────────────────────────────────────────

test "TaskState: isTerminal" {
    const testing = @import("std").testing;
    try testing.expect(TaskState.completed.isTerminal());
    try testing.expect(TaskState.failed.isTerminal());
    try testing.expect(TaskState.cancelled.isTerminal());
    try testing.expect(TaskState.rejected.isTerminal());
    try testing.expect(!TaskState.submitted.isTerminal());
    try testing.expect(!TaskState.working.isTerminal());
}

test "TaskState: isInterrupted" {
    const testing = @import("std").testing;
    try testing.expect(TaskState.input_required.isInterrupted());
    try testing.expect(!TaskState.working.isInterrupted());
}

test "SubAgentCallback.noop: does not crash" {
    const cb = SubAgentCallback.noop();
    cb.onStatusChange(cb.context, "task-1", .working, null);
    cb.onStatusChange(cb.context, "task-1", .completed, "done");
}

test "SpawnOptions: defaults" {
    const testing = @import("std").testing;
    const opts = SpawnOptions{};
    try testing.expect(opts.allowed_tools == null);
    try testing.expectEqual(opts.max_turns, 8);
    try testing.expectEqual(opts.token_budget, 4000);
    try testing.expect(opts.timeout_ms == null);
}

test "buildArtifacts: non-empty content" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const arts = try buildArtifacts(allocator, "hello world");
    defer {
        for (arts) |*a| a.deinit(allocator);
        allocator.free(arts);
    }
    try testing.expectEqual(arts.len, 1);
    try testing.expectEqualStrings(arts[0].name.?, "response");
    try testing.expectEqual(arts[0].parts.len, 1);
    try testing.expectEqualStrings(arts[0].parts[0].text, "hello world");
}

test "buildArtifacts: empty content" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const arts = try buildArtifacts(allocator, "");
    try testing.expectEqual(arts.len, 0);
}
