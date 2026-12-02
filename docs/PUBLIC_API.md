# Public API Contract

## Stability policy

Pre-1.0. `src/lib.zig` is the single import boundary. New exports require justification (talk-first). Breaking changes noted in commits; formal changelog at 1.0.

## Public exports today (lib.zig)

| Export | Status |
|--------|--------|
| `types` | keep (split server vs runtime types) |
| `sse` | keep |
| `client` | keep (internalize some helpers) |
| `config` | keep |
| `tool` | refine (move executors behind interface) |
| `permission` | refine |
| `policy` | keep (permission→decision mapping, budget gate) |
| `guardrail` | keep (stage/result/decision types) |
| `approval` | keep (interactive approval flow types) |
| `budget` | keep (token budget tracking) |
| `llm` | refine (provider interface) |
| `session` | keep (state layer) |
| `agent` | evolve (add revision) |
| `mcp` | refine |
| `processor` | deprecate entry points → Runner |
| `session_json` | keep |
| `a2a` | evolve → handoff/agents-as-tools |
| `run` | keep (Run state machine) |
| `event` | keep (event envelopes/kinds) |
| `sandbox` | keep (execution boundary interface) |
| `run_store` | keep (run persistence) |
| `checkpoint` | keep (checkpoint serialization) |
| `model_loop` | refine (merge into Runner) |
| `tool_dispatch` | refine (merge into Runner) |
| `tool_registry` | refine (merge into Runner) |
| `compaction` | keep (context compaction) |

## Proposed next-major surface

`Agent`, `Session`, `Run`, `Runner`, `Tool`, `Provider`, `Event`, `Policy`, `Store` (RunStore, MemoryStore). All new types live in `core/` or `state/`; integration types remain behind interfaces.

## Ownership/lifetime contract

See `OWNERSHIP.md`. Allocator rules: caller frees returned owned slices unless documented arena; functions returning arena-backed data take an arena param; no hidden global allocators.

## Error category contract

Errors are plain Zig error sets; no error objects are allocated. Convention:

- `error.Invalid*` — caller-supplied input failed validation (bad path, bad URL, bad run id).
- `error.*NotConnected` / `error.*NotAvailable` — a resource (MCP transport, HTTP client, HOME env) is missing or not initialized.
- `error.PrivateAddressBlocked` — SSRF guard rejected a URL host.
- Underlying OS/HTTP/JSON errors propagate unchanged (`error.FileNotFound`, `error.ConnectionRefused`, `error.InvalidConfig`, …).
- Tool executors return `common.Result` with a non-zero `exit_code` and a message in `stderr` instead of errors for model-visible failures; Zig errors are reserved for SDK-level faults.
