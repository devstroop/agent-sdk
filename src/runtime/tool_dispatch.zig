const std = @import("std");
const session_mod = @import("../session.zig");
const llm = @import("../llm.zig");
const tool = @import("../tool.zig");
const permission_mod = @import("../control/permission.zig");
const agent_mod = @import("../state/agent.zig");
const config_mod = @import("../integration/config.zig");
const mcp = @import("../mcp.zig");
const a2a = @import("../a2a.zig");
const tool_registry = @import("tool_registry.zig");

pub fn expandBangCommands(allocator: std.mem.Allocator, io: std.Io, stdout: []const u8) ![]const u8 {
    // Security: do not execute shell commands embedded in (potentially untrusted)
    // tool output. Return the output unchanged.
    _ = io;
    return try allocator.dupe(u8, stdout);
}

/// Progressive skill disclosure: when a skill body is loaded (via `skill` tool
/// or a tool whose name matches a skill file), inject it as a system message
/// so it persists through compaction. Tool results are ephemeral and get pruned.
pub fn injectSkillIfTriggered(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *session_mod.Session,
    tc: llm.ToolCall,
    skill_stdout: []const u8,
) !void {
    // Trigger 1: explicit `skill` tool — inject its output as a system message
    if (std.mem.eql(u8, tc.name, "skill")) {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, tc.arguments, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("name")) |nv| {
                if (nv == .string) {
                    const name = nv.string;
                    if (!session.loaded_skills.contains(name)) {
                        const role = try allocator.dupe(u8, "system");
                        errdefer allocator.free(role);
                        const content = try std.fmt.allocPrint(allocator, "[Skill: {s}]\n{s}", .{ name, skill_stdout });
                        errdefer allocator.free(content);
                        // Register the skill in loaded_skills BEFORE addMessage:
                        // the errdefers above stay armed until this scope exits,
                        // so any failure after addMessage would free role/content
                        // that the session now owns (use-after-free). If the map
                        // insert or addMessage fails, roll the entry back.
                        const key = try allocator.dupe(u8, name);
                        errdefer allocator.free(key);
                        session.loaded_skills.put(key, {}) catch |e| {
                            // errdefer frees key; undo the map entry so the
                            // session does not free it again in deinit.
                            _ = session.loaded_skills.remove(key);
                            return e;
                        };
                        // addMessage takes ownership on success; on failure it
                        // has not appended, so we still own role/content.
                        const msg = llm.Message{ .role = role, .content = content };
                        session.addMessage(msg) catch |e| {
                            _ = session.loaded_skills.remove(key);
                            return e;
                        };
                    }
                }
            }
        }
        return;
    }

    // Trigger 2: auto-load — tool name matches a skill file, load it if not cached
    if (!session.loaded_skills.contains(tc.name)) {
        const auto_body = tool.skill(allocator, io, tc.name) catch return;
        defer auto_body.deinit(allocator);
        if (auto_body.exit_code == 0 and auto_body.stdout.len > 0) {
            const role = try allocator.dupe(u8, "system");
            errdefer allocator.free(role);
            const content = try std.fmt.allocPrint(allocator, "[Skill auto-loaded: {s}]\n{s}", .{ tc.name, auto_body.stdout });
            errdefer allocator.free(content);
            const msg = llm.Message{ .role = role, .content = content };
            // Register the skill in loaded_skills BEFORE addMessage (see the
            // trigger-1 comment for the ownership rationale). Roll back the
            // map entry if addMessage fails so deinit does not double-free.
            const key = try allocator.dupe(u8, tc.name);
            errdefer allocator.free(key);
            session.loaded_skills.put(key, {}) catch |e| {
                _ = session.loaded_skills.remove(key);
                return e;
            };
            // addMessage takes ownership on success; on failure it has not
            // appended, so we still own role/content.
            session.addMessage(msg) catch |e| {
                _ = session.loaded_skills.remove(key);
                return e;
            };
        }
    }
}

pub fn buildToolDefs(allocator: std.mem.Allocator, params_arena: std.mem.Allocator) ![]llm.ToolDef {
    const result = try allocator.alloc(llm.ToolDef, tool_registry.dispatch_table.len);
    for (tool_registry.dispatch_table, 0..) |dt, i| {
        const params = try std.json.parseFromSliceLeaky(std.json.Value, params_arena, dt.parameters, .{});
        result[i] = .{
            .name = try allocator.dupe(u8, dt.name),
            .description = try allocator.dupe(u8, dt.description),
            .parameters = params.value,
        };
    }
    return result;
}

