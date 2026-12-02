const std = @import("std");
const common = @import("common.zig");

fn validatePath(path: []const u8) !void {
    if (path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    if (std.fs.path.isAbsolute(path)) return error.InvalidPath;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, "..")) return error.InvalidPath;
        if (std.mem.indexOfScalar(u8, comp, '\\') != null) return error.InvalidPath;
    }
    // Also handle backslash separators on all platforms.
    var it2 = std.mem.splitScalar(u8, path, '\\');
    while (it2.next()) |comp| {
        if (std.mem.eql(u8, comp, "..")) return error.InvalidPath;
    }
}

/// Lexical validation alone cannot stop a symlink inside the working
/// directory from pointing outside it. Resolve the path's real location and
/// confirm it stays under the real cwd. When the final component does not
/// exist yet (typical for write paths), the deepest existing ancestor is
/// resolved instead, so a symlinked directory component cannot smuggle the
/// target outside. If nothing can be resolved, the lexical check above
/// remains the only gate.
fn validateSymlinkEscape(io: std.Io, path: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = dir.realPathFile(io, ".", &cwd_buf) catch return;
    // helper defined below via comptime? no, inline function not allowed; use a local fn via const
    const lastSeparator = struct {
        fn f(s: []const u8) ?usize {
            var i: ?usize = null;
            for (s, 0..) |c, idx| {
                if (c == '/' or c == '\\\\') i = idx;
            }
            return i;
        }
    }.f;
    var target_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target_len = blk: {
        if (dir.realPathFile(io, path, &target_buf)) |n| break :blk n else |_| {}
        // The path itself does not resolve. Walk up through its parent
        // components: the first one that exists is where the write/read
        // would land, and a symlink there is exactly the escape vector.
        var prefix = path;
        while (lastSeparator(prefix)) |slash| {
            prefix = prefix[0..slash];
            if (prefix.len == 0) break; // parent is cwd itself: trivially inside
            const n = dir.realPathFile(io, prefix, &target_buf) catch |err| switch (err) {
                error.FileNotFound => continue, // keep walking up
                else => return, // unsupported: lexical gate only
            };
            break :blk n;
        }
        return; // nothing resolvable to validate
    };
    // The resolved target must be the cwd itself or a descendant.
    if (target_len < cwd_len) return error.InvalidPath;
    if (!std.mem.eql(u8, cwd_buf[0..cwd_len], target_buf[0..cwd_len])) return error.InvalidPath;
    // Component-boundary check. A cwd of "/" (cwd_len == 1) is a boundary by
    // definition — every absolute path starts with '/' — so skip it there.
    if (cwd_len > 1 and target_len > cwd_len and target_buf[cwd_len] != '/') return error.InvalidPath;
}

pub fn readFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    try validatePath(path);
    try validateSymlinkEscape(io, path);
    const dir = std.Io.Dir.cwd();
    return std.Io.Dir.readFileAlloc(dir, io, path, allocator, std.Io.Limit.limited(10 * 1024 * 1024));
}

pub fn writeFile(io: std.Io, contents: []const u8, path: []const u8) !void {
    try validatePath(path);
    try validateSymlinkEscape(io, path);
    const dir = std.Io.Dir.cwd();
    try dir.writeFile(io, .{ .sub_path = path, .data = contents });
}

pub fn editFile(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8, old_string: []const u8, new_string: []const u8) !common.Result {
    try validatePath(file_path);
    try validateSymlinkEscape(io, file_path);
    if (old_string.len == 0) {
        // Literal stderr — owns_stderr must be false or deinit would free a
        // string literal.
        return common.Result.literal("", "old_string must not be empty", 1);
    }
    const dir = std.Io.Dir.cwd();
    const content = std.Io.Dir.readFileAlloc(dir, io, file_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        const err_msg = try std.fmt.allocPrint(allocator, "Error reading file '{s}': {}", .{ file_path, err });
        return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
    };
    defer allocator.free(content);

    const idx = std.mem.indexOf(u8, content, old_string) orelse {
        const err_msg = try std.fmt.allocPrint(allocator, "Could not find old_string in '{s}'", .{file_path});
        return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
    };
    // Refuse ambiguous edits: replacing only the first occurrence silently
    // corrupts files when old_string appears more than once.
    if (std.mem.indexOf(u8, content[idx + 1 ..], old_string) != null) {
        const err_msg = try std.fmt.allocPrint(allocator, "old_string appears multiple times in '{s}' — provide more surrounding context to make it unique", .{file_path});
        return common.Result{ .stdout = "", .stderr = err_msg, .exit_code = 1, .owns_stdout = false, .owns_stderr = true };
    }

    var result = try std.ArrayList(u8).initCapacity(allocator, content.len + new_string.len -| old_string.len);
    errdefer result.deinit(allocator);
    try result.appendSlice(allocator, content[0..idx]);
    try result.appendSlice(allocator, new_string);
    try result.appendSlice(allocator, content[idx + old_string.len ..]);

    try dir.writeFile(io, .{ .sub_path = file_path, .data = result.items });
    result.deinit(allocator);

    return common.Result.literal("File updated successfully", "", 0);
}

pub fn todoWrite(allocator: std.mem.Allocator, io: std.Io, todos: []const u8) !common.Result {
    _ = allocator;
    const dir = std.Io.Dir.cwd();
    try validateSymlinkEscape(io, "TODO.md");
    // Replace semantics: each call writes the full todo list. Appending would
    // duplicate stale entries every time the model updates its plan.
    try dir.writeFile(io, .{ .sub_path = "TODO.md", .data = todos });
    return common.Result.literal("TODO.md updated", "", 0);
}

pub fn plan(allocator: std.mem.Allocator, io: std.Io, plan_text: []const u8) !common.Result {
    const content = try std.fmt.allocPrint(allocator, "# Plan\n\n{s}\n", .{plan_text});
    const dir = std.Io.Dir.cwd();
    try validateSymlinkEscape(io, "PLAN.md");
    dir.writeFile(io, .{ .sub_path = "PLAN.md", .data = content }) catch |err| {
        const err_msg = try std.fmt.allocPrint(allocator, "Failed to write PLAN.md: {}", .{err});
        return common.Result{ .stdout = content, .stderr = err_msg, .exit_code = 1, .owns_stdout = true, .owns_stderr = true };
    };
    return common.Result{ .stdout = content, .stderr = "", .exit_code = 0, .owns_stdout = true, .owns_stderr = false };
}
