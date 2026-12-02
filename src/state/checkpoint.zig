const std = @import("std");
const core_run = @import("../core/run.zig");

/// Serialize a RunState to a minified JSON string. Caller owns result.
pub fn serialize(allocator: std.mem.Allocator, state: *const core_run.RunState) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ja = arena.allocator();

    var root = try std.json.ObjectMap.init(ja, &.{}, &.{});
    try root.put(ja, "run_id", .{ .string = state.run_id });
    if (state.session_id) |sid| try root.put(ja, "session_id", .{ .string = sid });
    try root.put(ja, "agent_name", .{ .string = state.agent_name });
    const agent_revision_i64 = std.math.cast(i64, state.agent_revision) orelse return error.Overflow;
    try root.put(ja, "agent_revision", .{ .integer = agent_revision_i64 });
    try root.put(ja, "status", .{ .string = @tagName(state.status) });
    const event_seq_i64 = std.math.cast(i64, state.event_seq) orelse std.math.maxInt(i64);
    const input_tokens_i64 = std.math.cast(i64, state.input_tokens) orelse std.math.maxInt(i64);
    const output_tokens_i64 = std.math.cast(i64, state.output_tokens) orelse std.math.maxInt(i64);
    try root.put(ja, "event_seq", .{ .integer = event_seq_i64 });
    try root.put(ja, "input_tokens", .{ .integer = input_tokens_i64 });
    try root.put(ja, "output_tokens", .{ .integer = output_tokens_i64 });

    const value = std.json.Value{ .object = root };
    return try std.json.Stringify.valueAlloc(allocator, value, .{ .whitespace = .minified });
}

/// Deserialize a RunState from JSON. Caller owns returned strings.
pub fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) !core_run.RunState {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidCheckpoint;
    const obj = parsed.value.object;

    const run_id = if (obj.get("run_id")) |v| (if (v == .string) try allocator.dupe(u8, v.string) else return error.InvalidCheckpoint) else return error.InvalidCheckpoint;
    errdefer allocator.free(run_id);
    const session_id = if (obj.get("session_id")) |v| (if (v == .string) try allocator.dupe(u8, v.string) else null) else null;
    errdefer if (session_id) |s| allocator.free(s);
    const agent_name = if (obj.get("agent_name")) |v| (if (v == .string) try allocator.dupe(u8, v.string) else return error.InvalidCheckpoint) else return error.InvalidCheckpoint;
    errdefer allocator.free(agent_name);

    const agent_revision: u64 = if (obj.get("agent_revision")) |v| (if (v == .integer) blk: {
        if (v.integer < 0) return error.InvalidCheckpoint;
        break :blk @intCast(v.integer);
    } else 0) else 0;
    const status: core_run.RunStatus = if (obj.get("status")) |v| blk: {
        if (v != .string) break :blk .created;
        inline for (@typeInfo(core_run.RunStatus).@"enum".field_names, @typeInfo(core_run.RunStatus).@"enum".field_values) |field_name, field_value| {
            if (std.mem.eql(u8, v.string, field_name)) break :blk @fromBackingInt(@intCast(field_value));
        }
        return error.InvalidCheckpoint;
    } else .created;
    const event_seq: u64 = if (obj.get("event_seq")) |v| (if (v == .integer) blk: {
        if (v.integer < 0) return error.InvalidCheckpoint;
        break :blk @intCast(v.integer);
    } else 0) else 0;
    const input_tokens: u64 = if (obj.get("input_tokens")) |v| (if (v == .integer) blk: {
        if (v.integer < 0) return error.InvalidCheckpoint;
        break :blk @intCast(v.integer);
    } else 0) else 0;
    const output_tokens: u64 = if (obj.get("output_tokens")) |v| (if (v == .integer) blk: {
        if (v.integer < 0) return error.InvalidCheckpoint;
        break :blk @intCast(v.integer);
    } else 0) else 0;

    return core_run.RunState{
        .run_id = run_id,
        .session_id = session_id,
        .agent_name = agent_name,
        .agent_revision = agent_revision,
        .status = status,
        .event_seq = event_seq,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
    };
}

test "checkpoint serialize/deserialize round trip" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var state = core_run.RunState{
        .run_id = try allocator.dupe(u8, "run-1"),
        .session_id = try allocator.dupe(u8, "sess-1"),
        .agent_name = try allocator.dupe(u8, "build"),
        .agent_revision = 3,
        .status = .running,
        .event_seq = 7,
        .input_tokens = 10,
        .output_tokens = 20,
    };
    defer state.deinit(allocator);

    const json_bytes = try serialize(allocator, &state);
    defer allocator.free(json_bytes);

    var loaded = try deserialize(allocator, json_bytes);
    defer loaded.deinit(allocator);

    try testing.expectEqualStrings("run-1", loaded.run_id);
    try testing.expectEqualStrings("sess-1", loaded.session_id.?);
    try testing.expectEqualStrings("build", loaded.agent_name);
    try testing.expectEqual(@as(u64, 3), loaded.agent_revision);
    try testing.expectEqual(core_run.RunStatus.running, loaded.status);
    try testing.expectEqual(@as(u64, 7), loaded.event_seq);
    try testing.expectEqual(@as(u64, 10), loaded.input_tokens);
    try testing.expectEqual(@as(u64, 20), loaded.output_tokens);
}
