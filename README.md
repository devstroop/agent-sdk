# Agent SDK

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.16.0-orange)](https://ziglang.org/download/)

Core agent library for building AI-powered tools. Used by [agent-cli](https://github.com/devstroop/agent-cli) and available for custom frontends. 13 source files, ~5,800 lines of Zig.

## Modules

| Module | Lines | Purpose |
|--------|-------|---------|
| `llm.zig` | 1,099 | HTTP chat completions client, SSE streaming, JSON response parsing, tool call accumulation, model resolution |
| `processor.zig` | 1,012 | Multi-turn tool loop (max 25), tool dispatch, permission prompts, JSON output, progressive skills, compaction, stop hook |
| `config.zig` | 684 | JSONC config parser with comment/trailing-comma stripping, provider config, API key resolution, agent definitions, MCP server config |
| `types.zig` | 573 | Shared types: Message, ToolCall, ToolDef, ChatRequest, ChatResponse, ProviderConfig |
| `client.zig` | 533 | Low-level HTTP client (request construction, headers, response handling) |
| `mcp.zig` | 505 | MCP client — HTTP/stdio/SSE transports, JSON-RPC dispatch, tools/list + tools/call |
| `session_json.zig` | 332 | Session JSON serialization/deserialization (parse AI conversation history from disk) |
| `agent.zig` | 287 | 8 built-in agent definitions and system prompts (build, plan, ask, edit, review, summary, title, compaction) |
| `tool.zig` | 262 | 14 tool executors: bash, read, write, glob, grep, webfetch, edit, question, skill, todowrite, plan, websearch, snapshot, task |
| `sse.zig` | 181 | Server-Sent Events protocol parser |
| `session.zig` | 167 | In-memory session state (messages, tool results, token counts, loaded skills cache) |
| `permission.zig` | 126 | Glob-based permission rule engine (allow/ask/deny tiers) |
| `lib.zig` | 18 | Module re-exports — single import point |

## Install

Add to your `build.zig.zon`:

```zig
.{
    .name = "your-project",
    .version = "0.1.0",
    .dependencies = .{
        .@"agent-sdk" = .{
            .url = "https://github.com/devstroop/agent-sdk/archive/main.tar.gz",
            .hash = "...",
        },
    },
}
```

Or import directly from a local path in your `build.zig`:

```zig
const sdk_mod = b.createModule(.{
    .root_source_file = b.path("../agent-sdk/src/lib.zig"),
    .target = target,
    .optimize = optimize,
});
```

## Usage

```zig
const sdk = @import("agent-sdk");

// Parse a session from JSON
var session = try sdk.session_json.parse(allocator, json_text);
defer session.deinit();

// Create a session programmatically
var session = try sdk.session.Session.init(allocator, .{
    .title = "My session",
    .agent = "build",
    .model_id = "deepseek-v4-flash-free",
    .provider_id = "opencode",
});
defer session.deinit();

// Add messages
try session.addMessage(.{ .role = "user", .content = "Hello!" });

// Load a config
var config = try sdk.config.Config.load(allocator, io, null);
defer config.deinit(allocator);

// Resolve a model provider
const prov = try sdk.config.resolveModelProvider(allocator, &config, "opencode/deepseek-v4-flash-free");

// Create an LLM provider
var provider = sdk.llm.Provider.init(allocator, io, prov.config, prov.api_key);

// Build tool definitions
var arena = std.heap.ArenaAllocator.init(allocator);
defer arena.deinit();
const tools = try sdk.processor.buildToolDefs(allocator, arena.allocator());
defer {
    for (tools) |*t| t.deinit(allocator);
    allocator.free(tools);
}

// Run the agent loop with streaming output
// OnToken callback receives streaming text for real-time display
const on_token = sdk.llm.OnToken{
    .context = @ptrCast(&my_renderer),
    .callback = myRenderCallback,
};

const result = try sdk.processor.processTurnWithTools(
    allocator, io, &provider, &session, model_id,
    skip_perms, format_json, on_token, show_thinking,
    writer, reader, temperature, max_tokens, top_p, variant,
    tools, &[_]sdk.mcp.McpServer{},
);
defer result.deinit(allocator);
```

## Architecture

```
agent-sdk (library)
├── lib.zig               → re-exports all modules
├── types.zig             → shared types (Message, ToolCall, ToolDef, etc.)
├── config.zig            → JSONC parsing, provider/model resolution
├── client.zig            → HTTP client (request/response)
├── llm.zig               → LLM provider (SSE streaming, tool call accumulation)
├── sse.zig               → SSE protocol parser
├── session.zig           → in-memory session state
├── session_json.zig      → session ↔ JSON serialization
├── agent.zig             → agent definitions + system prompts
├── tool.zig              → tool executors (bash, read, write, glob, etc.)
├── permission.zig        → permission rule engine
├── mcp.zig               → MCP client (HTTP/stdio/SSE transports)
└── processor.zig         → core agent loop (processTurn, processAsk, etc.)
```

## Design Principles

### Callback-driven streaming
The SDK does not render output. It provides an `OnToken` callback interface — frontends wire their own rendering (markdown, plain text, JSON lines). This keeps the SDK free of presentation concerns.

### Thin CLI, fat library
The `agent-cli` package is the canonical frontend (~2,600 lines). All agent logic lives in this SDK. Third-party frontends can reuse the full agent loop without duplicating any logic.

### Config dependency
`config.zig` handles JSONC parsing with comment stripping, trailing-comma tolerance, and env-based API key resolution. It is the only module with filesystem knowledge — all other modules operate on parsed configs.

## Build

```bash
zig build
zig build test
```

Requires [Zig 0.16.0](https://ziglang.org/download/).

## License

MIT — see [LICENSE](LICENSE).
