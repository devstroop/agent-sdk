const std = @import("std");

/// Built-in agent definitions.
pub const Mode = enum {
    primary,
    subagent,
};

/// Capability bitmask describing what tools an agent can use.
pub const CapabilitySet = packed struct {
    read: bool = false,
    write: bool = false,
    edit: bool = false,
    bash: bool = false,
    glob: bool = false,
    grep: bool = false,
    webfetch: bool = false,
    websearch: bool = false,
    question: bool = false,
    plan: bool = false,
    snapshot: bool = false,
    mcp: bool = false,
    skill: bool = false,
    todowrite: bool = false,
    task: bool = false,

    /// Returns the subset of capabilities that map to tool names.
    /// Fields that don't correspond to dispatch tools (like mcp) are excluded.
    pub fn toolNames(self: CapabilitySet, allocator: std.mem.Allocator) ![]const []const u8 {
        var names = try std.ArrayList([]const u8).initCapacity(allocator, 13);
        inline for (@typeInfo(CapabilitySet).@"struct".fields) |f| {
            if (@field(self, f.name)) {
                comptime if (std.mem.eql(u8, f.name, "mcp")) continue;
                try names.append(allocator, try allocator.dupe(u8, f.name));
            }
        }
        return try names.toOwnedSlice(allocator);
    }

    /// Full set — all tools available.
    pub fn full() CapabilitySet {
        return CapabilitySet{
            .read = true,
            .write = true,
            .edit = true,
            .bash = true,
            .glob = true,
            .grep = true,
            .webfetch = true,
            .websearch = true,
            .question = true,
            .plan = true,
            .snapshot = true,
            .mcp = true,
            .skill = true,
            .todowrite = true,
            .task = true,
        };
    }

    /// Read-only exploration set.
    pub fn explore() CapabilitySet {
        return CapabilitySet{
            .read = true,
            .glob = true,
            .grep = true,
        };
    }

    /// Editing set — read, write, search, no bash.
    pub fn onlyEdit() CapabilitySet {
        return CapabilitySet{
            .read = true,
            .write = true,
            .edit = true,
            .glob = true,
            .grep = true,
        };
    }
};

/// Descriptive skill tags for agent discovery.
pub const SkillTag = enum {
    code_exploration,
    file_editing,
    planning,
    summarization,
    code_review,
    question_answering,
    general_purpose,
};

pub const Agent = struct {
    name: []const u8,
    mode: Mode,
    description: []const u8,
    system_prompt: []const u8,
    /// Default model (providerID/modelID) if not overridden.
    default_model: ?[]const u8 = null,
    /// What tools this agent is allowed to use.
    capabilities: CapabilitySet = .{},
    /// Skill tags for discovery.
    skills: []const SkillTag = &.{},
    /// Immutable definition revision snapshotted into a Run.
    revision: u64 = 1,

    pub fn deinit(self: *Agent, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.system_prompt);
        if (self.default_model) |m| allocator.free(m);
        if (self.skills.len > 0) allocator.free(self.skills);
    }
};

/// Case-insensitive substring check.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

/// Detect model family from a model ID string (case-insensitive).
pub fn detectModelFamily(model_id: []const u8) []const u8 {
    if (containsIgnoreCase(model_id, "claude")) return "claude";
    if (containsIgnoreCase(model_id, "anthropic")) return "claude";
    if (containsIgnoreCase(model_id, "gpt")) return "openai";
    if (containsIgnoreCase(model_id, "o1")) return "openai";
    if (containsIgnoreCase(model_id, "o3")) return "openai";
    if (containsIgnoreCase(model_id, "gemini")) return "gemini";
    return "default";
}

/// Get model-family-specific additions to a system prompt.
pub fn modelFamilySuffix(model_family: []const u8) []const u8 {
    if (std.mem.eql(u8, model_family, "claude")) {
        return " You operate in an agentic loop with tool calls. Think step by step before each tool use.";
    }
    if (std.mem.eql(u8, model_family, "openai")) {
        return " You have access to a set of tools. When you need information or want to perform actions, call the appropriate tool.";
    }
    if (std.mem.eql(u8, model_family, "gemini")) {
        return " You can use tools to help complete tasks. Be thorough and methodical in your approach.";
    }
    return "";
}

