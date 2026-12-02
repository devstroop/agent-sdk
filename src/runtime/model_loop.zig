const std = @import("std");
const session_mod = @import("../session.zig");
const llm = @import("../llm.zig");
const tool = @import("../tool.zig");
const permission_mod = @import("../control/permission.zig");
const agent_mod = @import("../state/agent.zig");
const config_mod = @import("../integration/config.zig");
const mcp = @import("../mcp.zig");
const a2a = @import("../a2a.zig");
const dispatch = @import("tool_dispatch.zig");
const process_turn = @import("process_turn.zig");
pub const processTurnWithTools = process_turn.processTurnWithTools;
pub const checkStopHook = process_turn.checkStopHook;
const core_run = @import("../core/run.zig");
const event_mod = @import("../core/event.zig");
const run_store_mod = @import("../state/run_store.zig");
const compaction = @import("compaction.zig");
const tool_registry = @import("tool_registry.zig");
const validateToolArgs = tool_registry.validateToolArgs;
pub const ProcessResult = process_turn.ProcessResult;

/// Simple one-turn LLM call with no tools. Streams response.
/// Used by ask, plan, and review modes.
pub fn processAsk(
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: *llm.Provider,
    session: *session_mod.Session,
    model_id: []const u8,
    format_json: bool,
    on_token: ?llm.OnToken,
    writer: *std.Io.Writer,
    temperature: ?f64,
    max_tokens: ?u64,
    top_p: ?f64,
    variant: ?[]const u8,
) !ProcessResult {
    _ = io;
    var input_tokens: u64 = 0;
    var output_tokens: u64 = 0;

    const msgs = session.buildMessages(null);
    const response = try provider.completeStream(
        .{
            .model = model_id,
            .messages = msgs,
            .temperature = temperature,
            .max_tokens = max_tokens,
            .top_p = top_p,
            .tools = null,
            .variant = variant,
        },
        writer,
        format_json,
        on_token,
    );
    defer response.deinit(allocator);

    input_tokens += response.input_tokens orelse 0;
    output_tokens += response.output_tokens orelse 0;

    // Store assistant response in session
    {
        var tc_list = try std.ArrayList(llm.ToolCall).initCapacity(allocator, 0);
        defer tc_list.deinit(allocator);
        for (response.tool_calls) |tc| {
            try tc_list.append(allocator, .{
                .id = try allocator.dupe(u8, tc.id),
                .name = try allocator.dupe(u8, tc.name),
                .arguments = try allocator.dupe(u8, tc.arguments),
            });
        }
        const tc_slice2 = if (tc_list.items.len == 0) null else try tc_list.toOwnedSlice(allocator);
        const assistant_msg = llm.Message{
            .role = try allocator.dupe(u8, "assistant"),
            .content = try allocator.dupe(u8, response.content),
            .tool_calls = tc_slice2,
        };
        try session.addMessage(assistant_msg);
    }

    if (!format_json) {
        try writer.print("\n", .{});
        try writer.flush();
    }

    const finish = response.finish_reason orelse "stop";
    return ProcessResult{
        .text = try allocator.dupe(u8, response.content),
        .exit_reason = try allocator.dupe(u8, finish),
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
    };
}

/// Backward-compatible wrapper: builds all tool defs (no MCP).
pub fn processTurn(
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: *llm.Provider,
    session: *session_mod.Session,
    model_id: []const u8,
    skip_perms: bool,
    format_json: bool,
    on_token: ?llm.OnToken,
    show_thinking: bool,
    writer: *std.Io.Writer,
    reader: ?*std.Io.Reader,
    temperature: ?f64,
    max_tokens: ?u64,
    top_p: ?f64,
    variant: ?[]const u8,
) !ProcessResult {
    var params_arena = std.heap.ArenaAllocator.init(allocator);
    defer params_arena.deinit();
    const tools = try dispatch.buildToolDefs(allocator, params_arena.allocator());
    defer {
        for (tools) |*t| t.deinit(allocator);
        allocator.free(tools);
    }
    return processTurnWithTools(allocator, io, provider, session, model_id, skip_perms, format_json, on_token, show_thinking, writer, reader, temperature, max_tokens, top_p, variant, tools, &.{}, a2a.SubAgentCallback.noop(), 25, null);
}

