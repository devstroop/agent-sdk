//! Approval suspension/resumption helpers.

const std = @import("std");
const core_run = @import("../core/run.zig");

pub const ApprovalRequest = struct {
    run_id: []const u8,
    tool_name: []const u8,
    target: []const u8,
    owns_strings: bool = false,

    pub fn deinit(self: *ApprovalRequest, allocator: std.mem.Allocator) void {
        if (self.owns_strings) {
            allocator.free(self.run_id);
            allocator.free(self.tool_name);
            allocator.free(self.target);
        }
    }
};

pub fn suspendRun(run: *core_run.Run) !void {
    try run.transition(.suspended_approval);
}

pub fn resumeRun(run: *core_run.Run) !void {
    try run.transition(.running);
}
