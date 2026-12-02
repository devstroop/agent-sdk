const std = @import("std");
const llm = @import("llm.zig");
const tool = @import("tool.zig");
const session_mod = @import("session.zig");
const agent_mod = @import("state/agent.zig");
const mcp = @import("mcp.zig");
var subagent_counter: std.atomic.Value(u64) = .{ .raw = 0 };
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
        if (self.parts.len > 0) allocator.free(self.parts);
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
        if (self.artifacts.len > 0) allocator.free(self.artifacts);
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
        // Stable dummy context so callbacks never receive undefined pointers.
        const S = struct {
            var dummy: u8 = 0;
        };
        return SubAgentCallback{
            .context = @ptrCast(&S.dummy),
            .onStatusChange = nop.statusChange,
            .onArtifact = nop.artifact,
            .onToken = .{ .context = @ptrCast(&S.dummy), .callback = nop.token },
        };
    }
};

/// Options for spawning a sub-agent.
pub const SpawnOptions = struct {
    /// Tool names the sub-agent is allowed to use. Null means same tools as parent.
    allowed_tools: ?[]const []const u8 = null,
    /// MCP clients inherited from the parent session for MCP tool inclusion.
    mcp_clients: []mcp.Client = &.{},
    /// Maximum turns before forced exit. Default 8.
    max_turns: u32 = 8,
    /// Passed to the LLM as `max_tokens` (per-completion output cap). Note:
    /// this does NOT trigger internal compaction — compaction is driven by
    /// `compaction_policy.token_threshold` against the session estimate.
    token_budget: u64 = 4000,
    /// Wall-clock timeout in milliseconds. Null means no timeout.
    timeout_ms: ?u64 = null,
};

// ─── spawnSubAgent ────────────────────────────────────────────────────────

