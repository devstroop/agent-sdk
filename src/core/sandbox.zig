const std = @import("std");

/// Frontend-provided execution boundary. The SDK never executes on the host by
/// default; a frontend supplies an implementation of this interface.
pub const ExecutionEnvironment = struct {
    context: *anyopaque,
    exec: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, command: []const u8) anyerror![]const u8,
    /// Optional cleanup callback for resources owned by the environment.
    deinit_fn: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator) void = null,

    /// Run `command` inside the sandbox boundary.
    ///
    /// Ownership contract: on success the implementation returns a freshly
    /// allocated (with `allocator`) buffer containing the command's combined
    /// output; the CALLER owns it and must free it with `allocator`. On error
    /// the implementation retains ownership of any partial output. The
    /// implementation must not free or retain the returned slice itself.
    pub fn execute(self: ExecutionEnvironment, allocator: std.mem.Allocator, command: []const u8) ![]const u8 {
        return self.exec(self.context, allocator, command);
    }

    pub fn deinit(self: ExecutionEnvironment, allocator: std.mem.Allocator) void {
        if (self.deinit_fn) |f| f(self.context, allocator);
    }
};
