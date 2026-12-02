const std = @import("std");

const json = std.json;

pub const AgentConfig = struct {
    description: []const u8,
    systemPrompt: []const u8,

    pub fn deinit(self: *AgentConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.description);
        allocator.free(self.systemPrompt);
    }
};

pub const MCPServerConfig = struct {
    /// Transport type: "http" (default for url), "stdio" (default for command), "sse"
    transport: ?[]const u8 = null,
    url: ?[]const u8 = null,
    command: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    env: ?std.StringHashMap([]const u8) = null,

    pub fn deinit(self: *MCPServerConfig, allocator: std.mem.Allocator) void {
        if (self.transport) |t| allocator.free(t);
        if (self.url) |u| allocator.free(u);
        if (self.command) |c| allocator.free(c);
        if (self.args) |arr| {
            for (arr) |a| allocator.free(a);
            allocator.free(arr);
        }
        if (self.env) |*env| {
            var iter = env.iterator();
            while (iter.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            env.deinit();
        }
    }
};

pub const Config = struct {
    disabled_providers: ?[]const []const u8 = null,
    provider: ?std.StringHashMap(ProviderConfig) = null,
    agents: ?std.StringHashMap(AgentConfig) = null,
    mcp_servers: ?std.StringHashMap(MCPServerConfig) = null,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.provider) |*providers| {
            var iter = providers.iterator();
            while (iter.next()) |entry| {
                entry.value_ptr.deinit(allocator);
                allocator.free(entry.key_ptr.*);
            }
            providers.deinit();
        }
        if (self.disabled_providers) |dp| {
            for (dp) |p| allocator.free(p);
            allocator.free(dp);
        }
        if (self.agents) |*agents| {
            var iter = agents.iterator();
            while (iter.next()) |entry| {
                entry.value_ptr.deinit(allocator);
                allocator.free(entry.key_ptr.*);
            }
            agents.deinit();
        }
        if (self.mcp_servers) |*mcp| {
            var iter = mcp.iterator();
            while (iter.next()) |entry| {
                entry.value_ptr.deinit(allocator);
                allocator.free(entry.key_ptr.*);
            }
            mcp.deinit();
        }
    }

    pub fn empty() Config {
        return Config{
            .provider = null,
            .disabled_providers = null,
            .agents = null,
            .mcp_servers = null,
        };
    }
};

pub const ProviderConfig = struct {
    name: []const u8,
    npm: ?[]const u8 = null,
    options: ProviderOptions,
    models: ?std.StringHashMap(ModelConfig) = null,

    pub fn deinit(self: *ProviderConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.npm) |n| allocator.free(n);
        self.options.deinit(allocator);
        if (self.models) |*models| {
            var iter = models.iterator();
            while (iter.next()) |entry| {
                entry.value_ptr.deinit(allocator);
                allocator.free(entry.key_ptr.*);
            }
            models.deinit();
        }
    }
};