/// Returns true when `name` appears in `names`.
fn nameInList(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// Returns true when at least one entry in `names` could refer to a tool from
/// the MCP server `server_name` (i.e. it carries the `mcp/<server>/` prefix).
/// Used to skip servers that cannot contribute any allowed tool.
fn allowedNamesCoverMcpServer(allocator: std.mem.Allocator, names: []const []const u8, server_name: []const u8) bool {
    const prefix = std.fmt.allocPrint(allocator, "mcp/{s}/", .{server_name}) catch return false;
    defer allocator.free(prefix);
    for (names) |n| {
        if (std.mem.startsWith(u8, n, prefix)) return true;
    }
    return false;
}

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
    const agent = agent_mod.getBuiltin(allocator, agent_name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnknownAgent,
    };
    if (agent == null) {
        callback.onStatusChange(callback.context, "", .rejected, "unknown agent");
        return error.UnknownAgent;
    }
    var a = agent.?;
    defer a.deinit(allocator);

    // 2. Generate unique task id
    const seq = subagent_counter.fetchAdd(1, .monotonic);
    const task_id = try std.fmt.allocPrint(allocator, "sub:{s}:{d}:{d}", .{ agent_name, @intFromPtr(provider), seq });
    errdefer allocator.free(task_id);

    // 3. Notify: submitted. From here on, any error return must be paired
    // with a terminal `.failed` notification — the errdefer below guarantees
    // observers never see a task stuck in `submitted`/`working` forever.
    callback.onStatusChange(callback.context, task_id, .submitted, null);
    var notified_terminal = false;
    errdefer if (!notified_terminal) callback.onStatusChange(callback.context, task_id, .failed, null);

    // 4. Create isolated sub-agent session
    var sub_session = try session_mod.Session.initSubAgent(allocator, parent_session, agent_name, a.system_prompt, task_id);
    defer sub_session.deinit();

    // 5. Determine allowed tools from agent capabilities
    var params_arena = std.heap.ArenaAllocator.init(allocator);
    defer params_arena.deinit();

    // Fetch MCP tool defs once — the result feeds both the allowed-name list
    // (below) and the final tool defs (step 6), avoiding a second tools/list
    // round trip per server per spawn. Schemas are parsed into params_arena,
    // which outlives both uses, so nothing leaks per spawn.
    var mcp_defs: []llm.ToolDef = &.{};
    var mcp_defs_released = false; // set once element ownership moves to all_defs
    errdefer if (!mcp_defs_released) {
        for (mcp_defs) |*t| t.deinit(allocator);
        if (mcp_defs.len > 0) allocator.free(mcp_defs);
    };
    if (a.capabilities.mcp) {
        var collected = try std.ArrayList(llm.ToolDef).initCapacity(allocator, 8);
        errdefer {
            for (collected.items) |*t| t.deinit(allocator);
            collected.deinit(allocator);
        }
        for (opts.mcp_clients) |*mc| {
            // Skip servers that cannot contribute an allowed tool when the
            // caller restricted the sub-agent to an explicit tool set.
            if (opts.allowed_tools != null and !allowedNamesCoverMcpServer(allocator, opts.allowed_tools.?, mc.server_name)) continue;
            const tools = mc.listTools(allocator, params_arena.allocator()) catch continue;
            defer allocator.free(tools);
            for (tools) |t| try collected.append(allocator, t);
        }
        mcp_defs = try collected.toOwnedSlice(allocator);
    }

    const allowed_names: []const []const u8 = if (opts.allowed_tools) |names| names else blk: {
        var names_list = try std.ArrayList([]const u8).initCapacity(allocator, 16);
        errdefer {
            for (names_list.items) |n| allocator.free(n);
            names_list.deinit(allocator);
        }
        const base_names = try a.capabilities.toolNames(allocator);
        defer allocator.free(base_names);
        for (base_names) |n| {
            try names_list.append(allocator, try allocator.dupe(u8, n));
        }
        // Include mcp/-prefixed tools discovered from parent MCP clients.
        for (mcp_defs) |t| {
            try names_list.append(allocator, try allocator.dupe(u8, t.name));
        }
        break :blk try names_list.toOwnedSlice(allocator);
    };
    defer if (opts.allowed_tools == null) {
        for (allowed_names) |n| allocator.free(n);
        allocator.free(allowed_names);
    };

    // 6. Build filtered tool defs
    const base_defs = processor.buildToolDefsFiltered(allocator, params_arena.allocator(), allowed_names) catch |err| {
        notified_terminal = true;
        callback.onStatusChange(callback.context, task_id, .failed, @errorName(err));
        return error.SpawnFailed;
    };

    var all_defs = try std.ArrayList(llm.ToolDef).initCapacity(allocator, base_defs.len + mcp_defs.len);
    errdefer {
        for (all_defs.items) |*t| t.deinit(allocator);
        all_defs.deinit(allocator);
    }
    for (base_defs) |t| try all_defs.append(allocator, t);
    allocator.free(base_defs);

    // MCP tools are subject to the same allowlist as builtin tools: when
    // opts.allowed_tools restricts the sub-agent, only MCP tools named there
    // are exposed. Rejected defs are deinitialized in place; the kept prefix
    // is transferred to all_defs with a single (atomic) appendSlice.
    var kept_len: usize = 0;
    for (mcp_defs, 0..) |t, i| {
        if (nameInList(allowed_names, t.name)) {
            if (i != kept_len) mcp_defs[kept_len] = t;
            kept_len += 1;
        } else {
            t.deinit(allocator);
        }
    }
    try all_defs.appendSlice(allocator, mcp_defs[0..kept_len]);
    if (mcp_defs.len > 0) allocator.free(mcp_defs);
    mcp_defs_released = true;

    const tool_defs = try all_defs.toOwnedSlice(allocator);
    defer {
        for (tool_defs) |*t| t.deinit(allocator);
        allocator.free(tool_defs);
    }

    // 7. Inject user prompt into sub-agent session
    {
        const role = try allocator.dupe(u8, "user");
        errdefer allocator.free(role);
        const content = try allocator.dupe(u8, prompt);
        errdefer allocator.free(content);
        try sub_session.addMessage(.{
            .role = role,
            .content = content,
        });
    }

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
        false, // skip_perms: enforce permission checks for sub-agents
        false, // format_json: false — JSON output handled by parent
        callback.onToken,
        false, // show_thinking
        &writer,
        null, // reader: null — no interactive input for sub-agents
        null, // temperature
        if (opts.token_budget > 0) opts.token_budget else null, // max_tokens
        null, // top_p
        null, // variant
        tool_defs,
        opts.mcp_clients, // mcp_clients: inherited from parent for MCP-capable agents
        SubAgentCallback.noop(), // sub_agent_callback: noop — prevent infinite nesting
        opts.max_turns,
        opts.timeout_ms,
    ) catch |err| {
        notified_terminal = true;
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
        if (artifacts.len > 0) allocator.free(artifacts);
    }

    // 13. Copy message history — owned (deep) copy. `sub_session` is
    // deinit'd by the defer at step 4 before this function returns, so
    // borrowed slices would dangle (use-after-free / double-free in
    // SubAgentTask.deinit).
    const history = try allocator.alloc(llm.Message, sub_session.messages.items.len);
    var copied: usize = 0;
    errdefer {
        for (history[0..copied]) |*m| m.deinit(allocator);
        allocator.free(history);
    }
    for (sub_session.messages.items, 0..) |msg, i| {
        history[i] = try processor.copyMessageOwned(allocator, &msg);
        copied += 1;
    }

    // 14. Notify completion/failure — fired only after ALL fallible work has
    // succeeded, so observers never see artifacts for a task that then fails.
    for (artifacts) |*art| callback.onArtifact(callback.context, task_id, art);
    notified_terminal = true;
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

    const art_id = try std.fmt.allocPrint(allocator, "art:{d}", .{subagent_counter.fetchAdd(1, .monotonic)});
    errdefer allocator.free(art_id);

    const parts = try allocator.alloc(Part, 1);
    errdefer allocator.free(parts);
    parts[0] = .{ .text = try allocator.dupe(u8, content) };
    errdefer parts[0].deinit(allocator);

    const artifacts = try allocator.alloc(Artifact, 1);
    errdefer allocator.free(artifacts);

    const name = try allocator.dupe(u8, "response");
    errdefer allocator.free(name);

    artifacts[0] = Artifact{
        .artifact_id = art_id,
        .name = name,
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
