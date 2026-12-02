const common = @import("integration/tool/common.zig");
const file = @import("integration/tool/file.zig");
const search = @import("integration/tool/search.zig");
const web = @import("integration/tool/web.zig");
const skill_mod = @import("integration/tool/skill.zig");
const snapshot_mod = @import("integration/tool/snapshot.zig");
const question_mod = @import("integration/tool/question.zig");

pub const Result = common.Result;

pub const bash = common.bash;
pub const hostBash = common.hostBash;
pub const bashSandboxed = common.bashSandboxed;
pub const shellQuote = common.shellQuote;

pub const readFile = file.readFile;
pub const writeFile = file.writeFile;
pub const editFile = file.editFile;
pub const todoWrite = file.todoWrite;
pub const plan = file.plan;

pub const globSearch = search.globSearch;
pub const grepSearch = search.grepSearch;

pub const webFetch = web.webFetch;
pub const webSearch = web.webSearch;

pub const skill = skill_mod.skill;
pub const skillList = skill_mod.skillList;

pub const snapshot = snapshot_mod.snapshot;

pub const question = question_mod.question;

test "Result.literal does not crash on deinit" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    var r = Result.literal("hello", "", 0);
    r.deinit(allocator);
    try testing.expectEqual(r.exit_code, 0);
    try testing.expectEqualStrings(r.stdout, "hello");
}

test "Result.literal with non-empty stderr" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    var r = Result.literal("", "error message", 1);
    r.deinit(allocator);
    try testing.expectEqual(r.exit_code, 1);
    try testing.expectEqualStrings(r.stderr, "error message");
}

test "Result default owns strings and frees on deinit" {
    const testing = @import("std").testing;
    const allocator = testing.allocator;

    var r = Result{
        .stdout = try allocator.dupe(u8, "allocated output"),
        .stderr = try allocator.dupe(u8, "allocated error"),
        .exit_code = 0,
    };
    r.deinit(allocator);
}