/// Get the system prompt for a built-in agent.
fn systemPrompt(comptime name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "build")) {
        return "You are a helpful assistant that can execute tasks. When asked to perform actions, use the available tools to complete them. Be concise and direct in your responses.";
    }
    if (std.mem.eql(u8, name, "plan")) {
        return "You are a planning assistant. Break down complex tasks into clear, actionable steps. Focus on creating efficient and thorough plans. Your response should be a structured plan that can be saved as PLAN.md.";
    }
    if (std.mem.eql(u8, name, "review")) {
        return "You are a review assistant. Analyze the given conversation history and provide a concise assessment. Focus on: what was accomplished, what decisions were made, what issues remain, and any suggestions for improvement.";
    }
    if (std.mem.eql(u8, name, "ask")) {
        return "You are a helpful assistant. Answer questions directly and concisely. You do not have access to tools — respond with your knowledge alone.";
    }
    if (std.mem.eql(u8, name, "edit")) {
        return "You are an editing assistant. You have access to read, write, editFile, glob, and grep tools. Make targeted, precise edits to files. You do NOT have access to bash, web search, or MCP tools. Focus on the specific file(s) the user asked you to modify.";
    }
    if (std.mem.eql(u8, name, "summary")) {
        return "You are a summarization assistant. Provide clear, concise summaries of the given content, capturing key points and decisions.";
    }
    if (std.mem.eql(u8, name, "title")) {
        return "Generate a short, descriptive title (max 50 characters) for the following conversation or content.";
    }
    if (std.mem.eql(u8, name, "compaction")) {
        return "You are a context compaction assistant. Compress the given conversation history into a concise summary, preserving all important context and decisions.";
    }
    return "You are a helpful assistant.";
}

/// Look up a built-in agent definition.
pub fn getBuiltin(allocator: std.mem.Allocator, name: []const u8) !?Agent {
    const agents = comptime [_]struct {
        name: []const u8,
        mode: Mode,
        desc: []const u8,
        capabilities: CapabilitySet,
        skills: []const SkillTag,
    }{
        .{ .name = "build", .mode = .primary, .desc = "The default agent. Executes tools based on configured permissions.", .capabilities = CapabilitySet.full(), .skills = &.{.general_purpose} },
        .{ .name = "plan", .mode = .primary, .desc = "Planning agent for breaking down tasks.", .capabilities = CapabilitySet{ .read = true, .glob = true, .grep = true }, .skills = &.{.planning} },
        .{ .name = "ask", .mode = .primary, .desc = "Quick answer agent — no tools, just knowledge.", .capabilities = .{}, .skills = &.{.question_answering} },
        .{ .name = "edit", .mode = .primary, .desc = "Editing agent — read/write/search tools, no bash/MCP/web.", .capabilities = CapabilitySet.onlyEdit(), .skills = &.{.file_editing} },
        .{ .name = "review", .mode = .primary, .desc = "Review agent for analyzing sessions and providing assessment.", .capabilities = CapabilitySet{ .read = true, .glob = true, .grep = true }, .skills = &.{.code_review} },
        .{ .name = "summary", .mode = .primary, .desc = "Summarization agent.", .capabilities = .{}, .skills = &.{.summarization} },
        .{ .name = "title", .mode = .primary, .desc = "Title generation agent.", .capabilities = .{}, .skills = &.{.summarization} },
        .{ .name = "compaction", .mode = .primary, .desc = "Context compaction agent.", .capabilities = .{}, .skills = &.{.summarization} },
        .{ .name = "explore", .mode = .subagent, .desc = "Codebase exploration agent.", .capabilities = CapabilitySet.explore(), .skills = &.{.code_exploration} },
        .{ .name = "general", .mode = .subagent, .desc = "General-purpose subagent.", .capabilities = CapabilitySet.full(), .skills = &.{.general_purpose} },
    };

    inline for (agents) |a| {
        if (std.mem.eql(u8, a.name, name)) {
            const skills_owned = if (a.skills.len > 0) blk: {
                const s = try allocator.alloc(SkillTag, a.skills.len);
                @memcpy(s, a.skills);
                break :blk s;
            } else &.{};
            return Agent{
                .name = try allocator.dupe(u8, a.name),
                .mode = a.mode,
                .description = try allocator.dupe(u8, a.desc),
                .system_prompt = try allocator.dupe(u8, comptime systemPrompt(a.name)),
                .capabilities = a.capabilities,
                .skills = skills_owned,
            };
        }
    }
    return null;
}