pub const ProviderOptions = struct {
    baseURL: []const u8,
    headers: ?std.StringHashMap([]const u8) = null,

    pub fn deinit(self: *ProviderOptions, allocator: std.mem.Allocator) void {
        allocator.free(self.baseURL);
        if (self.headers) |*h| {
            var iter = h.iterator();
            while (iter.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            h.deinit();
        }
    }
};

pub const ModelConfig = struct {
    name: []const u8,

    pub fn deinit(self: *ModelConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

/// Strip comments from JSONC text (// and /* */) and trailing commas.
/// Handles strings — does not strip `//` or `/*` inside string literals.
fn stripComments(input: []const u8, allocator: std.mem.Allocator, strip_trailing: bool) ![]const u8 {
    var result = try std.ArrayList(u8).initCapacity(allocator, input.len);
    defer result.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        // Handle string literals — pass through verbatim
        if (input[i] == '"') {
            try result.append(allocator, '"');
            i += 1;
            while (i < input.len and input[i] != '"') {
                if (input[i] == '\\') {
                    try result.append(allocator, input[i]);
                    i += 1;
                    if (i < input.len) {
                        try result.append(allocator, input[i]);
                        i += 1;
                    }
                } else {
                    try result.append(allocator, input[i]);
                    i += 1;
                }
            }
            if (i < input.len) {
                try result.append(allocator, '"');
                i += 1;
            }
            continue;
        }

        // Single-line comment
        if (i + 1 < input.len and input[i] == '/' and input[i + 1] == '/') {
            i += 2;
            while (i < input.len and input[i] != '\n') : (i += 1) {}
            continue;
        }
        // Block comment
        if (i + 1 < input.len and input[i] == '/' and input[i + 1] == '*') {
            i += 2;
            while (i + 1 < input.len and !(input[i] == '*' and input[i + 1] == '/')) : (i += 1) {}
            if (i + 1 >= input.len) {
                i = input.len;
                continue;
            }
            i += 2;
            continue;
        }
        // Trailing comma before } or ]
        if (strip_trailing and input[i] == ',') {
            var j = i + 1;
            while (j < input.len) {
                if (input[j] == ' ' or input[j] == '\t' or input[j] == '\n' or input[j] == '\r') {
                    j += 1;
                    continue;
                }
                if (j + 1 < input.len and input[j] == '/' and input[j + 1] == '/') {
                    j += 2;
                    while (j < input.len and input[j] != '\n') : (j += 1) {}
                    continue;
                }
                if (j + 1 < input.len and input[j] == '/' and input[j + 1] == '*') {
                    j += 2;
                    while (j + 1 < input.len and !(input[j] == '*' and input[j + 1] == '/')) : (j += 1) {}
                    if (j + 1 < input.len) j += 2;
                    continue;
                }
                break;
            }
            if (j < input.len and (input[j] == '}' or input[j] == ']')) {
                i = j;
                continue;
            }
        }
        try result.append(allocator, input[i]);
        i += 1;
    }
    return try result.toOwnedSlice(allocator);
}

fn stripJsoncComments(input: []const u8, allocator: std.mem.Allocator) ![]const u8 {
    return stripComments(input, allocator, true);
}

fn stripJsonComments(input: []const u8, allocator: std.mem.Allocator) ![]const u8 {
    return stripComments(input, allocator, false);
}

/// Derive the expected API key env var name from a provider ID.
/// e.g. "my-provider" -> "MY_PROVIDER_API_KEY"
/// Every character outside [A-Za-z0-9] maps to `_` so ids like
/// "openai.com" or "my provider" still yield valid env var names.
pub fn apiKeyEnvVar(provider_id: []const u8, allocator: std.mem.Allocator) ![]const u8 {
    var buf = try std.ArrayList(u8).initCapacity(allocator, provider_id.len + 9);
    errdefer buf.deinit(allocator);
    for (provider_id) |c| {
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9')) {
            try buf.append(allocator, std.ascii.toUpper(c));
        } else {
            try buf.append(allocator, '_');
        }
    }
    try buf.appendSlice(allocator, "_API_KEY");
    return try buf.toOwnedSlice(allocator);
}

/// Load config from a file path. Returns null if file doesn't exist.
pub fn loadFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !?Config {
    const dir = std.Io.Dir.cwd();
    const raw = std.Io.Dir.readFileAlloc(dir, io, path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(raw);

    const cleaned = try stripJsoncComments(raw, allocator);
    defer allocator.free(cleaned);

    return (try parse(allocator, cleaned));
}

/// Parse config from a JSON string.
pub fn parse(allocator: std.mem.Allocator, json_text: []const u8) !Config {
    const cleaned = try stripJsonComments(json_text, allocator);
    defer allocator.free(cleaned);
    const parsed = json.parseFromSlice(json.Value, allocator, cleaned, .{}) catch return error.InvalidConfig;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidConfig;

    var config = Config{};
    errdefer config.deinit(allocator);

    // disabled_providers
    if (root.object.get("disabled_providers")) |dp| {
        if (dp == .array) {
            const arr = try allocator.alloc([]const u8, dp.array.items.len);
            var committed_dp = false;
            errdefer {
                if (!committed_dp) allocator.free(arr);
            }
            var parsed_count: usize = 0;
            errdefer {
                if (!committed_dp) for (arr[0..parsed_count]) |a| allocator.free(a);
            }
            for (dp.array.items) |item| {
                if (item != .string) return error.InvalidConfig;
            }
            for (dp.array.items) |item| {
                arr[parsed_count] = try allocator.dupe(u8, item.string);
                parsed_count += 1;
            }
            committed_dp = true;
            config.disabled_providers = arr;
        }
    }

    // agent
    if (root.object.get("agent")) |agents_val| {
        if (agents_val == .object) {
            var agent_map = std.StringHashMap(AgentConfig).init(allocator);
            var committed_agent = false;
            errdefer {
                if (!committed_agent) {
                    var iter = agent_map.iterator();
                    while (iter.next()) |entry| {
                        entry.value_ptr.deinit(allocator);
                        allocator.free(entry.key_ptr.*);
                    }
                    agent_map.deinit();
                }
            }
            var aiter = agents_val.object.iterator();
            while (aiter.next()) |entry| {
                const ak = try allocator.dupe(u8, entry.key_ptr.*);
                var ak_committed = false;
                errdefer if (!ak_committed) allocator.free(ak);
                if (entry.value_ptr.* != .object) {
                    allocator.free(ak);
                    continue;
                }
                const aobj = entry.value_ptr.*.object;
                const desc_val = aobj.get("description") orelse return error.InvalidConfig;
                if (desc_val != .string) return error.InvalidConfig;
                const desc = try allocator.dupe(u8, desc_val.string);
                var desc_committed = false;
                errdefer if (!desc_committed) allocator.free(desc);
                const sp_val = aobj.get("systemPrompt") orelse return error.InvalidConfig;
                if (sp_val != .string) return error.InvalidConfig;
                const sp = try allocator.dupe(u8, sp_val.string);
                var sp_committed = false;
                errdefer if (!sp_committed) allocator.free(sp);
                try agent_map.put(ak, .{ .description = desc, .systemPrompt = sp });
                ak_committed = true;
                desc_committed = true;
                sp_committed = true;
            }
            committed_agent = true;
            config.agents = agent_map;
        }
    }

    // mcpServers
    if (root.object.get("mcpServers")) |mcp_val| {
        if (mcp_val == .object) {
            var mcp_map = std.StringHashMap(MCPServerConfig).init(allocator);
            var committed_mcp = false;
            errdefer {
                if (!committed_mcp) {
                    var iter = mcp_map.iterator();
                    while (iter.next()) |entry| {
                        entry.value_ptr.deinit(allocator);
                        allocator.free(entry.key_ptr.*);
                    }
                    mcp_map.deinit();
                }
            }
            var miter = mcp_val.object.iterator();
            while (miter.next()) |entry| {
                const mk = try allocator.dupe(u8, entry.key_ptr.*);
                var mk_committed = false;
                errdefer if (!mk_committed) allocator.free(mk);
                if (entry.value_ptr.* != .object) {
                    allocator.free(mk);
                    continue;
                }
                const obj = entry.value_ptr.*.object;

                var server_cfg = MCPServerConfig{};
                var server_cfg_committed = false;
                errdefer if (!server_cfg_committed) server_cfg.deinit(allocator);

                if (obj.get("transport")) |tv| {
                    if (tv == .string) server_cfg.transport = try allocator.dupe(u8, tv.string);
                }
                if (obj.get("url")) |uv| {
                    if (uv == .string) server_cfg.url = try allocator.dupe(u8, uv.string);
                }
                if (obj.get("command")) |cv| {
                    if (cv == .string) server_cfg.command = try allocator.dupe(u8, cv.string);
                }
                if (obj.get("args")) |av| {
                    if (av == .array) {
                        const arr = try allocator.alloc([]const u8, av.array.items.len);
                        var arr_committed = false;
                        errdefer if (!arr_committed) allocator.free(arr);
                        var parsed_count2: usize = 0;
                        var args_items_committed = false;
                        errdefer if (!args_items_committed) for (arr[0..parsed_count2]) |a| allocator.free(a);
                        for (av.array.items) |item| {
                            if (item != .string) return error.InvalidConfig;
                            arr[parsed_count2] = try allocator.dupe(u8, item.string);
                            parsed_count2 += 1;
                        }
                        server_cfg.args = arr;
                        arr_committed = true;
                        args_items_committed = true;
                    }
                }
                if (obj.get("env")) |ev| {
                    if (ev == .object) {
                        var env_map = std.StringHashMap([]const u8).init(allocator);
                        var env_committed = false;
                        errdefer {
                            if (!env_committed) {
                                var eiter = env_map.iterator();
                                while (eiter.next()) |eentry| {
                                    allocator.free(eentry.key_ptr.*);
                                    allocator.free(eentry.value_ptr.*);
                                }
                                env_map.deinit();
                            }
                        }
                        var eiter = ev.object.iterator();
                        while (eiter.next()) |eentry| {
                            const ek = try allocator.dupe(u8, eentry.key_ptr.*);
                            var ek_committed = false;
                            errdefer if (!ek_committed) allocator.free(ek);
                            if (eentry.value_ptr.* != .string) return error.InvalidConfig;
                            const evl = try allocator.dupe(u8, eentry.value_ptr.*.string);
                            var evl_committed = false;
                            errdefer if (!evl_committed) allocator.free(evl);
                            try env_map.put(ek, evl);
                            ek_committed = true;
                            evl_committed = true;
                        }
                        server_cfg.env = env_map;
                        env_committed = true;
                    }
                }
                try mcp_map.put(mk, server_cfg);
                mk_committed = true;
                server_cfg_committed = true;
            }
            committed_mcp = true;
            config.mcp_servers = mcp_map;
        }
    }

    // provider
    if (root.object.get("provider")) |prov| {
        if (prov == .object) {
            var providers = std.StringHashMap(ProviderConfig).init(allocator);
            var committed_prov = false;
            errdefer {
                if (!committed_prov) {
                    var iter = providers.iterator();
                    while (iter.next()) |entry| {
                        entry.value_ptr.deinit(allocator);
                        allocator.free(entry.key_ptr.*);
                    }
                    providers.deinit();
                }
            }

            var iter = prov.object.iterator();
            while (iter.next()) |entry| {
                const pkey = try allocator.dupe(u8, entry.key_ptr.*);
                var pkey_committed = false;
                errdefer if (!pkey_committed) allocator.free(pkey);
                var pval = try parseProviderConfig(allocator, entry.value_ptr.*);
                var pval_committed = false;
                errdefer if (!pval_committed) pval.deinit(allocator);
                try providers.put(pkey, pval);
                pkey_committed = true;
                pval_committed = true;
            }
            committed_prov = true;
            config.provider = providers;
        }
    }

    return config;
}

fn parseProviderConfig(allocator: std.mem.Allocator, val: json.Value) !ProviderConfig {
    if (val != .object) return error.InvalidConfig;
    const obj = val.object;

    const name_val = obj.get("name") orelse return error.InvalidConfig;
    if (name_val != .string) return error.InvalidConfig;
    const name = try allocator.dupe(u8, name_val.string);
    errdefer allocator.free(name);

    const npm = if (obj.get("npm")) |nv| blk: {
        if (nv != .string) return error.InvalidConfig;
        break :blk try allocator.dupe(u8, nv.string);
    } else null;
    errdefer if (npm) |n| allocator.free(n);

    const opts_val = obj.get("options") orelse return error.InvalidConfig;
    var options = try parseProviderOptions(allocator, opts_val);
    errdefer options.deinit(allocator);

    var models: ?std.StringHashMap(ModelConfig) = null;
    if (obj.get("models")) |mval| {
        if (mval == .object) {
            var m = std.StringHashMap(ModelConfig).init(allocator);
            errdefer {
                var iter = m.iterator();
                while (iter.next()) |me| {
                    me.value_ptr.deinit(allocator);
                    allocator.free(me.key_ptr.*);
                }
                m.deinit();
            }
            var miter = mval.object.iterator();
            while (miter.next()) |me| {
                const mk = try allocator.dupe(u8, me.key_ptr.*);
                var mk_committed = false;
                errdefer if (!mk_committed) allocator.free(mk);
                var mv = try parseModelConfig(allocator, me.value_ptr.*);
                var mv_committed = false;
                errdefer if (!mv_committed) mv.deinit(allocator);
                try m.put(mk, mv);
                mk_committed = true;
                mv_committed = true;
            }
            models = m;
        }
    }

    return ProviderConfig{ .name = name, .npm = npm, .options = options, .models = models };
}

fn parseProviderOptions(allocator: std.mem.Allocator, val: json.Value) !ProviderOptions {
    if (val != .object) return error.InvalidConfig;
    const obj = val.object;

    const baseURL = if (obj.get("baseURL")) |bv| blk: {
        if (bv != .string) return error.InvalidConfig;
        break :blk try allocator.dupe(u8, bv.string);
    } else try allocator.dupe(u8, "");
    errdefer allocator.free(baseURL);

    var headers: ?std.StringHashMap([]const u8) = null;
    if (obj.get("headers")) |hval| {
        if (hval == .object) {
            var h = std.StringHashMap([]const u8).init(allocator);
            errdefer {
                var iter = h.iterator();
                while (iter.next()) |he| {
                    allocator.free(he.key_ptr.*);
                    allocator.free(he.value_ptr.*);
                }
                h.deinit();
            }
            var hiter = hval.object.iterator();
            while (hiter.next()) |he| {
                const hk = try allocator.dupe(u8, he.key_ptr.*);
                var hk_committed = false;
                errdefer if (!hk_committed) allocator.free(hk);
                if (he.value_ptr.* != .string) return error.InvalidConfig;
                const hv = try allocator.dupe(u8, he.value_ptr.*.string);
                var hv_committed = false;
                errdefer if (!hv_committed) allocator.free(hv);
                try h.put(hk, hv);
                hk_committed = true;
                hv_committed = true;
            }
            headers = h;
        }
    }

    return ProviderOptions{ .baseURL = baseURL, .headers = headers };
}

fn parseModelConfig(allocator: std.mem.Allocator, val: json.Value) !ModelConfig {
    if (val != .object) return error.InvalidConfig;
    const name = if (val.object.get("name")) |n| blk: {
        if (n != .string) return error.InvalidConfig;
        break :blk try allocator.dupe(u8, n.string);
    } else try allocator.dupe(u8, "unknown");
    return ModelConfig{ .name = name };
}

/// Find the config file. Checks project-level .agent/config.jsonc first,
/// then user-level ~/.config/agent/config.jsonc.
pub fn find(io: std.Io, allocator: std.mem.Allocator, project_dir: ?[]const u8) !?Config {
    if (project_dir) |dir| {
        const proj_path = try std.fmt.allocPrint(allocator, "{s}/.agent/config.jsonc", .{dir});
        defer allocator.free(proj_path);
        if (try loadFile(io, allocator, proj_path)) |cfg| return cfg;
    }
    // std.posix.getenv returns process-owned memory (do not free). Check
    // USERPROFILE too so Windows-style environments still resolve a home dir.
    const home = std.posix.getenv("HOME") orelse std.posix.getenv("USERPROFILE") orelse return null;
    const home_path = try std.fmt.allocPrint(allocator, "{s}/.config/agent/config.jsonc", .{home});
    defer allocator.free(home_path);
    return try loadFile(io, allocator, home_path);
}

test "stripJsoncComments: single-line" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const input = "{\"key\": \"value\" // comment\n}";
    const result = try stripJsoncComments(input, allocator);
    defer allocator.free(result);
    try testing.expectEqualStrings(result, "{\"key\": \"value\" \n}");
}

test "stripJsoncComments: block comment" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const input = "{\"key\": /* block */ \"value\"}";
    const result = try stripJsoncComments(input, allocator);
    defer allocator.free(result);
    try testing.expectEqualStrings(result, "{\"key\":  \"value\"}");
}