pub fn permissionTarget(allocator: std.mem.Allocator, tc: llm.ToolCall) ![]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, tc.arguments, .{}) catch return try allocator.dupe(u8, "");
    defer parsed.deinit();
    const obj = if (parsed.value == .object) parsed.value.object else return try allocator.dupe(u8, "");

    const key = if (std.mem.eql(u8, tc.name, "bash"))
        "command"
    else if (std.mem.eql(u8, tc.name, "read") or std.mem.eql(u8, tc.name, "write") or std.mem.eql(u8, tc.name, "edit"))
        "file_path"
    else if (std.mem.eql(u8, tc.name, "webfetch"))
        "url"
    else if (std.mem.eql(u8, tc.name, "websearch"))
        "query"
    else if (std.mem.eql(u8, tc.name, "skill"))
        "name"
    else if (std.mem.eql(u8, tc.name, "snapshot"))
        "path"
    else if (std.mem.eql(u8, tc.name, "glob") or std.mem.eql(u8, tc.name, "grep"))
        if (obj.get("path") != null) "path" else "pattern"
    else
        "";

    if (key.len == 0) return try allocator.dupe(u8, "");
    if (obj.get(key)) |v| {
        if (v == .string) return try allocator.dupe(u8, v.string);
    }
    return try allocator.dupe(u8, "");
}

pub fn executeTool(allocator: std.mem.Allocator, io: std.Io, session: *session_mod.Session, writer: *std.Io.Writer, reader: ?*std.Io.Reader, provider: *llm.Provider, model_id: []const u8, tc: llm.ToolCall, mcp_clients: []mcp.Client, sub_agent_callback: a2a.SubAgentCallback, format_json: bool) !tool.Result {
    const args_parsed = try std.json.parseFromSlice(std.json.Value, allocator, tc.arguments, .{});
    defer args_parsed.deinit();
    const args = args_parsed.value;
    const args_obj = if (args == .object) args.object else return error.InvalidToolArgs;
    if (!std.mem.startsWith(u8, tc.name, "mcp/")) {
        var arg_iter2 = args_obj.iterator();
        while (arg_iter2.next()) |entry| {
            if (entry.value_ptr.* != .string) return error.InvalidToolArgs;
        }
    }
    if (std.mem.eql(u8, tc.name, "bash")) {
        const command = args_obj.get("command") orelse return error.MissingArg;
        if (session.sandbox) |env| {
            return tool.bashSandboxed(env, allocator, io, command.string);
        }
        return tool.bash(allocator, io, command.string);
    }
    if (std.mem.eql(u8, tc.name, "read")) {
        const file_path = args_obj.get("file_path") orelse return error.MissingArg;
        const content = try tool.readFile(io, allocator, file_path.string);
        return tool.Result{ .stdout = content, .stderr = "", .exit_code = 0, .owns_stdout = true, .owns_stderr = false };
    }
    if (std.mem.eql(u8, tc.name, "write")) {
        const file_path = args_obj.get("file_path") orelse return error.MissingArg;
        const content = args_obj.get("content") orelse return error.MissingArg;
        try tool.writeFile(io, content.string, file_path.string);
        return tool.Result.literal("File written", "", 0);
    }
    if (std.mem.eql(u8, tc.name, "glob")) {
        const pattern = args_obj.get("pattern") orelse return error.MissingArg;
        const search_path = if (args_obj.get("path")) |p| p.string else ".";
        return tool.globSearch(allocator, io, pattern.string, search_path);
    }
    if (std.mem.eql(u8, tc.name, "grep")) {
        const pattern = args_obj.get("pattern") orelse return error.MissingArg;
        const search_path = if (args_obj.get("path")) |p| p.string else ".";
        const include = if (args_obj.get("include")) |i| i.string else "";
        return tool.grepSearch(allocator, io, pattern.string, search_path, include);
    }
    if (std.mem.eql(u8, tc.name, "webfetch")) {
        const url = args_obj.get("url") orelse return error.MissingArg;
        return tool.webFetch(allocator, io, url.string);
    }
    if (std.mem.eql(u8, tc.name, "edit")) {
        const file_path = args_obj.get("file_path") orelse return error.MissingArg;
        const old_string = args_obj.get("old_string") orelse return error.MissingArg;
        const new_string = args_obj.get("new_string") orelse return error.MissingArg;
        return tool.editFile(allocator, io, file_path.string, old_string.string, new_string.string);
    }
    if (std.mem.eql(u8, tc.name, "question")) {
        const q = args_obj.get("question") orelse return error.MissingArg;
        // In JSON mode the writer carries the JSON stream — echoing the
        // prompt there would corrupt it. Only prompt when interactive.
        if (!format_json and reader != null) {
            try writer.print("{s} ", .{q.string});
            try writer.flush();
        }
        const stdin_content = if (reader) |rdr| (try rdr.takeDelimiter('\n')) orelse "" else "";
        return tool.question(allocator, io, q.string, stdin_content);
    }
    if (std.mem.eql(u8, tc.name, "skill")) {
        const name = args_obj.get("name") orelse return error.MissingArg;
        return tool.skill(allocator, io, name.string);
    }
    if (std.mem.eql(u8, tc.name, "todowrite")) {
        const todos = args_obj.get("todos") orelse return error.MissingArg;
        return tool.todoWrite(allocator, io, todos.string);
    }
    if (std.mem.eql(u8, tc.name, "plan")) {
        const plan_text = args_obj.get("plan_text") orelse return error.MissingArg;
        return tool.plan(allocator, io, plan_text.string);
    }
    if (std.mem.eql(u8, tc.name, "websearch")) {
        const query = args_obj.get("query") orelse return error.MissingArg;
        return tool.webSearch(allocator, io, query.string);
    }
    if (std.mem.eql(u8, tc.name, "snapshot")) {
        const path = if (args_obj.get("path")) |p| p.string else "";
        return tool.snapshot(allocator, io, path);
    }
    if (std.mem.eql(u8, tc.name, "task")) {
        const sub_name = args_obj.get("name") orelse return error.MissingArg;
        const prompt = args_obj.get("prompt") orelse return error.MissingArg;
        const task = a2a.spawnSubAgent(
            allocator,
            io,
            provider,
            session,
            sub_name.string,
            prompt.string,
            model_id,
            sub_agent_callback,
            a2a.SpawnOptions{ .mcp_clients = mcp_clients },
        ) catch |err| {
            const err_msg = try std.fmt.allocPrint(allocator, "Sub-agent failed: {}", .{err});
            return tool.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
        };
        defer task.deinit(allocator);
        const output = if (task.artifacts.len > 0 and task.artifacts[0].parts.len > 0)
            task.artifacts[0].parts[0].text
        else
            "";
        const stdout = try allocator.dupe(u8, output);
        const exit_code: u8 = if (task.status.state == .completed) 0 else 1;
        return tool.Result{ .stdout = stdout, .stderr = "", .exit_code = exit_code, .owns_stdout = true, .owns_stderr = false };
    }

    // MCP tool dispatch
    if (std.mem.startsWith(u8, tc.name, "mcp/")) {
        for (mcp_clients) |*mc| {
            const prefix = try std.fmt.allocPrint(allocator, "mcp/{s}/", .{mc.server_name});
            defer allocator.free(prefix);
            if (std.mem.startsWith(u8, tc.name, prefix)) {
                return mc.callTool(tc.name, tc.arguments, allocator);
            }
        }
        const err_msg = try std.fmt.allocPrint(allocator, "MCP server not found for tool: {s}", .{tc.name});
        return tool.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
    }

    const err_msg = try std.fmt.allocPrint(allocator, "Unknown tool: {s}", .{tc.name});
    return tool.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
}