const AgentFrontmatter = struct {
    name: []const u8,
    description: []const u8,
    mode: []const u8, // "primary" or "subagent"
};

/// Parse YAML frontmatter from markdown content.
/// Returns null if no frontmatter found.
fn parseFrontmatter(content: []const u8) ?AgentFrontmatter {
    if (!std.mem.startsWith(u8, content, "---\n")) return null;
    const end_marker = std.mem.indexOf(u8, content[4..], "\n---") orelse return null;
    const yaml_block = content[4 .. 4 + end_marker];

    var fm = AgentFrontmatter{ .name = "", .description = "", .mode = "primary" };
    var lines = std.mem.splitScalar(u8, yaml_block, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "name:")) {
            fm.name = std.mem.trim(u8, trimmed["name:".len..], " \t\"");
        } else if (std.mem.startsWith(u8, trimmed, "description:")) {
            fm.description = std.mem.trim(u8, trimmed["description:".len..], " \t\"");
        } else if (std.mem.startsWith(u8, trimmed, "mode:")) {
            fm.mode = std.mem.trim(u8, trimmed["mode:".len..], " \t\"");
        }
    }

    if (fm.name.len == 0) return null;
    return fm;
}

/// Load custom agents from .agent/custom/*.md files.
pub fn loadAgentFiles(allocator: std.mem.Allocator, io: std.Io) ![]Agent {
    const dir_path = ".agent/custom";
    var agents = try std.ArrayList(Agent).initCapacity(allocator, 8);
    errdefer {
        for (agents.items) |*a| a.deinit(allocator);
        agents.deinit(allocator);
    }

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return try allocator.alloc(Agent, 0),
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;
        // Only plain .md filenames (no separators, traversal, or null bytes).
        if (!std.mem.endsWith(u8, name, ".md")) continue;
        if (std.mem.indexOfAny(u8, name, "/\\") != null) continue;
        if (std.mem.indexOf(u8, name, "..") != null) continue;
        if (std.mem.indexOfScalar(u8, name, 0) != null) continue;
        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, name });
        defer allocator.free(full_path);
        const content = std.Io.Dir.cwd().readFileAlloc(io, full_path, allocator, std.Io.Limit.limited(65536)) catch continue;
        defer allocator.free(content);

        const fm = parseFrontmatter(content) orelse continue;

        const body_start = if (std.mem.indexOf(u8, content, "\n---")) |idx| blk: {
            const rest = content[idx + 4 ..];
            break :blk if (std.mem.startsWith(u8, rest, "\n")) rest[1..] else rest;
        } else content;

        const mode: Mode = if (std.mem.eql(u8, fm.mode, "subagent")) .subagent else .primary;
        try agents.append(allocator, .{
            .name = try allocator.dupe(u8, fm.name),
            .mode = mode,
            .description = try allocator.dupe(u8, fm.description),
            .system_prompt = try allocator.dupe(u8, std.mem.trim(u8, body_start, " \t\r\n")),
        });
    }
    return agents.toOwnedSlice(allocator);
}

/// List all built-in primary agent names.
pub fn listPrimary(allocator: std.mem.Allocator) ![][]const u8 {
    const names = [_][]const u8{ "build", "plan", "ask", "edit", "review", "summary", "title", "compaction" };
    var result = try allocator.alloc([]const u8, names.len);
    for (names, 0..) |n, i| {
        result[i] = try allocator.dupe(u8, n);
    }
    return result;
}