test "stripJsoncComments: trailing comma" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const input = "{\"a\": 1, \"b\": 2,}";
    const result = try stripJsoncComments(input, allocator);
    defer allocator.free(result);
    try testing.expectEqualStrings(result, "{\"a\": 1, \"b\": 2}");
}

test "stripJsoncComments: preserves string with // inside" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const input = "{\"url\": \"http://example.com\"}";
    const result = try stripJsoncComments(input, allocator);
    defer allocator.free(result);
    try testing.expectEqualStrings(result, input);
}

test "apiKeyEnvVar: simple provider" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const result = try apiKeyEnvVar("my-provider", allocator);
    defer allocator.free(result);
    try testing.expectEqualStrings(result, "MY_PROVIDER_API_KEY");
}

test "apiKeyEnvVar: all-caps provider" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const result = try apiKeyEnvVar("OPENCODE", allocator);
    defer allocator.free(result);
    try testing.expectEqualStrings(result, "OPENCODE_API_KEY");
}

test "apiKeyEnvVar: with dots" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const result = try apiKeyEnvVar("my.provider", allocator);
    defer allocator.free(result);
    try testing.expectEqualStrings(result, "MY_PROVIDER_API_KEY");
}

test "parse: minimal provider config" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const json_text =
        \\{
        \\  "provider": {
        \\    "test-provider": {
        \\      "name": "Test",
        \\      "npm": "@test/provider",
        \\      "options": {
        \\        "baseURL": "http://localhost:8080/v1"
        \\      },
        \\      "models": {
        \\        "model-1": { "id": "m1", "name": "Model 1", "contextTokens": 4096 }
        \\      }
        \\    }
        \\  }
        \\}
    ;
    var cfg = try parse(allocator, json_text);
    defer cfg.deinit(allocator);
    try testing.expect(cfg.provider != null);
    const entry = cfg.provider.?.get("test-provider").?;
    try testing.expectEqualStrings(entry.name, "Test");
    try testing.expectEqualStrings(entry.options.baseURL, "http://localhost:8080/v1");
    try testing.expect(entry.models != null);
    const m = entry.models.?.get("model-1").?;
    try testing.expectEqualStrings(m.name, "Model 1");
}

