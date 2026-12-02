const std = @import("std");
const common = @import("common.zig");

pub fn globSearch(allocator: std.mem.Allocator, io: std.Io, pattern: []const u8, search_path: []const u8) !common.Result {
    const qpath = try common.shellQuote(allocator, search_path);
    defer allocator.free(qpath);
    const qpattern = try common.shellQuote(allocator, pattern);
    defer allocator.free(qpattern);
    // stderr is captured (not discarded) so failures like an unreadable
    // search path are surfaced to the model instead of silently returning
    // nothing. `head -100` only caps stdout size.
    const arg = try std.fmt.allocPrint(allocator, "find {s} -name {s} | head -100", .{ qpath, qpattern });
    defer allocator.free(arg);
    return common.hostBash(allocator, io, arg);
}

pub fn grepSearch(allocator: std.mem.Allocator, io: std.Io, pattern: []const u8, search_path: []const u8, include: []const u8) !common.Result {
    const qpattern = try common.shellQuote(allocator, pattern);
    defer allocator.free(qpattern);
    const qpath = try common.shellQuote(allocator, search_path);
    defer allocator.free(qpath);
    // `--include` is a find(1)/grep(1) flag, not a ripgrep flag; ripgrep uses
    // `-g/--glob`. Using `--include` made ripgrep fail with an unknown-flag
    // error, which `2>/dev/null` then hid — searches silently returned
    // nothing. stderr is now captured so such failures are visible.
    const arg = if (include.len > 0) blk: {
        const qinclude = try common.shellQuote(allocator, include);
        defer allocator.free(qinclude);
        break :blk try std.fmt.allocPrint(allocator, "rg --json -n -e {s} -g {s} -- {s} | head -200", .{ qpattern, qinclude, qpath });
    } else try std.fmt.allocPrint(allocator, "rg --json -n -e {s} -- {s} | head -200", .{ qpattern, qpath });
    defer allocator.free(arg);
    return common.hostBash(allocator, io, arg);
}
