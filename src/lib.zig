//! agent-sdk — Core agent library for building AI-powered tools.
//!
//! This library provides the complete agent runtime: types, configuration,
//! HTTP client, SSE streaming, tool execution, permissions, LLM provider
//! integration, session management, agent system prompts, MCP multi-transport
//! client, the multi-turn processor loop, and session JSON persistence.
//!
//! Designed to be imported by agent-cli and any other frontend that needs
//! agentic AI capabilities.
//!
//! ## Quick Start
//! ```zig
//! const sdk = @import("agent-sdk");
//! var session = try sdk.session.Session.init(allocator, model, agent);
//! ```
//!
//! ## Modules
//! - `types`: Shared data types (Message, ToolCall, ToolDef, ChatRequest, etc.)
//! - `config`: JSONC config parser, provider config, API key resolution
//! - `client`: Low-level HTTP client for LLM provider communication
//! - `sse`: Server-Sent Events protocol parser
//! - `llm`: High-level chat completions client with SSE streaming
//! - `session`: In-memory session state, message management
//! - `session_json`: Session JSON serialization/deserialization
//! - `agent`: Built-in agent definitions and system prompts
//! - `tool`: 14 built-in tool executors (bash, read, write, glob, grep, etc.)
//! - `permission`: Glob-based permission rule engine (allow/ask/deny)
//! - `policy`: Policy pipeline primitives (permission→decision, budget gate)
//! - `guardrail`: Guardrail stage/result/decision types
//! - `approval`: Approval flow types for interactive permission prompts
//! - `budget`: Token budget tracking and allowance checks
//! - `mcp`: MCP client with HTTP/stdio/SSE transport support
//! - `processor`: Multi-turn agent loop with tool dispatch, compaction, permissions
//! - `a2a`: Sub-agent orchestration — spawn sub-agents with full tool loops
//! - `run`: Run state machine (status transitions, snapshots)
//! - `event`: Run event envelopes and kinds
//! - `sandbox`: Frontend-supplied execution boundary interface
//! - `run_store`: Run persistence (in-memory + file checkpoints)
//! - `checkpoint`: Run checkpoint serialization
//! - `model_loop`: Turn loop orchestration within Run/event-sink context
//! - `tool_dispatch`: Tool name → executor dispatch, skill auto-load
//! - `tool_registry`: Tool definition registry and filtering
//! - `compaction`: Context compaction (LLM summary + truncation fallback)

pub const types = @import("types.zig");
pub const sse = @import("sse.zig");
pub const client = @import("client.zig");
pub const config = @import("config.zig");
pub const tool = @import("tool.zig");
pub const permission = @import("control/permission.zig");
pub const policy = @import("control/policy.zig");
pub const guardrail = @import("control/guardrail.zig");
pub const approval = @import("control/approval.zig");
pub const budget = @import("control/budget.zig");
pub const llm = @import("llm.zig");
pub const session = @import("session.zig");
pub const agent = @import("state/agent.zig");
pub const mcp = @import("mcp.zig");
pub const processor = @import("processor.zig");
pub const session_json = @import("session_json.zig");
pub const a2a = @import("a2a.zig");
pub const run = @import("core/run.zig");
pub const event = @import("core/event.zig");
pub const sandbox = @import("core/sandbox.zig");
pub const run_store = @import("state/run_store.zig");
pub const checkpoint = @import("state/checkpoint.zig");
pub const model_loop = @import("runtime/model_loop.zig");
pub const tool_dispatch = @import("runtime/tool_dispatch.zig");
pub const tool_registry = @import("runtime/tool_registry.zig");
pub const compaction = @import("runtime/compaction.zig");

test {
    // Pull in every public module so its `test` blocks are compiled and run.
    @import("std").testing.refAllDecls(@This());
}
