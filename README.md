# Agent SDK

A Zig library for building durable, tool-using AI agent runtimes.

Agent SDK provides the core building blocks for agent execution: LLM provider integration, tool dispatch, permissions, sessions, MCP client support, compaction, and Run-centric execution primitives. It is designed as a library, not a standalone application.

## Requirements

- Zig `0.17.0` or newer
- macOS/Linux environment supported by Zig

## Build and Test

```sh
zig build test
```

The test suite compiles and runs all source-level tests.

## Quick Start

```zig
const sdk = @import("agent-sdk");

var session = try sdk.session.Session.init(allocator, .{
    .title = "My session",
    .agent = "build",
    .model_id = "gpt-4.1",
    .provider_id = "openai",
});
defer session.deinit();
```

Use `sdk.processor` for the multi-turn agent loop, `sdk.tool` for built-in tools, and `sdk.permission` for policy evaluation.

## Architecture Layers

- `core` — Run, RunState, events, sandbox interface
- `runtime` — model loop, tool dispatch, compaction, process execution
- `control` — permissions, policy, guardrails, approvals, budgets
- `state` — sessions, agents, run store, checkpoints
- `integration` — LLM providers, MCP, HTTP client, tools, config
- `observability` — events, tracing, replay primitives

Key public entry points:

- `sdk.llm` — chat completions and streaming
- `sdk.mcp` — MCP client
- `sdk.processor` — agent turn processing
- `sdk.tool` — built-in tool executors
- `sdk.permission` — permission rule engine
- `sdk.session` / `sdk.session_json` — session state and persistence
- `sdk.config` — configuration parsing

## Architecture

The target layer model and dependency direction are documented in `docs/ARCHITECTURE.md`. Inner layers must not import outer layers. Public API changes are exposed only through `src/lib.zig`.

## Security Model

- The `bash` tool is disabled by default; some built-in tools (glob, grep, web, skill, snapshot) currently use host shell helpers.
- Tool execution is intended to run behind an `ExecutionEnvironment` sandbox interface.
- Permission evaluation defaults to deny for unknown requests (target behavior; current implementation may prompt for unknown tools).
- Skill names are validated to prevent path traversal.
- Tool output is not executed as shell commands.

Frontends are responsible for providing sandbox implementations, approvals, and network policy.

## Development

Run tests before committing:

```sh
zig build test
```

See `docs/ARCHITECTURE.md` and `docs/MODULE_MAP.md` for the migration roadmap.

## License

See `LICENSE`.