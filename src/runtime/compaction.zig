const std = @import("std");
const session_mod = @import("../session.zig");
const llm = @import("../llm.zig");
const tool = @import("../tool.zig");
const compaction_policy = @import("../control/compaction_policy.zig");

pub fn copyMessageOwned(allocator: std.mem.Allocator, orig: *const llm.Message) !llm.Message {
    const role = try allocator.dupe(u8, orig.role);
    errdefer allocator.free(role);
    const content = try allocator.dupe(u8, orig.content);
    errdefer allocator.free(content);
    const tool_call_id = if (orig.tool_call_id) |tcid| try allocator.dupe(u8, tcid) else null;
    errdefer if (tool_call_id) |t| allocator.free(t);

    var tool_calls: ?[]llm.ToolCall = null;
    if (orig.tool_calls) |tcs| {
        const copy = try allocator.alloc(llm.ToolCall, tcs.len);
        errdefer allocator.free(copy);
        var done: usize = 0;
        errdefer for (copy[0..done]) |*tc| tc.deinit(allocator);
        for (tcs, 0..) |tc, j| {
            // Dupe into locals with per-field errdefers so a failure partway
            // through does not leak the earlier dupes.
            const id = try allocator.dupe(u8, tc.id);
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, tc.name);
            errdefer allocator.free(name);
            const arguments = try allocator.dupe(u8, tc.arguments);
            errdefer allocator.free(arguments);
            copy[j] = .{ .id = id, .name = name, .arguments = arguments };
            done = j + 1;
        }
        tool_calls = copy;
    }
    return llm.Message{
        .role = role,
        .content = content,
        .tool_calls = tool_calls,
        .tool_call_id = tool_call_id,
    };
}

pub fn trySummarizeMessages(
    allocator: std.mem.Allocator,
    provider: *llm.Provider,
    model_id: []const u8,
    messages: []const llm.Message,
) !?[]const u8 {
    if (messages.len == 0) return null;

    // Build a compact text representation of the messages to summarize
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(allocator);

    for (messages) |*msg| {
        if (msg.role.len > 0 and msg.content.len > 0) {
            const prefix = switch (msg.role[0]) {
                's' => "System",
                'u' => "User",
                'a' => "Assistant",
                't' => "Tool",
                else => msg.role,
            };
            try text_buf.appendSlice(allocator, prefix);
            try text_buf.appendSlice(allocator, ": ");
            // Truncate very long tool outputs to keep summarization cheap
            const max_len: usize = 2000;
            if (msg.content.len > max_len) {
                var end: usize = max_len;
                while (end > 0 and end < msg.content.len and (msg.content[end] & 0xC0) == 0x80) end -= 1;
                // If the cut lands on a UTF-8 lead byte, exclude it too.
                if (end > 0 and end < msg.content.len and (msg.content[end] & 0xC0) == 0xC0) end -= 1;
                try text_buf.appendSlice(allocator, msg.content[0..end]);
                try text_buf.appendSlice(allocator, "\n[...truncated...]");
            } else {
                try text_buf.appendSlice(allocator, msg.content);
            }
            try text_buf.appendSlice(allocator, "\n\n");
        }
    }
    const conversation_text = try text_buf.toOwnedSlice(allocator);
    defer allocator.free(conversation_text);

    const summary_prompt = try std.fmt.allocPrint(allocator,
        \\Summarize the following conversation excerpt concisely. Keep all:
        \\- Key decisions made
        \\- Facts discovered (file paths, error messages, config values)
        \\- Actions taken and their results
        \\- Unresolved questions or blockers
        \\
        \\Format as compact bullet points. Do not restate the prompt.
        \\
        \\{s}
    , .{conversation_text});
    defer allocator.free(summary_prompt);

    const summary_msgs = [_]llm.Message{
        .{ .role = "user", .content = summary_prompt },
    };

    const response = provider.complete(.{
        .model = model_id,
        .messages = &summary_msgs,
        .temperature = 0.3,
        .max_tokens = 1000,
    }) catch return null;
    defer response.deinit(allocator);

    if (response.content.len == 0) return null;
    return try allocator.dupe(u8, response.content);
}

