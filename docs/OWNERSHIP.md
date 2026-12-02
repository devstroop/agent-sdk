# Ownership and Allocator Lifetime

## Six allocator rules

1. Caller owns returned owned slices unless a function documents an arena.
2. Functions needing scratch space take an explicit arena parameter.
3. No hidden global allocators inside library code.
4. Arena-backed data must not escape its arena's lifetime.
5. Persistence boundary: no references into temporary arenas may be stored.
6. Tool execution results are owned by the caller; SDK copies into session/store.

## Per-type ownership

| Type | Allocates | Frees | Arena vs general |
|------|-----------|-------|------------------|
| `Session` | general | caller (`deinit`) | general |
| `Run` / `RunState` | general | caller / RunStore | general |
| `Message` | general | caller | general |
| `ToolDef` | general (name/desc) + arena (params) | caller | mixed |
| `Event` / `EventEnvelope` | arena (payload) | arena | arena |
| `Checkpoint` | general | RunStore | general |
| `ToolCall` / `ToolResult` | general | caller | general |

## Event payload ownership

Events carry payloads allocated in the run's event arena; observers must copy if they outlive the event. Envelopes include sequence number and timestamp.

## Tool execution memory contract

Tool executors return `Result` with owned stdout/stderr; caller frees. SDK copies needed content into session messages; executors must not retain caller buffers.
---
