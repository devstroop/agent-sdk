# Security Model

## Threat model (computer-capable agent)

- Host `bash` execution (today runs on host — gap).
- Path traversal / symlink escape in filesystem tools.
- Secret exposure in tool output or logs.
- Prompt injection via untrusted tool output / web content.
- Untrusted MCP servers.

## Sandbox boundary requirements

All tool execution behind `ExecutionEnvironment`. Default SDK path must not execute on host. Frontend selects technology (containers, VMs, etc.). SDK defines interface only.

## Permission model

Deny-by-default for destructive ops. Actions: allow once / session / always / deny. Rules are data (glob patterns), evaluated by policy pipeline. Interactive approval suspends Run.

## Guardrail categories

Input, tool-input, tool-output, final-output, handoff. Results: allow / modify / block.

## Recovery semantics for outcome_unknown

Operations in-flight during crash/suspension are marked `outcome_unknown`; recovery reconciles via idempotency keys or re-execution policy. Never silently assume success.

## SDK guarantees vs frontend

SDK guarantees: policy evaluation, event emission, checkpointing, no host exec by default (target). Frontend must: provide sandbox, render approvals, manage secrets, enforce network policy.
---
