const std = @import("std");
const llm = @import("../llm.zig");

pub const ToolDispatch = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const u8, // JSON schema as string
};

pub const dispatch_table = &[_]ToolDispatch{
    .{ .name = "bash", .description = "Execute a bash command and return its output", .parameters =
    \\{"type":"object","properties":{"command":{"type":"string","description":"The bash command to run"}},"required":["command"]}
    },
    .{ .name = "read", .description = "Read the contents of a file", .parameters =
    \\{"type":"object","properties":{"file_path":{"type":"string","description":"Absolute path to the file"}},"required":["file_path"]}
    },
    .{ .name = "write", .description = "Write content to a file (creates or overwrites)", .parameters =
    \\{"type":"object","properties":{"file_path":{"type":"string","description":"Absolute path to the file"},"content":{"type":"string","description":"Content to write"}},"required":["file_path","content"]}
    },
    .{ .name = "glob", .description = "Search for files matching a glob pattern", .parameters =
    \\{"type":"object","properties":{"pattern":{"type":"string","description":"Glob pattern (e.g. src/**/*.zig)"},"path":{"type":"string","description":"Directory to search in"}},"required":["pattern"]}
    },
    .{ .name = "grep", .description = "Search file contents using a regex pattern", .parameters =
    \\{"type":"object","properties":{"pattern":{"type":"string","description":"Regex pattern"},"path":{"type":"string","description":"Directory to search"},"include":{"type":"string","description":"File glob filter (e.g. *.zig)"}},"required":["pattern"]}
    },
    .{ .name = "webfetch", .description = "Fetch a URL and return its content as markdown", .parameters =
    \\{"type":"object","properties":{"url":{"type":"string","description":"The URL to fetch"}},"required":["url"]}
    },
    .{ .name = "edit", .description = "Edit a file by replacing exact text (search-and-replace). Use this instead of write when making targeted changes.", .parameters =
    \\{"type":"object","properties":{"file_path":{"type":"string","description":"Absolute path to the file"},"old_string":{"type":"string","description":"Exact text to search for and replace"},"new_string":{"type":"string","description":"Replacement text"}},"required":["file_path","old_string","new_string"]}
    },
    .{ .name = "question", .description = "Ask the user a question and get their answer. Use this when you need additional information or clarification from the user.", .parameters =
    \\{"type":"object","properties":{"question":{"type":"string","description":"The question to ask the user"}},"required":["question"]}
    },
    .{ .name = "skill", .description = "Load a skill's instructions from the skills directory and inject them into context.", .parameters =
    \\{"type":"object","properties":{"name":{"type":"string","description":"Name of the skill to load"}},"required":["name"]}
    },
    .{ .name = "todowrite", .description = "Write or update a TODO list in the workspace. Appends to TODO.md.", .parameters =
    \\{"type":"object","properties":{"todos":{"type":"string","description":"The TODO items to write"}},"required":["todos"]}
    },
    .{ .name = "plan", .description = "Create a structured plan as a markdown file (PLAN.md) in the workspace.", .parameters =
    \\{"type":"object","properties":{"plan_text":{"type":"string","description":"The plan content in markdown format"}},"required":["plan_text"]}
    },
    .{ .name = "websearch", .description = "Search the web for information. Returns results from DuckDuckGo.", .parameters =
    \\{"type":"object","properties":{"query":{"type":"string","description":"The search query"}},"required":["query"]}
    },
    .{ .name = "snapshot", .description = "Capture a git diff snapshot of the current workspace. Use this before and after making changes to show the diff.", .parameters =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Optional path to the git repository"}},"required":[]}
    },
    .{ .name = "task", .description = "Execute a task using a sub-agent. Spawns a new LLM call with the specified agent to complete a sub-task.", .parameters =
    \\{"type":"object","properties":{"name":{"type":"string","description":"Sub-agent name (explore, general, etc.)"},"prompt":{"type":"string","description":"The task description for the sub-agent"}},"required":["name","prompt"]}
    },
};

pub fn lookupToolDef(name: []const u8) ?*const ToolDispatch {
    for (dispatch_table) |*dt| {
        if (std.mem.eql(u8, dt.name, name)) return dt;
    }
    return null;
}
pub fn buildToolDefsFiltered(allocator: std.mem.Allocator, params_arena: std.mem.Allocator, allowed_names: []const []const u8) ![]llm.ToolDef {
    // Count matches first
    var count: usize = 0;
    for (allowed_names) |name| {
        for (dispatch_table) |dt| {
            if (std.mem.eql(u8, dt.name, name)) {
                count += 1;
                break;
            }
        }
    }
    const result = try allocator.alloc(llm.ToolDef, count);
    var i: usize = 0;
    for (allowed_names) |name| {
        for (dispatch_table) |dt| {
            if (std.mem.eql(u8, dt.name, name)) {
                const params = try std.json.parseFromSlice(std.json.Value, params_arena, dt.parameters, .{});
                result[i] = .{
                    .name = try allocator.dupe(u8, dt.name),
                    .description = try allocator.dupe(u8, dt.description),
                    .parameters = params.value,
                };
                i += 1;
                break;
            }
        }
    }
    return result;
}
pub fn validateToolArgs(allocator: std.mem.Allocator, tc: llm.ToolCall) !void {
    const dt = lookupToolDef(tc.name) orelse return;
    const args_parsed = try std.json.parseFromSlice(std.json.Value, allocator, tc.arguments, .{});
    defer args_parsed.deinit();
    const args = args_parsed.value;
    if (args != .object) return error.InvalidToolArgs;

    // Parse the schema to extract required fields
    const schema_parsed = try std.json.parseFromSlice(std.json.Value, allocator, dt.parameters, .{});
    defer schema_parsed.deinit();
    const schema = schema_parsed.value;
    if (schema != .object) return;

    // Check required fields
    if (schema.object.get("required")) |req| {
        if (req == .array) {
            for (req.array.items) |field| {
                if (field == .string) {
                    if (args.object.get(field.string) == null) {
                        return error.MissingArg;
                    }
                }
            }
        }
    }
}
