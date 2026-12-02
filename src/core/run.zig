//! core/run.zig — Run and RunState primitives.
//!
//! A Run is a single durable execution instance. RunStatus tracks its lifecycle;
//! RunState is a snapshot suitable for checkpointing.

const std = @import("std");

/// Lifecycle status of a Run.
pub const RunStatus = enum {
    created,
    running,
    suspended_approval,
    checkpointing,
    completed,
    failed,
    cancelled,

    pub fn isTerminal(self: RunStatus) bool {
        return switch (self) {
            .completed, .failed, .cancelled => true,
            else => false,
        };
    }
};

/// A snapshot of a Run's state (checkpoint-friendly, no arena refs).
pub const RunState = struct {
    run_id: []const u8,
    session_id: ?[]const u8 = null,
    agent_name: []const u8,
    agent_revision: u64 = 0,
    status: RunStatus = .created,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    event_seq: u64 = 0,

    pub fn deinit(self: *RunState, allocator: std.mem.Allocator) void {
        allocator.free(self.run_id);
        if (self.session_id) |s| allocator.free(s);
        allocator.free(self.agent_name);
    }
};

/// A Run instance.
pub const Run = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    session_id: ?[]const u8 = null,
    agent_name: []const u8,
    agent_revision: u64 = 0,
    status: RunStatus = .created,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    event_seq: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, id: []const u8, agent_name: []const u8) !Run {
        const id_copy = try allocator.dupe(u8, id);
        errdefer allocator.free(id_copy);
        const name_copy = try allocator.dupe(u8, agent_name);
        return Run{
            .allocator = allocator,
            .id = id_copy,
            .agent_name = name_copy,
        };
    }

    pub fn initWithAgent(allocator: std.mem.Allocator, id: []const u8, agent: anytype) !Run {
        var run = try Run.init(allocator, id, agent.name);
        run.agent_revision = agent.revision;
        return run;
    }

    pub fn deinit(self: *Run) void {
        self.allocator.free(self.id);
        if (self.session_id) |s| self.allocator.free(s);
        self.allocator.free(self.agent_name);
    }

    /// Transition to a new status if allowed.
    pub fn transition(self: *Run, next: RunStatus) !void {
        // Terminal states cannot transition.
        if (self.status.isTerminal()) return error.InvalidTransition;
        // Basic allowed transitions
        const ok = switch (self.status) {
            .created => next == .running or next == .cancelled,
            .running => next == .suspended_approval or next == .checkpointing or next == .completed or next == .failed or next == .cancelled,
            .suspended_approval => next == .running or next == .cancelled or next == .failed,
            .checkpointing => next == .running or next == .failed,
            else => false,
        };
        if (!ok) return error.InvalidTransition;
        self.status = next;
    }

    pub fn snapshot(self: *const Run) !RunState {
        const run_id = try self.allocator.dupe(u8, self.id);
        errdefer self.allocator.free(run_id);
        const session_id = if (self.session_id) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (session_id) |s| self.allocator.free(s);
        const agent_name = try self.allocator.dupe(u8, self.agent_name);
        errdefer self.allocator.free(agent_name);
        return RunState{
            .run_id = run_id,
            .session_id = session_id,
            .agent_name = agent_name,
            .agent_revision = self.agent_revision,
            .status = self.status,
            .event_seq = self.event_seq,
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
        };
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

test "RunStatus.isTerminal" {
    const testing = std.testing;
    try testing.expect(RunStatus.completed.isTerminal());
    try testing.expect(!RunStatus.running.isTerminal());
}

test "Run init/deinit" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var run = try Run.init(allocator, "run-1", "build");
    defer run.deinit();
    try testing.expectEqualStrings("run-1", run.id);
    try testing.expectEqual(RunStatus.created, run.status);
}

test "Run transition valid" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var run = try Run.init(allocator, "run-2", "build");
    defer run.deinit();
    try run.transition(.running);
    try run.transition(.completed);
    try testing.expect(run.status.isTerminal());
}

test "Run transition invalid" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var run = try Run.init(allocator, "run-3", "build");
    defer run.deinit();
    // cannot go created -> completed directly
    const res = run.transition(.completed);
    try testing.expectError(error.InvalidTransition, res);
}

test "Run snapshot round-trip" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var run = try Run.init(allocator, "run-4", "build");
    defer run.deinit();
    try run.transition(.running);
    var snap = try run.snapshot();
    defer snap.deinit(allocator);
    try testing.expectEqualStrings("run-4", snap.run_id);
    try testing.expectEqual(RunStatus.running, snap.status);
}