/// Like processTurn but accepts a config for MCP server discovery.
pub fn processTurnWithConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: *llm.Provider,
    session: *session_mod.Session,
    model_id: []const u8,
    skip_perms: bool,
    format_json: bool,
    on_token: ?llm.OnToken,
    show_thinking: bool,
    writer: *std.Io.Writer,
    reader: ?*std.Io.Reader,
    temperature: ?f64,
    max_tokens: ?u64,
    top_p: ?f64,
    variant: ?[]const u8,
    config: ?*const config_mod.Config,
    sub_agent_callback: a2a.SubAgentCallback,
    max_turns: u32,
) !ProcessResult {
    var params_arena = std.heap.ArenaAllocator.init(allocator);
    defer params_arena.deinit();
    const pa = params_arena.allocator();

    // Build built-in tool defs
    const builtin = try dispatch.buildToolDefs(allocator, pa);

    // Build MCP clients and discover their tools
    var mcp_clients = try std.ArrayList(mcp.Client).initCapacity(allocator, 4);
    defer {
        for (mcp_clients.items) |*c| c.deinit();
        mcp_clients.deinit(allocator);
    }

    var mcp_tool_list = try std.ArrayList(llm.ToolDef).initCapacity(allocator, 16);
    defer {
        for (mcp_tool_list.items) |t| {
            allocator.free(t.name);
            allocator.free(t.description);
        }
        mcp_tool_list.deinit(allocator);
    }

    if (config) |cfg| {
        if (cfg.mcp_servers) |servers| {
            var iter = servers.iterator();
            while (iter.next()) |entry| {
                const cfg_val = entry.value_ptr;
                const name = entry.key_ptr.*;

                // Determine transport: explicit > implicit (command→stdio, url→http, url+"sse"→sse)
                const transport: enum { http, stdio, sse } = if (cfg_val.transport) |t| blk: {
                    if (std.mem.eql(u8, t, "stdio")) break :blk .stdio;
                    if (std.mem.eql(u8, t, "sse")) break :blk .sse;
                    break :blk .http;
                } else if (cfg_val.command != null) .stdio else if (cfg_val.url != null) .http else {
                    std.log.warn("MCP '{s}': no url or command, skipping", .{name});
                    continue;
                };

                var client: mcp.Client = switch (transport) {
                    .http => try mcp.Client.initHttp(allocator, io, cfg_val.url orelse "", name),
                    .stdio => try mcp.Client.initStdio(allocator, io, cfg_val.command orelse "", cfg_val.args orelse &.{}, cfg_val.env, name),
                    .sse => try mcp.Client.initSse(allocator, io, cfg_val.url orelse "", name),
                };
                const tools = client.listTools(allocator, pa) catch |err| {
                    std.log.warn("MCP '{s}' tool discovery failed: {}", .{ name, err });
                    client.deinit();
                    continue;
                };
                var moved: usize = 0;
                for (tools) |t| {
                    mcp_tool_list.append(allocator, t) catch |err| {
                        var i = moved;
                        while (i < tools.len) : (i += 1) {
                            tools[i].deinit(allocator);
                        }
                        allocator.free(tools);
                        client.deinit();
                        return err;
                    };
                    moved += 1;
                }
                allocator.free(tools);
                mcp_clients.append(allocator, client) catch |err| {
                    client.deinit();
                    return err;
                };
            }
        }
    }

    // Merge built-in and MCP tool defs
    const total = builtin.len + mcp_tool_list.items.len;
    const all_tools = try allocator.alloc(llm.ToolDef, total);
    var ti: usize = 0;
    for (builtin) |t| {
        all_tools[ti] = t;
        ti += 1;
    }
    allocator.free(builtin);
    for (mcp_tool_list.items) |t| {
        all_tools[ti] = t;
        ti += 1;
    }
    mcp_tool_list.items.len = 0; // prevent defer from freeing (moved to all_tools)

    defer {
        for (all_tools) |*t| t.deinit(allocator);
        allocator.free(all_tools);
    }

    return processTurnWithTools(allocator, io, provider, session, model_id, skip_perms, format_json, on_token, show_thinking, writer, reader, temperature, max_tokens, top_p, variant, all_tools, mcp_clients.items, sub_agent_callback, max_turns, null);
}

/// Run a full agent turn loop within an explicit Run/event-sink context.
/// The run and sink are temporarily attached to the session for the duration
/// of the call and restored afterwards.
pub fn processRunWithTools(
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: *llm.Provider,
    session: *session_mod.Session,
    model_id: []const u8,
    skip_perms: bool,
    format_json: bool,
    on_token: ?llm.OnToken,
    show_thinking: bool,
    writer: *std.Io.Writer,
    reader: ?*std.Io.Reader,
    temperature: ?f64,
    max_tokens: ?u64,
    top_p: ?f64,
    variant: ?[]const u8,
    tools: []const llm.ToolDef,
    mcp_clients: []mcp.Client,
    sub_agent_callback: a2a.SubAgentCallback,
    max_turns: u32,
    run: ?*core_run.Run,
    event_sink: ?event_mod.EventSink,
    timeout_ms: ?u64,
) !ProcessResult {
    const prev_run = session.run;
    const prev_sink = session.event_sink;
    if (run) |r| {
        session.run = r;
        session.event_sink = event_sink;
    }
    defer {
        session.run = prev_run;
        session.event_sink = prev_sink;
    }
    return process_turn.processTurnWithTools(
        allocator,
        io,
        provider,
        session,
        model_id,
        skip_perms,
        format_json,
        on_token,
        show_thinking,
        writer,
        reader,
        temperature,
        max_tokens,
        top_p,
        variant,
        tools,
        mcp_clients,
        sub_agent_callback,
        max_turns,
        timeout_ms,
    );
}
