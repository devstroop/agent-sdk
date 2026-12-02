const std = @import("std");
const common = @import("common.zig");

pub fn question(allocator: std.mem.Allocator, _: std.Io, prompt: []const u8, stdin_content: []const u8) !common.Result {
    const out = try std.fmt.allocPrint(allocator, "Q: {s}\nA: {s}", .{ prompt, stdin_content });
    return common.Result{ .stdout = out, .stderr = "", .exit_code = 0, .owns_stderr = false };
}
