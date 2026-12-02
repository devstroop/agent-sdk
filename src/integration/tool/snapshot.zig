const std = @import("std");
const common = @import("common.zig");

pub fn snapshot(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !common.Result {
    const cmd = if (path.len > 0) blk: {
        const qpath = try common.shellQuote(allocator, path);
        defer allocator.free(qpath);
        break :blk try std.fmt.allocPrint(allocator, "cd {s} && git diff --no-color 2>/dev/null || echo '(no git diff available)'", .{qpath});
    } else try std.fmt.allocPrint(allocator, "git diff --no-color 2>/dev/null || echo '(no git diff available)'", .{});
    defer allocator.free(cmd);
    return common.hostBash(allocator, io, cmd);
}