test "parse: with agents" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const json_text =
        \\{
        \\  "agent": {
        \\    "my-agent": {
        \\      "description": "My custom agent",
        \\      "systemPrompt": "You are a custom agent"
        \\    }
        \\  }
        \\}
    ;
    var cfg = try parse(allocator, json_text);
    defer cfg.deinit(allocator);
    try testing.expect(cfg.agents != null);
    const a = cfg.agents.?.get("my-agent").?;
    try testing.expectEqualStrings(a.description, "My custom agent");
    try testing.expectEqualStrings(a.systemPrompt, "You are a custom agent");
}

test "parse: with disabled_providers" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    const json_text =
        \\{ "disabled_providers": ["provider-a", "provider-b"] }
    ;
    var cfg = try parse(allocator, json_text);
    defer cfg.deinit(allocator);
    try testing.expect(cfg.disabled_providers != null);
    try testing.expectEqualStrings(cfg.disabled_providers.?[0], "provider-a");
    try testing.expectEqualStrings(cfg.disabled_providers.?[1], "provider-b");
}

test "parse: empty config" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;
    var cfg = try parse(allocator, "{}");
    defer cfg.deinit(allocator);
    try testing.expect(cfg.provider == null);
    try testing.expect(cfg.agents == null);
    try testing.expect(cfg.disabled_providers == null);
}

