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
const core_run = @import("../core/run.zig");
const event_mod = @import("../core/event.zig");
const compaction = @import("compaction.zig");
const tool_registry = @import("tool_registry.zig");
const validateToolArgs = tool_registry.validateToolArgs;

pub fn checkStopHook(content: []const u8, finish_reason: ?[]const u8) bool {
    if (finish_reason) |fr| {
        if (std.mem.eql(u8, fr, "length")) return false;
    }
    if (content.len == 0) return true;
    const last = content[content.len - 1];
    if (last == ',' or last == '-' or last == '|') return false;
    return true;
}

pub const ProcessResult = struct {
    text: []const u8,
    exit_reason: []const u8,
    input_tokens: u64,
    output_tokens: u64,

    pub fn deinit(self: *const ProcessResult, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.exit_reason);
    }
};

pub fn processTurnWithTools(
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
    timeout_ms: ?u64,
) !ProcessResult {
    _ = show_thinking; // reserved for reasoning block display

    // Permission manager: persisted on the Session so user-granted "always
    // allow" rules survive across turns/calls. Seeded lazily on first use.
    // Ownership stays with the session for its whole lifetime — session.deinit
    // cleans the manager up. Destroying it at the end of this call would wipe
    // rules the user approved interactively.
    if (session.permissions == null) {
        session.permissions = permission_mod.Manager.init(allocator);
    }
    const perm_manager = &session.permissions.?;

    var turn: u32 = 0;
    var input_tokens: u64 = 0;
    var output_tokens: u64 = 0;
    var event_seq: u64 = if (session.run) |r| r.event_seq else 0;

    if (session.run) |run| {
        run.transition(.running) catch |e| std.log.warn("run transition failed: {}", .{e});
        event_seq += 1;
        run.event_seq = event_seq;
        if (session.event_sink) |sink| {
            if (event_mod.makeEnvelope(allocator, io, event_seq, .run_started, run.id, null) catch null) |e| {
                var owned = e;
                sink.call(owned);
                owned.deinit(allocator);
            }
        }
        if (session.run_store) |store| {
            const snap = run.snapshot() catch null;
            if (snap) |st| {
                var owned_snap = st;
                defer owned_snap.deinit(allocator);
                if (session.checkpoint_dir) |dir| {
                    store.saveToFile(io, dir, &owned_snap) catch {};
                } else {
                    store.save(&owned_snap) catch {};
                }
            }
        }
    }

    const start_ms: ?i64 = if (timeout_ms) |t| (if (t == 0) null else std.time.milliTimestamp()) else null;

    // If an unexpected error propagates out of the turn loop (compaction,
    // stream, session writes, ...), transition the run to .failed and persist
    // a checkpoint so a durable Run is never left stuck in .running.
    errdefer {
        if (session.run) |run| {
            run.input_tokens = input_tokens;
            run.output_tokens = output_tokens;
            event_seq += 1;
            run.event_seq = event_seq;
            run.transition(.failed) catch |e| std.log.warn("run transition failed: {}", .{e});
            if (session.event_sink) |sink| {
                if (event_mod.makeEnvelope(allocator, io, event_seq, .run_failed, run.id, "internal_error") catch null) |e| {
                    var owned = e;
                    sink.call(owned);
                    owned.deinit(allocator);
                }
            }
            if (session.run_store) |store| {
                const snap = run.snapshot() catch null;
                if (snap) |st| {
                    var owned_snap = st;
                    defer owned_snap.deinit(allocator);
                    if (session.checkpoint_dir) |dir| {
                        store.saveToFile(io, dir, &owned_snap) catch {};
                    } else {
                        store.save(&owned_snap) catch {};
                    }
                }
            }
        }
    }

    while (true) {
        turn += 1;
        if (timeout_ms) |t| {
            if (t != 0) {
                if (start_ms) |s0| {
                    const delta = std.time.milliTimestamp() - s0;
                    const elapsed: u64 = if (delta < 0) 0 else @intCast(delta);
                    if (elapsed >= t) {
                        if (format_json) try dispatch.writeJsonLine(writer, allocator, .{ .type = "error", .message = "Timed out" });
                        if (session.run) |run| {
                            run.input_tokens = input_tokens;
                            run.output_tokens = output_tokens;
                            run.event_seq += 1;
                            run.transition(.failed) catch |e| std.log.warn("run transition failed: {}", .{e});
                            if (session.event_sink) |sink| {
                                if (event_mod.makeEnvelope(allocator, io, run.event_seq, .run_failed, run.id, "timeout") catch null) |e| {
                                    var owned = e;
                                    sink.call(owned);
                                    owned.deinit(allocator);
                                }
                            }
                            if (session.run_store) |store| {
                                const snap = if (session.run) |r| (r.snapshot() catch null) else null;
                                if (snap) |st| {
                                    var owned_snap = st;
                                    defer owned_snap.deinit(allocator);
                                    if (session.checkpoint_dir) |dir| {
                                        store.saveToFile(io, dir, &owned_snap) catch {};
                                    } else {
                                        store.save(&owned_snap) catch {};
                                    }
                                }
                            }
                        }
                        return ProcessResult{ .text = try allocator.dupe(u8, ""), .exit_reason = try allocator.dupe(u8, "timeout"), .input_tokens = input_tokens, .output_tokens = output_tokens };
                    }
                }
            }
        }
        if (turn > max_turns) {
            if (format_json) try dispatch.writeJsonLine(writer, allocator, .{ .type = "error", .message = "Too many turns" });
            if (session.run) |run| {
                run.input_tokens = input_tokens;
                run.output_tokens = output_tokens;
                run.event_seq += 1;
                run.transition(.failed) catch |e| std.log.warn("run transition failed: {}", .{e});
                if (session.event_sink) |sink| {
                    if (event_mod.makeEnvelope(allocator, io, run.event_seq, .run_failed, run.id, "max_turns") catch null) |e| {
                        var owned = e;
                        sink.call(owned);
                        owned.deinit(allocator);
                    }
                }
                if (session.run_store) |store| {
                    const snap = run.snapshot() catch null;
                    if (snap) |st| {
                        var owned_snap = st;
                        defer owned_snap.deinit(allocator);
                        if (session.checkpoint_dir) |dir| {
                            store.saveToFile(io, dir, &owned_snap) catch {};
                        } else {
                            store.save(&owned_snap) catch {};
                        }
                    }
                }
            }
            return ProcessResult{ .text = try allocator.dupe(u8, ""), .exit_reason = try allocator.dupe(u8, "max_turns"), .input_tokens = input_tokens, .output_tokens = output_tokens };
        }

        try compaction.compactIfNeeded(allocator, session, provider, model_id);

        const msgs = session.buildMessages(null);
        const response = try provider.completeStream(
            .{
                .model = model_id,
                .messages = msgs,
                .temperature = temperature,
                .max_tokens = max_tokens,
                .top_p = top_p,
                .tools = tools,
                .tool_choice = "auto",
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
            const tc_slice = if (tc_list.items.len == 0) null else try tc_list.toOwnedSlice(allocator);
            const assistant_msg = llm.Message{
                .role = try allocator.dupe(u8, "assistant"),
                .content = try allocator.dupe(u8, response.content),
                .tool_calls = tc_slice,
            };
            try session.addMessage(assistant_msg);
        }

        // Stop hook: verify response completeness
        if (response.tool_calls.len == 0) {
            const is_complete = checkStopHook(response.content, response.finish_reason);
            if (!is_complete) {
                std.log.debug("Stop hook triggered: response appears incomplete", .{});
                const continue_msg = llm.Message{
                    .role = try allocator.dupe(u8, "user"),
                    .content = try allocator.dupe(u8, "Please continue — your previous response was cut off."),
                };
                try session.addMessage(continue_msg);
                continue;
            }
        }

        // Handle tool calls
        if (response.tool_calls.len > 0) {
            if (!format_json) {
                try writer.print("\n", .{});
                try writer.flush();
            }
            for (response.tool_calls) |tc| {
                if (!skip_perms) {
                    const perm_target = dispatch.permissionTarget(allocator, tc) catch try allocator.dupe(u8, "");
                    defer allocator.free(perm_target);
                    const action = perm_manager.evaluate(tc.name, perm_target);
                    const allowed = switch (action) {
                        .allow => true,
                        .deny => false,
                        // Interactive approval is only reachable when a reader
                        // is wired AND we are not in JSON mode (a prompt would
                        // corrupt the JSON stream). Otherwise treat as deny.
                        .ask => if (format_json or reader == null)
                            false
                        else
                            try dispatch.checkPermissionInteractive(allocator, perm_manager, writer, reader, tc),
                    };
                    if (!allowed) {
                        // Denial is surfaced to the model as a tool result so it
                        // can adapt (consistent with validation/execution error
                        // paths) instead of aborting the whole run.
                        try session.addToolResult(tc.id, "Permission denied by user", true);
                        if (session.run) |run| {
                            run.input_tokens = input_tokens;
                            run.output_tokens = output_tokens;
                            event_seq += 1;
                            run.event_seq = event_seq;
                            if (session.event_sink) |sink| {
                                if (event_mod.makeEnvelope(allocator, io, event_seq, .tool_result, run.id, tc.id) catch null) |e| {
                                    var owned = e;
                                    sink.call(owned);
                                    owned.deinit(allocator);
                                }
                            }
                        }
                        if (!format_json) {
                            try writer.print("  \x1b[33m! Permission denied: {s}\x1b[0m\n", .{tc.name});
                            try writer.flush();
                        }
                        continue;
                    }
                }

                if (session.run) |run| {
                    event_seq += 1;
                    run.event_seq = event_seq;
                    if (session.event_sink) |sink| {
                        if (event_mod.makeEnvelope(allocator, io, event_seq, .tool_called, run.id, tc.name) catch null) |e| {
                            var owned = e;
                            sink.call(owned);
                            owned.deinit(allocator);
                        }
                    }
                }

                // Validate tool arguments before execution
                validateToolArgs(allocator, tc) catch |err| {
                    const err_msg = try std.fmt.allocPrint(allocator, "Invalid arguments for {s}: {}", .{ tc.name, err });
                    defer allocator.free(err_msg);
                    try session.addToolResult(tc.id, err_msg, true);
                    if (session.run) |run| {
                        run.input_tokens = input_tokens;
                        run.output_tokens = output_tokens;
                        event_seq += 1;
                        run.event_seq = event_seq;
                        if (session.event_sink) |sink| {
                            if (event_mod.makeEnvelope(allocator, io, event_seq, .tool_result, run.id, tc.id) catch null) |e| {
                                var owned = e;
                                sink.call(owned);
                                owned.deinit(allocator);
                            }
                        }
                    }
                    if (!format_json) {
                        try writer.print("  \x1b[33m! {s}\x1b[0m\n", .{err_msg});
                        try writer.flush();
                    }
                    continue;
                };

                // Execute tool — catch errors so the LLM can recover
                var tool_result = dispatch.executeTool(allocator, io, session, writer, reader, provider, model_id, tc, mcp_clients, sub_agent_callback, format_json) catch |err| {
                    const err_msg = try std.fmt.allocPrint(allocator, "Error: {}", .{err});
                    defer allocator.free(err_msg);
                    try session.addToolResult(tc.id, err_msg, true);
                    if (session.run) |run| {
                        run.input_tokens = input_tokens;
                        run.output_tokens = output_tokens;
                        event_seq += 1;
                        run.event_seq = event_seq;
                        if (session.event_sink) |sink| {
                            if (event_mod.makeEnvelope(allocator, io, event_seq, .tool_result, run.id, tc.id) catch null) |e| {
                                var owned = e;
                                sink.call(owned);
                                owned.deinit(allocator);
                            }
                        }
                    }
                    if (!format_json) {
                        try writer.print("  \x1b[31m✗ {s}\x1b[0m\n", .{err_msg});
                        try writer.flush();
                    }
                    continue;
                };
                defer tool_result.deinit(allocator);
                const is_err = tool_result.exit_code != 0;

                // Expand !command lines in tool output (bash ! expansion)
                const expanded = try dispatch.expandBangCommands(allocator, io, tool_result.stdout);
                defer allocator.free(expanded);
                try session.addToolResult(tc.id, expanded, is_err);

                if (session.run) |run| {
                    run.input_tokens = input_tokens;
                    run.output_tokens = output_tokens;
                    event_seq += 1;
                    run.event_seq = event_seq;
                    if (session.event_sink) |sink| {
                        if (event_mod.makeEnvelope(allocator, io, event_seq, .tool_result, run.id, tc.id) catch null) |e| {
                            var owned = e;
                            sink.call(owned);
                            owned.deinit(allocator);
                        }
                    }
                    if (session.run_store) |store| {
                        const snap = run.snapshot() catch null;
                        if (snap) |st| {
                            var owned_snap = st;
                            defer owned_snap.deinit(allocator);
                            if (session.checkpoint_dir) |dir| {
                                store.saveToFile(io, dir, &owned_snap) catch {};
                            } else {
                                store.save(&owned_snap) catch {};
                            }
                        }
                    }
                }

                // Progressive skill disclosure: inject skill bodies as system
                // messages so they persist through compaction (tool results don't).
                // Two triggers: (1) explicit `skill` tool call, (2) any tool whose
                // name matches a known skill file auto-loads that skill.
                dispatch.injectSkillIfTriggered(allocator, io, session, tc, if (is_err) "" else tool_result.stdout) catch |e| std.log.warn("skill injection failed: {}", .{e});
            }
            continue;
        }

        // Finish
        if (response.finish_reason) |fr| {
            if (!format_json) {
                try writer.print("\n[{s}]\n", .{fr});
                try writer.flush();
            }
            if (session.run) |run| {
                run.input_tokens = input_tokens;
                run.output_tokens = output_tokens;
                // Known failure finish reasons map to .failed; everything else
                // (stop, end_turn, tool_calls handled above, ...) completes.
                const failed = std.mem.eql(u8, fr, "length") or
                    std.mem.eql(u8, fr, "max_tokens") or
                    std.mem.eql(u8, fr, "content_filter");
                const terminal: core_run.RunStatus = if (failed) .failed else .completed;
                run.transition(terminal) catch |e| std.log.warn("run transition failed: {}", .{e});
                event_seq += 1;
                run.event_seq = event_seq;
                if (session.event_sink) |sink| {
                    // Emit the event kind matching the terminal status so
                    // consumers never observe run_completed for a failed run.
                    const kind: event_mod.EventKind = if (terminal == .failed) .run_failed else .run_completed;
                    if (event_mod.makeEnvelope(allocator, io, event_seq, kind, run.id, fr) catch null) |e| {
                        var owned = e;
                        sink.call(owned);
                        owned.deinit(allocator);
                    }
                }
                if (session.run_store) |store| {
                    const snap = run.snapshot() catch null;
                    if (snap) |st| {
                        var owned_snap = st;
                        defer owned_snap.deinit(allocator);
                        if (session.checkpoint_dir) |dir| {
                            store.saveToFile(io, dir, &owned_snap) catch {};
                        } else {
                            store.save(&owned_snap) catch {};
                        }
                    }
                }
            }
            return ProcessResult{
                .text = try allocator.dupe(u8, response.content),
                .exit_reason = try allocator.dupe(u8, fr),
                .input_tokens = input_tokens,
                .output_tokens = output_tokens,
            };
        }

        if (session.run) |run| {
            run.input_tokens = input_tokens;
            run.output_tokens = output_tokens;
            run.event_seq += 1;
            run.transition(.completed) catch |e| std.log.warn("run transition failed: {}", .{e});
            if (session.event_sink) |sink| {
                if (event_mod.makeEnvelope(allocator, io, run.event_seq, .run_completed, run.id, null) catch null) |e| {
                    var owned = e;
                    sink.call(owned);
                    owned.deinit(allocator);
                }
            }
            if (session.run_store) |store| {
                const snap = run.snapshot() catch null;
                if (snap) |st| {
                    var owned_snap = st;
                    defer owned_snap.deinit(allocator);
                    if (session.checkpoint_dir) |dir| {
                        store.saveToFile(io, dir, &owned_snap) catch {};
                    } else {
                        store.save(&owned_snap) catch {};
                    }
                }
            }
        }
        return ProcessResult{ .text = try allocator.dupe(u8, response.content), .exit_reason = try allocator.dupe(u8, "stop"), .input_tokens = input_tokens, .output_tokens = output_tokens };
    }
}
