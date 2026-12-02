# Module Map

## Dependency rule

Inner layers (Core, State) MUST NOT import outer layers (Runtime, Integration). Adapters depend on interfaces defined in Core/State. No concrete provider/tool imports inside runtime.

## Target directory structure

```
src/
  core/        run.zig, run_state.zig, event.zig, policy_types.zig
  runtime/     runner.zig, model_loop.zig, compaction.zig
  state/       session.zig, run_store.zig, checkpoint.zig, memory_store.zig
  control/     policy.zig, permission.zig, guardrail.zig, budget.zig, approval.zig
  observability/ event_envelope.zig, tracing.zig, replay.zig
  integration/ llm/ (provider, capabilities), mcp.zig, tool/*, sandbox.zig, http/client.zig
  public/      lib.zig (re-exports only)
```

## Existing module migration

| Module | Lines | Current → Target | Action | Notes |
|--------|-------|------------------|--------|-------|
| `types.zig` | 701 | split: core types vs server types | extract | conflates OpenCode SDK v2 server types with runtime types |
| `processor.zig` | 1142 | `runtime/runner.zig` + `runtime/model_loop.zig` | evolve | owns model loop, tool dispatch, perms, JSON, skills, compaction, stop hook |
| `llm.zig` | 1099 | `integration/llm/provider.zig` + capabilities | refine | SSE, tool-call accumulation, model resolution; provider coupling |
| `config.zig` | 684 | `integration/config.zig` (keep fs knowledge here) | keep | JSONC, env keys, agents, MCP config; reloadability TBD |
| `client.zig` | 575 | `integration/http/client.zig` | keep | timeout/cancellation TBD |
| `mcp.zig` | 605 | `integration/mcp.zig` | refine | transports HTTP/stdio/SSE; lifecycle/ownership |
| `session.zig` | 230 | `state/session.zig` | keep | in-memory; must outlive runs |
| `session_json.zig` | 356 | `state/session_json.zig` | keep | round-trip persistence |
| `agent.zig` | 636 | `state/agent.zig` (definition + revision) | evolve | add versioning |
| `tool.zig` | 262 | `integration/tool/*` | refine | 14 executors; `bash` host exec is security gap |
| `permission.zig` | 126 | `control/permission.zig` | refine | glob rules; data-driven? |
| `sse.zig` | 181 | `observability/sse.zig` or integration | keep | backpressure TBD |
| `a2a.zig` | 385 | `runtime/handoff.zig` + agents-as-tools | evolve | context isolation |
| `lib.zig` | 44 | public boundary | keep | exports only |

## New modules

| Module | Purpose | Priority | Dependencies |
|--------|---------|----------|--------------|
| `core/run.zig` | Run type + lifecycle | P0 | core/run_state |
| `core/run_state.zig` | RunState | P0 | - |
| `core/event.zig` | Event/EventEnvelope | P0 | - |
| `control/policy.zig` | PolicyDecision pipeline | P0 | permission, guardrail |
| `control/guardrail.zig` | GuardrailResult | P0 | - |
| `control/approval.zig` | suspension/resumption | P0 | run |
| `integration/sandbox.zig` | ExecutionEnvironment interface | P0 | - |
| `state/run_store.zig` | RunStore + checkpoint | P1 | run_state |
| `state/checkpoint.zig` | Checkpoint | P1 | run_state |
| `state/memory_store.zig` | MemoryStore | P2 | - |
| `observability/tracing.zig` | structured tracing | P1 | event |
| `observability/replay.zig` | event replay | P1 | event, run_store |
| `integration/llm/capabilities.zig` | ModelCapabilities | P1 | - |
| `core/context_transfer.zig` | ContextTransfer | P2 | - |
| `core/operation_status.zig` | OperationStatus/outcome_unknown | P1 | - |
| `runtime/context_builder.zig` | ContextBuilder | P2 | - |
| `runtime/hooks.zig` | lifecycle hooks | P1 | run |
| `validation/json_schema.zig` | schema gen/validate | P1 | - |
---