pub fn compactIfNeeded(allocator: std.mem.Allocator, session: *session_mod.Session, provider: *llm.Provider, model_id: []const u8) !void {
    // Compaction: if approaching token limit, compact messages.
    // Phase 1: LLM-based summarization of older exchanges.
    // Phase 2: inline truncation fallback (keep system + last N exchanges).
    if (session.estimatedTokens() > compaction_policy.token_threshold) {
        const keep_exchanges: usize = compaction_policy.keep_exchanges;
        var system_indices = try std.ArrayList(usize).initCapacity(allocator, session.messages.items.len);
        defer system_indices.deinit(allocator);
        var non_system_count: usize = 0;
        for (session.messages.items, 0..) |msg, i| {
            if (std.mem.eql(u8, msg.role, "system")) {
                try system_indices.append(allocator, i);
            } else {
                non_system_count += 1;
            }
        }

        // Find the cut-off: last N non-system messages to keep
        var kept: usize = 0;
        var keep_start: usize = session.messages.items.len;
        while (keep_start > 0 and kept < keep_exchanges * 2) {
            keep_start -= 1;
            if (!std.mem.eql(u8, session.messages.items[keep_start].role, "system")) {
                kept += 1;
            }
        }
        // Walk back past orphaned tool messages
        while (keep_start > 0) {
            const role = session.messages.items[keep_start].role;
            if (std.mem.eql(u8, role, "system") or !std.mem.eql(u8, role, "tool")) break;
            keep_start -= 1;
            while (keep_start > 0 and std.mem.eql(u8, session.messages.items[keep_start].role, "system")) {
                keep_start -= 1;
            }
        }

        // Attempt LLM summarization if omitted portion is substantial (≥3 exchanges)
        // The protected prefix is the LEADING run of system messages only.
        // A system message appearing mid-history (e.g. a prior compaction
        // summary) must NOT extend the boundary, otherwise non-system
        // messages before it would fall into the omitted range and be
        // destroyed without being summarized.
        var after_systems: usize = 0;
        for (session.messages.items) |msg| {
            if (!std.mem.eql(u8, msg.role, "system")) break;
            after_systems += 1;
        }
        // Clamp keep_start to at least after_systems so the omitted slice
        // never has start > end.
        if (keep_start < after_systems) keep_start = after_systems;

        const omitted_count = keep_start - after_systems;

        const llm_summary: ?[]const u8 = if (omitted_count >= compaction_policy.min_omitted_for_summary) blk: {
            const omitted = session.messages.items[after_systems..keep_start];
            break :blk trySummarizeMessages(allocator, provider, model_id, omitted) catch null;
        } else null;

        // Prior compaction outputs are system messages; copying every system
        // message forward would accumulate one summary/marker per compaction.
        // Instead, replace the previous compaction output with the new one.
        const summary_marker = "[Compacted conversation summary]";
        const trunc_marker = " previous exchanges omitted for length]";
        const isCompactionOutput = struct {
            fn check(msg: *const llm.Message, summary_tag: []const u8, trunc_tag: []const u8) bool {
                if (!std.mem.eql(u8, msg.role, "system")) return false;
                return std.mem.startsWith(u8, msg.content, summary_tag) or
                    std.mem.indexOf(u8, msg.content, trunc_tag) != null;
            }
        }.check;

        if (llm_summary) |summary| {
            // Phase 1 success: keep system msgs + summary + last N exchanges
            var new_msgs = try std.ArrayList(llm.Message).initCapacity(allocator, system_indices.items.len + 1 + keep_exchanges * 2);
            errdefer {
                for (new_msgs.items) |*m| m.deinit(allocator);
                new_msgs.deinit(allocator);
            }
            for (system_indices.items) |idx| {
                const orig = &session.messages.items[idx];
                // Skip prior compaction outputs — replaced by the new summary.
                if (isCompactionOutput(orig, summary_marker, trunc_marker)) continue;
                try new_msgs.append(allocator, try copyMessageOwned(allocator, orig));
            }
            {
                const sum_role = try allocator.dupe(u8, "system");
                errdefer allocator.free(sum_role);
                const sum_content = try std.fmt.allocPrint(allocator, "[Compacted conversation summary]\n{s}", .{summary});
                errdefer allocator.free(sum_content);
                allocator.free(summary);
                try new_msgs.append(allocator, .{
                    .role = sum_role,
                    .content = sum_content,
                });
            }
            for (session.messages.items[keep_start..]) |*orig| {
                if (!std.mem.eql(u8, orig.role, "system")) {
                    try new_msgs.append(allocator, try copyMessageOwned(allocator, orig));
                }
            }
            for (session.messages.items) |*msg| msg.deinit(allocator);
            session.messages.deinit(allocator);
            session.messages = new_msgs;
        } else {
            // Phase 2: inline truncation fallback — keep system + last 5 exchanges
            const total_keep = system_indices.items.len + @min(keep_exchanges * 2, non_system_count);
            var new_msgs = try std.ArrayList(llm.Message).initCapacity(allocator, total_keep + 1);
            errdefer {
                for (new_msgs.items) |*m| m.deinit(allocator);
                new_msgs.deinit(allocator);
            }
            for (system_indices.items) |idx| {
                const orig = &session.messages.items[idx];
                // Skip prior compaction outputs — replaced by the new marker.
                if (isCompactionOutput(orig, summary_marker, trunc_marker)) continue;
                try new_msgs.append(allocator, try copyMessageOwned(allocator, orig));
            }
            if (non_system_count > keep_exchanges * 2) {
                const omitted = non_system_count - keep_exchanges * 2;
                const marker = try std.fmt.allocPrint(allocator, "[{d} previous exchanges omitted for length]", .{omitted / 2});
                const role = try allocator.dupe(u8, "system");
                new_msgs.append(allocator, .{ .role = role, .content = marker }) catch |e| {
                    allocator.free(role);
                    allocator.free(marker);
                    return e;
                };
            }
            for (session.messages.items[keep_start..]) |*orig| {
                if (!std.mem.eql(u8, orig.role, "system")) {
                    try new_msgs.append(allocator, try copyMessageOwned(allocator, orig));
                }
            }
            for (session.messages.items) |*msg| msg.deinit(allocator);
            session.messages.deinit(allocator);
            session.messages = new_msgs;
        }
    }
}
