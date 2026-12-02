const std = @import("std");
const common = @import("common.zig");

pub fn skill(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !common.Result {
    if (name.len == 0) return error.InvalidSkillName;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return error.InvalidSkillName;
    }
    if (std.mem.indexOf(u8, name, "..") != null) return error.InvalidSkillName;
    const home = std.c.getenv("HOME") orelse return common.Result.literal("", "No HOME", 1);
    const home_span = std.mem.span(home);
    const paths = [_]struct { fmt: []const u8, home: bool }{
        .{ .fmt = "{s}/.config/agent/skills/{s}.md", .home = true },
        .{ .fmt = "{s}/.config/agent/skills/{s}.json", .home = true },
        .{ .fmt = ".agent/skills/{s}.md", .home = false },
        .{ .fmt = ".agent/skills/{s}.json", .home = false },
    };
    for (paths) |entry| {
        const p = if (entry.home)
            try std.fmt.allocPrint(allocator, entry.fmt, .{ home_span, name })
        else
            try std.fmt.allocPrint(allocator, entry.fmt, .{name});
        defer allocator.free(p);
        const content = std.Io.Dir.cwd().readFileAlloc(io, p, allocator, std.Io.Limit.limited(65536)) catch continue;
        return common.Result{ .stdout = content, .stderr = "", .exit_code = 0, .owns_stderr = false };
    }
    const err = try std.fmt.allocPrint(allocator, "Skill '{s}' not found", .{name});
    return common.Result{ .stdout = "", .stderr = err, .exit_code = 1, .owns_stdout = false };
}

pub fn skillList(allocator: std.mem.Allocator, io: std.Io) !common.Result {
    const home = std.c.getenv("HOME") orelse return common.Result.literal("", "No HOME", 1);
    const home_span = std.mem.span(home);

    var buf = try std.ArrayList(u8).initCapacity(allocator, 4096);
    errdefer buf.deinit(allocator);

    // Track how many paths were successfully allocated so the cleanup defer
    // frees exactly what exists: an errdefer here would double-free once the
    // defer below is registered (both run on error returns).
    var paths_buf: [2][]const u8 = undefined;
    var path_count: usize = 0;
    defer for (paths_buf[0..path_count]) |p| allocator.free(p);
    paths_buf[0] = try std.fmt.allocPrint(allocator, "{s}/.config/agent/skills", .{home_span});
    path_count = 1;
    paths_buf[1] = try std.fmt.allocPrint(allocator, ".agent/skills", .{});
    path_count = 2;
    const paths = paths_buf[0..2];

    for (paths) |path| {
        const qpath = try common.shellQuote(allocator, path);
        defer allocator.free(qpath);
        const cmd = try std.fmt.allocPrint(allocator, "ls -1 {s}/*.md 2>/dev/null", .{qpath});
        defer allocator.free(cmd);
        const ls_result = common.hostBash(allocator, io, cmd) catch continue;
        defer ls_result.deinit(allocator);

        const trimmed_out = std.mem.trim(u8, ls_result.stdout, " \t\r\n");
        if (trimmed_out.len == 0) continue;

        var lines = std.mem.splitScalar(u8, trimmed_out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const stem = std.fs.path.stem(line);
            const content = std.Io.Dir.cwd().readFileAlloc(io, line, allocator, std.Io.Limit.limited(256)) catch continue;
            defer allocator.free(content);
            var desc: []const u8 = "(no description)";
            var content_lines = std.mem.splitScalar(u8, content, '\n');
            while (content_lines.next()) |cl| {
                var start: usize = 0;
                while (start < cl.len and (cl[start] == ' ' or cl[start] == '\t')) : (start += 1) {}
                if (start + 1 < cl.len and cl[start] == '#' and cl[start + 1] == ' ') {
                    desc = cl[start + 2 ..];
                    break;
                }
            }
            const line_str = try std.fmt.allocPrint(allocator, "- {s}: {s}\n", .{ stem, desc });
            try buf.appendSlice(allocator, line_str);
            allocator.free(line_str);
        }
    }

    const out = try buf.toOwnedSlice(allocator);
    return common.Result{ .stdout = out, .stderr = "", .exit_code = 0, .owns_stderr = false };
}
