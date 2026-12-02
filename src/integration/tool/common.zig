const std = @import("std");
const sandbox = @import("../../core/sandbox.zig");

pub const Result = struct {
    stdout: []const u8,
    stderr: []const u8,
    exit_code: u32,
    owns_stdout: bool = true,
    owns_stderr: bool = true,

    pub fn literal(stdout_text: []const u8, stderr_text: []const u8, code: u32) Result {
        return .{ .stdout = stdout_text, .stderr = stderr_text, .exit_code = code, .owns_stdout = false, .owns_stderr = false };
    }

    pub fn deinit(self: *const Result, allocator: std.mem.Allocator) void {
        if (self.owns_stdout) allocator.free(self.stdout);
        if (self.owns_stderr) allocator.free(self.stderr);
    }
};

pub fn shellQuote(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidArgument;
    var buf = try std.ArrayList(u8).initCapacity(allocator, s.len + 2);
    defer buf.deinit(allocator);
    try buf.append(allocator, '\'');
    for (s) |c| {
        if (c == '\'') {
            try buf.appendSlice(allocator, "'\\''");
        } else {
            try buf.append(allocator, c);
        }
    }
    try buf.append(allocator, '\'');
    return buf.toOwnedSlice(allocator);
}

pub fn hostBash(allocator: std.mem.Allocator, io: std.Io, command: []const u8) !Result {
    const res = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "bash", "-c", command },
        .stdout_limit = std.Io.Limit.limited(64 * 1024),
        .stderr_limit = std.Io.Limit.limited(64 * 1024),
    });
    const exit_code: u32 = switch (res.term) {
        .exited => |code| code,
        // SIG payloads are `std.posix.SIG` enums; 128+n is the shell convention.
        .signal => |sig| 128 + @as(u32, @backingInt(sig)),
        .stopped => 1,
        .unknown => 1,
    };
    return Result{
        .stdout = res.stdout,
        .stderr = res.stderr,
        .exit_code = exit_code,
    };
}

pub fn bashSandboxed(env: sandbox.ExecutionEnvironment, allocator: std.mem.Allocator, io: std.Io, command: []const u8) !Result {
    _ = io;
    const out = try env.execute(allocator, command);
    // The sandbox interface returns only combined output; surface it as
    // stdout with a zero exit code. A non-empty result is still delivered to
    // the model verbatim, so failures visible in the output are not lost.
    return Result{ .stdout = out, .stderr = "", .exit_code = 0, .owns_stderr = false };
}

pub fn bash(allocator: std.mem.Allocator, io: std.Io, command: []const u8) !Result {
    _ = allocator;
    _ = io;
    _ = command;
    return error.HostExecutionDisabled;
}