test "parse: malformed JSON returns error" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    // Not even valid JSON
    const result = parse(allocator, "not json at all");
    try testing.expectError(error.InvalidConfig, result);

    // Trailing comma
    const result2 = parse(allocator, "{\"provider\": {},}");
    try testing.expectError(error.InvalidConfig, result2);
}

test "parse: empty string returns error" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    const result = parse(allocator, "");
    try testing.expectError(error.InvalidConfig, result);
}

test "parse: missing baseURL defaults to empty string" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    // Provider with options but no baseURL should use empty string default
    const json_text =
        \\{
        \\  "provider": {
        \\    "no-url": {
        \\      "name": "NoURL",
        \\      "npm": "@test/nourl",
        \\      "options": {}
        \\    }
        \\  }
        \\}
    ;
    var cfg = try parse(allocator, json_text);
    defer cfg.deinit(allocator);
    try testing.expect(cfg.provider != null);
    const entry = cfg.provider.?.get("no-url").?;
    try testing.expectEqualStrings(entry.options.baseURL, "");
}

test "parse: config with comments stripped (JSONC)" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    // JSONC: comments are stripped before parsing
    const json_text =
        \\{
        \\  // This is a comment
        \\  "provider": {
        \\    "test": {
        \\      "name": "Test",
        \\      "npm": "@test/provider",
        \\      "options": {
        \\        "baseURL": "http://localhost:8080/v1"
        \\      }
        \\    }
        \\  }
        \\  /* block comment */
        \\}
    ;
    var cfg = try parse(allocator, json_text);
    defer cfg.deinit(allocator);
    try testing.expect(cfg.provider != null);
    try testing.expect(cfg.provider.?.get("test") != null);
}

test "Config.empty returns empty config" {
    const testing = @import("std").testing;
    const cfg = Config.empty();
    try testing.expect(cfg.provider == null);
    try testing.expect(cfg.agents == null);
    try testing.expect(cfg.disabled_providers == null);
    try testing.expect(cfg.mcp_servers == null);
}
