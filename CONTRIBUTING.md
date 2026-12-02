# Contributing to agent-sdk

Thanks for your interest. This document is long on purpose — read it before opening an issue or pull request.

## What this repo is

agent-sdk is a Zig library that provides the core agent runtime: LLM provider integration, multi-turn tool loop, permission engine, MCP client, session management, and built-in tool executors. It is the engine behind [agent-cli](https://github.com/devstroop/agent-cli) and is designed to be imported as a Zig module by any frontend.

## What this repo is not

- **Not a standalone application.** You can't run agent-sdk directly. It's a library — use agent-cli or build your own frontend.
- **Not a general-purpose AI framework.** It implements a specific tool-calling protocol and agent architecture. We don't accept patches that add fundamentally new architectural patterns without prior discussion.
- **Not a polyglot library.** This is Zig-only. Bindings for other languages are out of scope for this repo (build them in your own).

## Reporting issues

Issues without the information below get closed with a label, not a discussion.

**Required for every bug report:**

1. **Zig version** (`zig version`)
2. **Target platform** (e.g. macOS 14 arm64, Linux x86_64)
3. **Build command** you used (`zig build`, `zig build test`)
4. **Import context** — are you using this via agent-cli or directly? If directly, minimal reproduction.
5. **What you expected vs. what happened**
6. **If LLM-related:** provider, model, and error messages (sanitize API keys)

**Bug reports that won't be triaged:**

- "Doesn't work" with no reproduction
- "Crashes" with no stack trace or steps
- Issues that are actually agent-cli bugs filed here (check the module first)
- Feature requests filed as bugs

**Feature requests** are welcome as `enhancement` issues. Please open a discussion first — don't write a 500-line PR before a conversation. The SDK API surface is deliberately small; new public exports need strong justification.

## API stability

The SDK is pre-1.0. The public API (`lib.zig` exports, types in `types.zig`, function signatures in all modules) may change without notice. Breaking changes will be noted in commit messages but not in a formal changelog until 1.0.

When contributing new public APIs, keep the module surface small and composable. Prefer returning error unions over panicking. All new public functions must have doc comments.

## Security

**Do not file security issues on the public tracker.**

Email security issues to the maintainer directly:

- **Email:** `info@devstroop.com`
- **Subject prefix:** `[SECURITY] agent-sdk`
- **Include:** affected module(s), version, platform, reproduction, suggested fix if you have one

Expected response: acknowledgement within 7 days, fix or "won't fix with rationale" within 30 days for high-severity. No bug bounty is offered.

Public disclosure: 90 days from initial report, or upon release of a fix, whichever is earlier.

## Pull requests

**Talk first, code second.** Open an issue describing the change before writing more than ~50 lines of code. PRs without a prior discussion are reviewed last and may be closed.

**What we accept:**

- Bug fixes with a reproduction case
- Platform support fixes (Linux, macOS, Windows)
- New tests for existing untested code paths
- Documentation improvements (README, doc comments, CONTRIBUTING)
- Protocol-correctness fixes against real LLM API behaviour
- New MCP transport support (if the spec supports it)

**What we don't accept without prior agreement:**

- Refactors for the sake of refactoring
- New abstractions ("I added a `ToolExecutor` interface")
- Style-only changes
- Adding dependencies (Zig stdlib is the stack — no external packages)
- New tool executors that duplicate existing capabilities
- Adding new LLM providers beyond what agent-cli already supports

**PR requirements:**

- `zig build` passes locally
- `zig fmt --check src/` passes locally
- `zig build test` passes locally
- New code follows existing error-handling patterns (return errors, not `unreachable`)
- No `unreachable` or panic-style crashes on invalid input — return errors
- New public functions have doc comments
- Commits are signed (`git commit -S`) if possible
- No AI-generated commit messages or PR descriptions
- Module re-exports go through `lib.zig` — don't import sibling modules directly across the library boundary
