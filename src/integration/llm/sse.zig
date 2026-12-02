const std = @import("std");
const json = std.json;

pub fn processSSEData(
    /// Long-lived allocator for content_buf and tool_calls (survives the request).
    allocator: std.mem.Allocator,
    /// Arena allocator for per-event throwaways (JSON parse, dupes). Reset after the request.
    event_allocator: std.mem.Allocator,
    content_buf: *std.ArrayList(u8),
    tool_calls: *std.ArrayList(ToolCallAccum),
    finish_reason: *?[]const u8,
    input_tokens: *?u64,
    output_tokens: *?u64,
    data: []const u8,
    writer: *std.Io.Writer,
    format_json: bool,
    on_token: ?OnToken,
) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, event_allocator, data, .{}) catch return;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return;

    // Parse usage from final chunk (choices may be empty)
    if (root.object.get("usage")) |usage| {
        if (usage == .object) {
            if (usage.object.get("prompt_tokens")) |pt| {
                if (pt == .integer and pt.integer >= 0) input_tokens.* = @intCast(pt.integer);
            }
            if (usage.object.get("completion_tokens")) |ct| {
                if (ct == .integer and ct.integer >= 0) output_tokens.* = @intCast(ct.integer);
            }
        }
    }

    const choices = root.object.get("choices") orelse return;
    if (choices != .array or choices.array.items.len == 0) return;
    const first = choices.array.items[0];
    if (first != .object) return;

    // Finish reason must be captured BEFORE any early return below — the
    // final chunk often carries finish_reason with an empty delta, and some
    // providers omit "delta" entirely on that chunk.
    if (first.object.get("finish_reason")) |fr| {
        if (fr == .string and fr.string.len > 0) {
            // Dupe first, then free the previous value: freeing before the
            // allocation would leave a dangling pointer on OOM (and the
            // caller's errdefer would double-free it).
            const duped = try allocator.dupe(u8, fr.string);
            if (finish_reason.*) |prev| allocator.free(prev);
            finish_reason.* = duped;
        }
    }

    const delta = first.object.get("delta") orelse return;
    if (delta != .object) return;

    // Text delta
    if (delta.object.get("content")) |c| {
        if (c == .string and c.string.len > 0) {
            try content_buf.appendSlice(allocator, c.string);
            if (format_json) {
                const line = try std.json.Stringify.valueAlloc(event_allocator, .{ .type = "text", .text = c.string }, .{ .whitespace = .minified });
                try writer.print("{s}\n", .{line});
            } else {
                if (on_token) |ot| {
                    ot.call(c.string);
                } else {
                    try writer.print("{s}", .{c.string});
                }
            }
            try writer.flush();
        }
    }

    // Tool call deltas
    if (delta.object.get("tool_calls")) |tcs| {
        if (tcs == .array) {
            for (tcs.array.items) |tc_item| {
                if (tc_item != .object) continue;
                const idx_val = tc_item.object.get("index");
                const idx_val_int = if (idx_val != null and idx_val.? == .integer) idx_val.?.integer else 0;
                if (idx_val_int < 0 or idx_val_int > 1024) continue;
                const idx: usize = @intCast(idx_val_int);
                while (tool_calls.items.len <= idx) {
                    try tool_calls.append(allocator, try ToolCallAccum.init(allocator, "", ""));
                }
                if (tc_item.object.get("id")) |id_val| {
                    if (id_val == .string) {
                        tool_calls.items[idx].id = try event_allocator.dupe(u8, id_val.string);
                    }
                }
                if (tc_item.object.get("function")) |func_val| {
                    if (func_val == .object) {
                        if (func_val.object.get("name")) |name_val| {
                            if (name_val == .string and name_val.string.len > 0) {
                                tool_calls.items[idx].name = try event_allocator.dupe(u8, name_val.string);
                            }
                        }
                        if (func_val.object.get("arguments")) |args_val| {
                            if (args_val == .string and args_val.string.len > 0) {
                                try tool_calls.items[idx].args.appendSlice(allocator, args_val.string);
                            }
                        }
                    }
                }
            }
        }
    }

    // Finish reason is parsed above, before the delta early-returns.
}

pub const ToolCallAccum = struct {
    /// Arena-allocated — freed when the stream arena is destroyed.
    id: []const u8,
    /// Arena-allocated — freed when the stream arena is destroyed.
    name: []const u8,
    /// Long-lived allocator (self.allocator) — freed in defer block after SSE loop.
    args: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator, id: []const u8, name: []const u8) !ToolCallAccum {
        const args = try std.ArrayList(u8).initCapacity(allocator, 256);
        return ToolCallAccum{ .id = id, .name = name, .args = args };
    }

    pub fn deinit(self: *ToolCallAccum, allocator: std.mem.Allocator) void {
        self.args.deinit(allocator);
    }
};

pub const OnToken = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, []const u8) void,

    pub fn call(self: OnToken, text: []const u8) void {
        self.callback(self.context, text);
    }
};
