# Architecture

agent-sdk is being repositioned as a **Run-centric durable execution runtime**: `Run` (not `Agent`/`Runner`) is the central abstraction. This document describes the target seven-layer architecture. The current codebase is pre-redesign; see `MODULE_MAP.md`.

## Dependency direction

Core → Runtime → Services → Adapters. Inner layers never import outer layers. `src/` modules are being reorganized toward this; today several modules (e.g. `processor.zig`) mix layers.

## Seven layers

| # | Layer | Responsibility | Examples (target) |
|---|-------|----------------|-------------------|
| 1 | Application | Frontends, rendering, CLI | agent-cli |
| 2 | Public API | Stable import boundary (`lib.zig`) | `agent-sdk` exports |
| 3 | Runtime | Run lifecycle, model loop, tool dispatch, compaction | `core/run.zig`, `runtime/runner.zig`, `runtime/model_loop.zig` |
| 4 | Control | Policy, permissions, guardrails, approvals, budgets | `control/policy.zig`, `control/guardrail.zig` |
| 5 | State | Session, RunState, stores, checkpoints | `state/session.zig`, `state/run_store.zig` |
| 6 | Observability | Events, tracing, replay | `observability/event.zig`, `observability/tracing.zig` |
| 7 | Integration | LLM providers, MCP, HTTP, tool executors, sandbox | `integration/llm/*`, `integration/mcp.zig`, `integration/tool/*` |

## Five foundational concepts

1. **Run** — a single durable execution instance with its own state, events, and checkpoints. The unit of work and recovery.
2. **Agent** — a *definition* (system prompt, tool set, model prefs, revision). Snapshotted into a Run at start; agents are versioned.
3. **Session** — conversation container that can outlive Runs; holds messages and metadata.
4. **Tool** — definition (schema) → call (LLM request) → execution (sandboxed) → result. Four distinct artifacts.
5. **Provider / Model** — provider is a transport+auth; model is a capability-bearing endpoint. Capability negotiation is explicit.

## Key boundaries

- **Agent vs Run**: Agent is immutable definition; Run is mutable instance carrying a revision snapshot of the agent.
- **Session vs Run**: a Session may span many Runs; a Run references a Session but owns its execution state.
- **Tool definition / call / execution / result**: schema lives in tool registry; call is LLM output; execution is sandboxed; result is persisted event.
- **Provider vs Model**: provider handles wire protocol; model carries capabilities (`ModelCapabilities`).

## Run state machine

```mermaid
stateDiagram-v2
    [*] --> created
    created --> running
    running --> suspended_approval
    suspended_approval --> running
    running --> checkpointing
    checkpointing --> running
    running --> completed
    running --> failed
    running --> cancelled
    failed --> [*]
    completed --> [*]
    cancelled --> [*]
```

States: `created`, `running`, `suspended_approval`, `checkpointing`, `completed`, `failed`, `cancelled`.

## Checkpoint boundaries

Checkpoints are taken at deterministic points: after each model response, after each tool result, and before/after approval suspension. A checkpoint captures `RunState` + last event sequence number. Recovery resumes from the last checkpoint; in-flight operations are reconciled via the operation ledger.

## Policy pipeline

Request → input guardrails → permission evaluation (allow/ask/deny) → budget check → tool execution → output guardrails → final-output guardrails. Approvals suspend the Run. Guardrails: input, tool-input, tool-output, final-output, handoff.

## Memory tiers

- **Working**: in-run, ephemeral (arena).
- **Session**: conversation messages, survives Run end.
- **Episodic / retrieval**: `MemoryStore` for long-term recall (P2).

## Sandbox boundary

All tool execution (especially `bash`, file I/O) occurs behind an `ExecutionEnvironment` interface. The SDK guarantees no host execution in the default path; frontends configure the environment. Today `bash` runs on the host — see SECURITY.md and issue #34.

## Multi-agent patterns

- **Handoff**: transfer control to another agent (first-class primitive, P2).
- **Agents-as-tools**: invoke a sub-agent as a tool call (exists via `a2a.zig`).
- **Isolated child sessions**: child runs in its own session; context transfer is explicit (`ContextTransfer`).

Parent runs must not see child internals; only declared artifacts transfer.

## The 15 invariants (enforceable)

1. A `Run` is the only unit of durable execution; `Agent`/`Runner` are not.
2. `Agent` definitions are immutable and revisioned; a Run snapshots one revision.
3. `Session` can outlive any Run.
4. Tool execution never occurs on the host by default.
5. Permission defaults are deny for destructive operations.
6. Policy decisions are data, not control flow scattered in code.
7. Every state transition emits an `Event`/`EventEnvelope`.
8. Events are replayable after reconnect.
9. Checkpoints are the only recovery entry points.
10. In-flight operations are tracked with `outcome_unknown` recovery.
11. No references into temporary arenas cross the persistence boundary.
12. Provider coupling does not leak into runtime.
13. Tool calls may be serialized or parallelized only per declared capability.
14. Sub-agent internals are isolated from parents.
15. Public API changes require justification (talk-first).

## What we deliberately do not build

| Out of scope | Rationale |
|--------------|-----------|
| Polyglot bindings | Zig-only per CONTRIBUTING.md |
| Standalone application | Library only |
| New LLM providers beyond supported | Avoid sprawl |
| New abstractions without discussion | Talk-first policy |
| GUI / rendering | Frontend concern |
| Built-in sandbox implementation | Interface only; frontend chooses tech |
---