pub fn checkPermissionInteractive(allocator: std.mem.Allocator, manager: *permission_mod.Manager, writer: *std.Io.Writer, reader: ?*std.Io.Reader, tc: llm.ToolCall) !bool {
    const rdr = reader orelse return false;
    try writer.print("Allow \x1b[1m{s}\x1b[0m(", .{tc.name});
    const args_parsed = std.json.parseFromSlice(std.json.Value, allocator, tc.arguments, .{}) catch {
        try writer.print("...", .{});
        return false;
    };
    defer args_parsed.deinit();
    if (args_parsed.value == .object) {
        var first = true;
        var iter = args_parsed.value.object.iterator();
        while (iter.next()) |entry| {
            if (!first) try writer.print(", ", .{});
            first = false;
            if (entry.value_ptr.* == .string) {
                const val = entry.value_ptr.*.string;
                const truncated = if (val.len > 60) val[0..60] else val;
                try writer.print("{s}='{s}'", .{ entry.key_ptr.*, truncated });
            } else {
                try writer.print("{s}=...", .{entry.key_ptr.*});
            }
        }
    }
    try writer.print(")? [\x1b[1my\x1b[0m/\x1b[1mn\x1b[0m/\x1b[1ma\x1b[0mlways] ", .{});
    try writer.flush();

    const line = try rdr.takeDelimiter('\n');
    const input = if (line) |slice| std.mem.trim(u8, slice, " \t\r\n") else "";
    if (input.len == 0) return false;
    switch (input[0]) {
        'y', 'Y' => return true,
        'a', 'A' => {
            try manager.addRule(.{ .permission = try allocator.dupe(u8, tc.name), .pattern = try allocator.dupe(u8, "*"), .action = .allow });
            return true;
        },
        else => return false,
    }
}

pub fn writeJsonLine(writer: *std.Io.Writer, allocator: std.mem.Allocator, value: anytype) !void {
    const json_str = try std.json.Stringify.valueAlloc(allocator, value, .{ .whitespace = .minified });
    defer allocator.free(json_str);
    try writer.print("{s}\n", .{json_str});
    try writer.flush();
}
