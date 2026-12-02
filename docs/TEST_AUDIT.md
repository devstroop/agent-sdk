# Test / Coverage Audit

## Existing tests

`zig build test` compiles test blocks in source files. `src/lib.zig` contains a
`test { @import("std").testing.refAllDecls(@This()); }` block that pulls in every
public module so its `test` blocks are discovered and run. Current suite: **101
tests, all passing** (as of this audit update), covering: ToolState status,
SessionStatus, Session/AgentInfo clone, Message role, permission manager
evaluate + globMatch, lookupToolDef, buildToolDefsFiltered, validateToolArgs,
copyMessageOwned, session JSON round-trip, SSE parsing, LLM provider
request/response/SSE accumulation, MCP client framing, config parsing (JSONC),
checkpoint serialization, run store, event envelopes, and agent state.

## Critical untested paths

- Tool dispatch / executeTool (all 14 executors).
- Permission evaluation with glob patterns (edge cases).
- Compaction logic (processor).
- MCP transports (HTTP/stdio/SSE).
- Error paths / invalid input.
- LLM streaming accumulation.

## Recommended minimum test set for Phase 1

- Run state transitions.
- Event envelope serialization/replay.
- Checkpoint round-trip.
- Policy pipeline decisions.
- Sandbox interface contract tests.
- Tool arg validation per tool.
- Session outlives Run.
---
