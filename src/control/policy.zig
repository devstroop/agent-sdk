//! Policy pipeline primitives.

const std = @import("std");
const permission = @import("permission.zig");
const budget = @import("budget.zig");

pub const PolicyDecision = enum {
    allow,
    deny,
    ask,
};

pub fn fromPermission(action: permission.Action) PolicyDecision {
    return switch (action) {
        .allow => .allow,
        .deny => .deny,
        .ask => .ask,
    };
}

/// Delegate to `Budget.allows` so budget semantics live in one place.
pub fn budgetAllows(remaining: ?u64, estimated_cost: u64) bool {
    const b = budget.Budget{ .max_tokens = remaining, .used_tokens = 0 };
    return b.allows(estimated_cost);
}