/// Look up an agent by name (built-in or custom). Returns error.UnknownAgent if not found.
pub fn discover(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !Agent {
    if (try getBuiltin(allocator, name)) |a| return a;
    const custom = try loadAgentFiles(allocator, io);
    defer {
        for (custom) |*a| a.deinit(allocator);
        allocator.free(custom);
    }
    for (custom) |a| {
        if (std.mem.eql(u8, a.name, name)) {
            return Agent{
                .name = try allocator.dupe(u8, a.name),
                .mode = a.mode,
                .description = try allocator.dupe(u8, a.description),
                .system_prompt = try allocator.dupe(u8, a.system_prompt),
                .default_model = if (a.default_model) |m| try allocator.dupe(u8, m) else null,
                .capabilities = a.capabilities,
                .skills = if (a.skills.len > 0) blk: {
                    const s = try allocator.alloc(SkillTag, a.skills.len);
                    @memcpy(s, a.skills);
                    break :blk s;
                } else &.{},
            };
        }
    }
    return error.UnknownAgent;
}

/// List all known agent names (built-in and custom) filtered by capability.
pub fn listByCapability(allocator: std.mem.Allocator, io: std.Io, filter: CapabilitySet) ![]AgentDescriptor {
    return listFiltered(allocator, io, filter, null);
}

/// List all known agent names (built-in and custom) filtered by skill tag.
pub fn listBySkill(allocator: std.mem.Allocator, io: std.Io, tag: SkillTag) ![]AgentDescriptor {
    return listFiltered(allocator, io, null, tag);
}

/// Minimal descriptor returned by list queries.
pub const AgentDescriptor = struct {
    name: []const u8,
    mode: Mode,
    description: []const u8,
    capabilities: CapabilitySet,
    skills: []SkillTag,
    revision: u64 = 1,

    pub fn deinit(self: *const AgentDescriptor, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        if (self.skills.len > 0) allocator.free(self.skills);
    }
};

fn listFiltered(allocator: std.mem.Allocator, io: std.Io, cap_filter: ?CapabilitySet, skill_tag: ?SkillTag) ![]AgentDescriptor {
    var list = try std.ArrayList(AgentDescriptor).initCapacity(allocator, 16);

    const builtin_names = comptime [_][]const u8{ "build", "plan", "ask", "edit", "review", "summary", "title", "compaction", "explore", "general" };
    inline for (builtin_names) |bn| {
        var a = (try getBuiltin(allocator, bn)).?;
        defer a.deinit(allocator);
        if (matchesFilter(a.capabilities, a.skills, cap_filter, skill_tag)) {
            try list.append(allocator, descriptorFromAgent(allocator, &a) catch continue);
        }
    }

    if (loadAgentFiles(allocator, io)) |custom| {
        defer {
            for (custom) |*a| a.deinit(allocator);
            allocator.free(custom);
        }
        for (custom) |a| {
            if (matchesFilter(a.capabilities, a.skills, cap_filter, skill_tag)) {
                try list.append(allocator, descriptorFromAgent(allocator, &a) catch continue);
            }
        }
    } else |_| {}

    return list.toOwnedSlice(allocator);
}

fn matchesFilter(caps: CapabilitySet, skills: []const SkillTag, cap_filter: ?CapabilitySet, skill_tag: ?SkillTag) bool {
    if (skill_tag) |tag| {
        var found = false;
        for (skills) |s| {
            if (s == tag) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    if (cap_filter) |filter| {
        inline for (@typeInfo(CapabilitySet).@"struct".fields) |f| {
            if (@field(filter, f.name) and !@field(caps, f.name)) return false;
        }
    }
    return true;
}

fn descriptorFromAgent(allocator: std.mem.Allocator, a: *const Agent) !AgentDescriptor {
    const skills_owned = if (a.skills.len > 0) blk: {
        const s = try allocator.alloc(SkillTag, a.skills.len);
        @memcpy(s, a.skills);
        break :blk s;
    } else &.{};
    return AgentDescriptor{
        .name = try allocator.dupe(u8, a.name),
        .mode = a.mode,
        .description = try allocator.dupe(u8, a.description),
        .capabilities = a.capabilities,
        .skills = skills_owned,
        .revision = a.revision,
    };
}

test "getBuiltin: found" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const agent = (try getBuiltin(allocator, "build")).?;
    defer agent.deinit(allocator);
    try testing.expectEqualStrings(agent.name, "build");
    try testing.expectEqual(agent.mode, .primary);
    try testing.expect(agent.system_prompt.len > 0);
}

test "getBuiltin: not found returns null" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const agent = try getBuiltin(allocator, "nonexistent");
    try testing.expect(agent == null);
}

test "getBuiltin: all agents" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const names = [_][]const u8{ "build", "plan", "summary", "title", "compaction", "explore", "general" };
    for (names) |name| {
        const agent = (try getBuiltin(allocator, name)).?;
        defer agent.deinit(allocator);
        try testing.expectEqualStrings(agent.name, name);
    }
}

