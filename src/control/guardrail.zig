//! Guardrail result types.

const std = @import("std");

pub const GuardrailStage = enum {
    input,
    tool_input,
    tool_output,
    final_output,
    handoff,
};

pub const GuardrailResult = enum {
    allow,
    modify,
    block,
};

pub const GuardrailDecision = struct {
    stage: GuardrailStage,
    result: GuardrailResult = .allow,
    reason: ?[]const u8 = null,
    /// Replacement payload when `result == .modify`. For `input`/`final_output`
    /// stages this is the modified text; for `tool_input`/`tool_output` it is
    /// the modified arguments/result. Borrowed by the decision — the caller
    /// must keep it alive for as long as the decision is used.
    modified_payload: ?[]const u8 = null,
};
