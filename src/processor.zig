const std = @import("std");
const session_mod = @import("session.zig");
const llm = @import("llm.zig");
const tool = @import("tool.zig");
const permission_mod = @import("control/permission.zig");
const agent_mod = @import("state/agent.zig");
const config_mod = @import("integration/config.zig");
const mcp = @import("mcp.zig");
const a2a = @import("a2a.zig");
const dispatch = @import("runtime/tool_dispatch.zig");
const tool_registry = @import("runtime/tool_registry.zig");
const ToolDispatch = tool_registry.ToolDispatch;
const lookupToolDef = tool_registry.lookupToolDef;
const validateToolArgs = tool_registry.validateToolArgs;
const buildToolDefsFiltered = tool_registry.buildToolDefsFiltered;

const model_loop = @import("runtime/model_loop.zig");
pub const checkStopHook = model_loop.checkStopHook;
pub const processAsk = model_loop.processAsk;
pub const processTurn = model_loop.processTurn;
pub const processTurnWithConfig = model_loop.processTurnWithConfig;
const compaction = @import("runtime/compaction.zig");
pub const copyMessageOwned = compaction.copyMessageOwned;
pub const trySummarizeMessages = compaction.trySummarizeMessages;
pub const processTurnWithTools = model_loop.processTurnWithTools;
pub const processRunWithTools = model_loop.processRunWithTools;

test "permission manager: addRule and evaluate" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    var man = permission_mod.Manager.init(allocator);
    defer man.deinit();

    try man.addRule(.{ .permission = "bash", .pattern = "*", .action = .allow });
    try testing.expectEqual(man.evaluate("bash", "echo anything"), .allow);
    // Unmatched permission falls back to default_action (.ask by default).
    try testing.expectEqual(man.evaluate("read", "/tmp/test.txt"), .ask);
}

test "lookupToolDef: finds existing tool" {
    const testing = @import("std").testing;
    const dt = lookupToolDef("bash");
    try testing.expect(dt != null);
    try testing.expectEqualStrings(dt.?.name, "bash");
}

test "lookupToolDef: returns null for unknown" {
    const testing = @import("std").testing;
    try testing.expect(lookupToolDef("nonexistent") == null);
}

test "buildToolDefsFiltered: returns only requested tools" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const names = [_][]const u8{ "read", "write", "edit" };
    const defs = try buildToolDefsFiltered(allocator, arena.allocator(), &names);
    defer {
        for (defs) |*t| t.deinit(allocator);
        allocator.free(defs);
    }
    try testing.expectEqual(defs.len, 3);
    try testing.expectEqualStrings(defs[0].name, "read");
    try testing.expectEqualStrings(defs[1].name, "write");
    try testing.expectEqualStrings(defs[2].name, "edit");
}

test "validateToolArgs: valid args pass" {
    const tc = llm.ToolCall{
        .id = "call_1",
        .name = "bash",
        .arguments = "{\"command\":\"ls\"}",
    };
    try validateToolArgs(std.testing.allocator, tc);
}

test "validateToolArgs: missing required field fails" {
    const tc = llm.ToolCall{
        .id = "call_2",
        .name = "bash",
        .arguments = "{}",
    };
    try std.testing.expectError(error.MissingArg, validateToolArgs(std.testing.allocator, tc));
}

test "validateToolArgs: unknown tool skips validation" {
    const tc = llm.ToolCall{
        .id = "call_3",
        .name = "nonexistent",
        .arguments = "{}",
    };
    try validateToolArgs(std.testing.allocator, tc);
}

test "processTurn permission manager evaluate flow" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    var man = permission_mod.Manager.init(allocator);
    defer man.deinit();

    try testing.expectEqual(man.evaluate("bash", "echo hi"), .ask);

    try man.addRule(.{ .permission = "bash", .pattern = "*", .action = .deny });
    try testing.expectEqual(man.evaluate("bash", "echo hi"), .deny);

    var man2 = permission_mod.Manager.init(allocator);
    defer man2.deinit();
    try man2.addRule(.{ .permission = "bash", .pattern = "*", .action = .allow });
    try man2.addRule(.{ .permission = "bash", .pattern = "rm *", .action = .deny });
    try testing.expectEqual(man2.evaluate("bash", "rm important.txt"), .deny);

    // Unmatched permission falls back to default_action (.ask by default).
    try testing.expectEqual(man2.evaluate("write", "/tmp/test"), .ask);
}

test "copyMessageOwned preserves all fields including tool_call_id" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    // Test 1: tool message with tool_call_id
    {
        const orig = llm.Message{
            .role = "tool",
            .content = "command output",
            .tool_call_id = "call_123",
            .tool_calls = null,
        };
        const copy = try copyMessageOwned(allocator, &orig);
        defer copy.deinit(allocator);

        try testing.expectEqualStrings(copy.role, "tool");
        try testing.expectEqualStrings(copy.content, "command output");
        try testing.expect(copy.tool_call_id != null);
        try testing.expectEqualStrings(copy.tool_call_id.?, "call_123");
        try testing.expect(copy.tool_calls == null);
    }

    // Test 2: assistant message with tool_calls
    {
        const tcs = [_]llm.ToolCall{
            .{ .id = "call_a", .name = "bash", .arguments = "{\"command\":\"ls\"}" },
            .{ .id = "call_b", .name = "read", .arguments = "{\"file_path\":\"/tmp/test\"}" },
        };
        const orig = llm.Message{
            .role = "assistant",
            .content = "Let me run those commands.",
            .tool_call_id = null,
            .tool_calls = &tcs,
        };
        const copy = try copyMessageOwned(allocator, &orig);
        defer copy.deinit(allocator);

        try testing.expectEqualStrings(copy.role, "assistant");
        try testing.expectEqualStrings(copy.content, "Let me run those commands.");
        try testing.expect(copy.tool_call_id == null);
        try testing.expect(copy.tool_calls != null);
        try testing.expectEqual(copy.tool_calls.?.len, 2);
        try testing.expectEqualStrings(copy.tool_calls.?[0].id, "call_a");
        try testing.expectEqualStrings(copy.tool_calls.?[0].name, "bash");
        try testing.expectEqualStrings(copy.tool_calls.?[0].arguments, "{\"command\":\"ls\"}");
        try testing.expectEqualStrings(copy.tool_calls.?[1].id, "call_b");
        try testing.expectEqualStrings(copy.tool_calls.?[1].name, "read");
        try testing.expectEqualStrings(copy.tool_calls.?[1].arguments, "{\"file_path\":\"/tmp/test\"}");
    }

    // Test 3: simple user message (no tool fields)
    {
        const orig = llm.Message{
            .role = "user",
            .content = "hello world",
            .tool_call_id = null,
            .tool_calls = null,
        };
        const copy = try copyMessageOwned(allocator, &orig);
        defer copy.deinit(allocator);

        try testing.expectEqualStrings(copy.role, "user");
        try testing.expectEqualStrings(copy.content, "hello world");
        try testing.expect(copy.tool_call_id == null);
        try testing.expect(copy.tool_calls == null);
    }
}