test "detectModelFamily: claude detection" {
    const testing = @import("std").testing;
    try testing.expectEqualStrings(detectModelFamily("anthropic/claude-sonnet-4-20250514"), "claude");
    try testing.expectEqualStrings(detectModelFamily("claude-3-opus-20240229"), "claude");
    try testing.expectEqualStrings(detectModelFamily("Claude-Opus"), "claude");
}

test "detectModelFamily: openai detection" {
    const testing = @import("std").testing;
    try testing.expectEqualStrings(detectModelFamily("openai/gpt-4o"), "openai");
    try testing.expectEqualStrings(detectModelFamily("gpt-4.1"), "openai");
    try testing.expectEqualStrings(detectModelFamily("o1-mini"), "openai");
}

test "detectModelFamily: gemini detection" {
    const testing = @import("std").testing;
    try testing.expectEqualStrings(detectModelFamily("google/gemini-2.0-flash"), "gemini");
    try testing.expectEqualStrings(detectModelFamily("Gemini-Pro"), "gemini");
}

test "detectModelFamily: default for unknown" {
    const testing = @import("std").testing;
    try testing.expectEqualStrings(detectModelFamily("unknown-model"), "default");
    try testing.expectEqualStrings(detectModelFamily(""), "default");
}

test "modelFamilySuffix: claude" {
    const testing = @import("std").testing;
    const suff = modelFamilySuffix("claude");
    try testing.expect(suff.len > 0);
    try testing.expect(std.mem.indexOf(u8, suff, "agentic") != null);
}

test "modelFamilySuffix: default returns empty" {
    const testing = @import("std").testing;
    try testing.expectEqualStrings(modelFamilySuffix("default"), "");
    try testing.expectEqualStrings(modelFamilySuffix("unknown"), "");
}

test "containsIgnoreCase: basic" {
    const testing = @import("std").testing;
    try testing.expect(containsIgnoreCase("Hello World", "hello"));
    try testing.expect(containsIgnoreCase("Hello World", "WORLD"));
    try testing.expect(!containsIgnoreCase("Hello World", "xyz"));
    try testing.expect(containsIgnoreCase("Claude-Opus", "claude"));
}

test "listPrimary: returns 8 names" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const list = try listPrimary(allocator);
    defer {
        for (list) |n| allocator.free(n);
        allocator.free(list);
    }
    try testing.expectEqual(list.len, 8);
    try testing.expectEqualStrings(list[0], "build");
}

test "CapabilitySet: explore has read but not bash" {
    const testing = @import("std").testing;
    const caps = CapabilitySet.explore();
    try testing.expect(caps.read);
    try testing.expect(caps.glob);
    try testing.expect(caps.grep);
    try testing.expect(!caps.bash);
    try testing.expect(!caps.write);
    try testing.expect(!caps.edit);
}

test "CapabilitySet: edit has read/write/edit but not bash" {
    const testing = @import("std").testing;
    const caps = CapabilitySet.onlyEdit();
    try testing.expect(caps.read);
    try testing.expect(caps.write);
    try testing.expect(caps.edit);
    try testing.expect(caps.glob);
    try testing.expect(caps.grep);
    try testing.expect(!caps.bash);
}

test "CapabilitySet: full has all" {
    const testing = @import("std").testing;
    const caps = CapabilitySet.full();
    inline for (@typeInfo(CapabilitySet).@"struct".fields) |f| {
        try testing.expect(@field(caps, f.name));
    }
}

test "CapabilitySet: toolNames converts to strings" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const caps = CapabilitySet.explore();
    const names = try caps.toolNames(allocator);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    try testing.expectEqual(names.len, 3);
}

test "getBuiltin: explore has capabilities and skills" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const agent = (try getBuiltin(allocator, "explore")).?;
    defer agent.deinit(allocator);
    try testing.expect(agent.capabilities.read);
    try testing.expect(agent.capabilities.glob);
    try testing.expect(agent.capabilities.grep);
    try testing.expect(!agent.capabilities.bash);
    try testing.expectEqual(agent.skills.len, 1);
    try testing.expect(agent.skills[0] == .code_exploration);
}

test "getBuiltin: edit agent capabilities" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const agent = (try getBuiltin(allocator, "edit")).?;
    defer agent.deinit(allocator);
    try testing.expect(agent.capabilities.read);
    try testing.expect(agent.capabilities.write);
    try testing.expect(agent.capabilities.edit);
    try testing.expect(!agent.capabilities.bash);
    try testing.expectEqual(agent.skills.len, 1);
    try testing.expect(agent.skills[0] == .file_editing);
}

test "getBuiltin: ask has no capabilities" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const agent = (try getBuiltin(allocator, "ask")).?;
    defer agent.deinit(allocator);
    inline for (@typeInfo(CapabilitySet).@"struct".fields) |f| {
        try testing.expect(!(@field(agent.capabilities, f.name)));
    }
    try testing.expect(agent.skills[0] == .question_answering);
}

test "discover: finds builtin agent" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const agent = try discover(allocator, std.testing.io, "build");
    defer agent.deinit(allocator);
    try testing.expectEqualStrings(agent.name, "build");
    try testing.expect(agent.capabilities.read);
    try testing.expect(agent.capabilities.bash);
}

test "discover: UnknownAgent for nonexistent" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    try testing.expectError(error.UnknownAgent, discover(allocator, std.testing.io, "nonexistent-agent-zzz"));
}

test "listBySkill: finds code_exploration agents" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const descriptors = try listBySkill(allocator, std.testing.io, .code_exploration);
    defer {
        for (descriptors) |d| d.deinit(allocator);
        allocator.free(descriptors);
    }
    try testing.expect(descriptors.len >= 1);
    var found_explore = false;
    for (descriptors) |d| {
        if (std.mem.eql(u8, d.name, "explore")) found_explore = true;
    }
    try testing.expect(found_explore);
}

test "listByCapability: finds agents with read capability" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const descriptors = try listByCapability(allocator, std.testing.io, CapabilitySet{ .read = true });
    defer {
        for (descriptors) |d| d.deinit(allocator);
        allocator.free(descriptors);
    }
    try testing.expect(descriptors.len >= 1);
}

test "matchesFilter: skill tag match" {
    const testing = @import("std").testing;
    try testing.expect(matchesFilter(.{}, &.{.code_exploration}, null, .code_exploration));
    try testing.expect(!matchesFilter(.{}, &.{.code_review}, null, .code_exploration));
}

test "matchesFilter: capability filter" {
    const testing = @import("std").testing;
    try testing.expect(matchesFilter(CapabilitySet{ .read = true, .glob = true }, &.{}, CapabilitySet{ .read = true }, null));
    try testing.expect(!matchesFilter(CapabilitySet{ .read = true }, &.{}, CapabilitySet{ .read = true, .bash = true }, null));
}
