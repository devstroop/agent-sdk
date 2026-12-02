const std = @import("std");

/// Action to take for a permission request.
pub const Action = enum {
    allow,
    deny,
    ask,
};

/// A permission rule.
pub const Rule = struct {
    permission: []const u8,
    pattern: []const u8,
    action: Action,
    owns_strings: bool = false,

    pub fn deinit(self: *Rule, allocator: std.mem.Allocator) void {
        if (self.owns_strings) {
            allocator.free(self.permission);
            allocator.free(self.pattern);
        }
    }

    /// Check if this rule matches a given permission+pattern.
    /// Path-like candidates are compared against a lexically normalized copy
    /// (resolved on the stack) so `..`/`.` segments cannot smuggle a match
    /// outside the intended prefix. Candidates that traverse above their root
    /// are rejected outright — they never match ANY rule, so a broad `*`
    /// allow cannot override a specific deny for a traversal input.
    pub fn matches(self: *const Rule, perm: []const u8, pattern: []const u8) bool {
        if (std.mem.indexOfScalar(u8, pattern, '/') != null) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const norm = normalizePathBuf(&buf, pattern) orelse return false;
            if (!globMatch(self.pattern, norm) and !self.matchesDirPrefix(norm)) return false;
        } else {
            // Run normalization for every candidate, including slash-less ones
            // such as "..", so traversal inputs are rejected consistently.
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (normalizePathBuf(&buf, pattern)) |norm| {
                if (!globMatch(self.pattern, norm) and !self.matchesDirPrefix(norm)) return false;
            } else {
                return false;
            }
        }
        if (std.mem.eql(u8, self.permission, "*")) return true;
        return std.mem.eql(u8, self.permission, perm);
    }

    /// Whether this rule's pattern should also match the directory itself
    /// (not just its contents). A `dir/*` glob conventionally covers
    /// everything under `dir`; a candidate that normalizes to exactly `dir`
    /// (e.g. `/data/sub/..`) is still inside the intended prefix, so the
    /// rule should match it too.
    fn matchesDirPrefix(self: *const Rule, norm: []const u8) bool {
        // Pattern must end with "/*" (or "*/"-suffixed variants) and the
        // normalized candidate must equal the directory prefix.
        if (self.pattern.len < 2) return false;
        if (!std.mem.endsWith(u8, self.pattern, "/*")) return false;
        const dir_prefix = self.pattern[0 .. self.pattern.len - 2];
        return std.mem.eql(u8, dir_prefix, norm);
    }
};

/// Glob matching (* matches any sequence, ? matches a single char).
fn globMatch(pattern: []const u8, input: []const u8) bool {
    var pi: usize = 0;
    var ii: usize = 0;
    var star_pi: ?usize = null;
    var star_ii: usize = 0;
    while (ii < input.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == input[ii])) {
            pi += 1;
            ii += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ii = ii;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ii += 1;
            ii = star_ii;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}

/// Lexically normalize a path into `buf`: resolve '.' and '..' segments while
/// preserving absoluteness. Returns null when a '..' segment escapes the root
/// (a likely traversal attempt) or the result does not fit in `buf`.
fn normalizePathBuf(buf: []u8, path: []const u8) ?[]const u8 {
    const absolute = path.len > 0 and path[0] == '/';
    const base: usize = if (absolute) 1 else 0;
    var out_len: usize = 0;
    var top_start: usize = base;
    if (absolute) {
        if (buf.len < 1) return null;
        buf[0] = '/';
        out_len = 1;
    }
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            // Nothing to pop → the path climbs above its root. Reject.
            if (out_len == base) return null;
            out_len = if (top_start > base) top_start - 1 else base;
            // The new top segment starts right after the remaining separator;
            // when none remains (a single top-level segment is left, e.g.
            // "/data" after popping "/data/sub/.."), it starts at `base`.
            // Only the `out_len == base` check above signals traversal.
            top_start = if (std.mem.lastIndexOfScalar(u8, buf[base..out_len], '/')) |idx|
                idx + base + 1
            else
                base;
            continue;
        }
        if (out_len > base) {
            if (out_len + 1 > buf.len) return null;
            buf[out_len] = '/';
            out_len += 1;
        }
        if (out_len + seg.len > buf.len) return null;
        top_start = out_len;
        @memcpy(buf[out_len..][0..seg.len], seg);
        out_len += seg.len;
    }
    return buf[0..out_len];
}

/// Permission manager.
pub const Manager = struct {
    allocator: std.mem.Allocator,
    rules: std.ArrayListUnmanaged(Rule) = .empty,
    /// Action taken when no rule matches. `.ask` keeps interactive approval
    /// reachable; set to `.deny` for non-interactive contexts.
    default_action: Action = .ask,

    pub fn init(allocator: std.mem.Allocator) Manager {
        return Manager{ .allocator = allocator };
    }

    pub fn deinit(self: *Manager) void {
        for (self.rules.items) |*r| r.deinit(self.allocator);
        self.rules.deinit(self.allocator);
    }

    pub fn addRule(self: *Manager, rule: Rule) !void {
        const permission = try self.allocator.dupe(u8, rule.permission);
        errdefer self.allocator.free(permission);
        const pattern = try self.allocator.dupe(u8, rule.pattern);
        errdefer self.allocator.free(pattern);
        try self.rules.append(self.allocator, .{
            .permission = permission,
            .pattern = pattern,
            .action = rule.action,
            .owns_strings = true,
        });
    }

    /// Evaluate a permission request. Returns the action to take.
    ///
    /// Resolution is specificity-aware: among all matching rules, the most
    /// specific one wins (longest pattern, tie-broken by recency — later rules
    /// added with identical specificity override earlier ones). A broad rule
    /// appended after a narrow deny therefore does NOT silently override it.
    /// Unmatched requests fall back to `default_action` (`.ask` by default, so
    /// the interactive approval prompt is reachable; callers running
    /// non-interactively can set it to `.deny`).
    pub fn evaluate(self: *const Manager, permission: []const u8, pattern: []const u8) Action {
        // A candidate that lexically climbs above its root (e.g. `/../etc/passwd`)
        // matches no rule — but it must NOT fall through to `default_action`:
        // POSIX clamps leading '..' at the root, so downstream file APIs would
        // open the real target. Hard-deny instead of asking/allowing.
        // Run normalization for every candidate, including slash-less ones
        // such as "..", so traversal inputs are hard-denied consistently.
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (normalizePathBuf(&buf, pattern) == null) return .deny;
        var best: ?usize = null;
        for (self.rules.items, 0..) |*rule, i| {
            if (!rule.matches(permission, pattern)) continue;
            if (best) |b| {
                // More specific (longer pattern) wins; equal specificity →
                // later rule wins (recency tie-break).
                if (rule.pattern.len >= self.rules.items[b].pattern.len) best = i;
            } else {
                best = i;
            }
        }
        const winner = best orelse return self.default_action;
        return self.rules.items[winner].action;
    }
};

test "globMatch basic" {
    const testing = @import("std").testing;
    try testing.expect(globMatch("*", "anything"));
    try testing.expect(globMatch("*.zig", "main.zig"));
    try testing.expect(!globMatch("*.zig", "main.ts"));
    try testing.expect(globMatch("foo*", "foobar"));
    try testing.expect(globMatch("*bar", "foobar"));
    try testing.expect(globMatch("exact", "exact"));
    try testing.expect(!globMatch("exact", "not-exact"));
}

test "globMatch prefix suffix" {
    const testing = @import("std").testing;
    try testing.expect(globMatch("/tmp/*", "/tmp/foo.txt"));
    try testing.expect(!globMatch("/tmp/*", "/var/foo.txt"));
}

test "Rule matches" {
    const testing = @import("std").testing;
    var rule = Rule{ .permission = "bash", .pattern = "*", .action = .allow };
    try testing.expect(rule.matches("bash", "echo hi"));
    try testing.expect(!rule.matches("read", "echo hi"));
}

test "Manager evaluate" {
    const testing = @import("std").testing;
    var man = Manager.init(testing.allocator);
    defer man.deinit();
    try man.addRule(.{ .permission = "bash", .pattern = "*", .action = .allow });
    try man.addRule(.{ .permission = "read", .pattern = "/tmp/*", .action = .deny });
    try testing.expectEqual(man.evaluate("bash", "echo hi"), .allow);
    try testing.expectEqual(man.evaluate("read", "/tmp/secret.txt"), .deny);
    // "read" on a path outside the deny rule matches no rule → default (.ask).
    try testing.expectEqual(man.evaluate("read", "/etc/passwd"), .ask);
    // Unmatched permission falls back to default_action (.ask by default).
    try testing.expectEqual(man.evaluate("write", "/tmp/test"), .ask);
}

test "Manager: addRule then evaluate with same permission" {
    const testing = @import("std").testing;
    var man = Manager.init(testing.allocator);
    defer man.deinit();

    try man.addRule(.{ .permission = "bash", .pattern = "*", .action = .allow });
    try testing.expectEqual(man.evaluate("bash", "echo hello"), .allow);
}

test "Manager: addRule then evaluate with different permission" {
    const testing = @import("std").testing;
    var man = Manager.init(testing.allocator);
    defer man.deinit();

    try man.addRule(.{ .permission = "bash", .pattern = "*", .action = .allow });
    // Unmatched permission falls back to default_action (.ask by default).
    try testing.expectEqual(man.evaluate("read", "/tmp/test.txt"), .ask);
}

test "Manager: specific deny overrides later broad allow" {
    const testing = @import("std").testing;
    var man = Manager.init(testing.allocator);
    defer man.deinit();

    try man.addRule(.{ .permission = "read", .pattern = "/tmp/*", .action = .deny });
    try man.addRule(.{ .permission = "read", .pattern = "*", .action = .allow });
    // The more specific deny wins even though the broad allow was added later.
    try testing.expectEqual(man.evaluate("read", "/tmp/secret"), .deny);
    try testing.expectEqual(man.evaluate("read", "/etc/passwd"), .allow);
}

test "Manager: equal specificity — later rule wins" {
    const testing = @import("std").testing;
    var man = Manager.init(testing.allocator);
    defer man.deinit();

    try man.addRule(.{ .permission = "bash", .pattern = "git *", .action = .deny });
    try man.addRule(.{ .permission = "bash", .pattern = "git *", .action = .allow });
    try testing.expectEqual(man.evaluate("bash", "git push"), .allow);
}

test "Manager: path traversal does not escape prefix" {
    const testing = @import("std").testing;
    var man = Manager.init(testing.allocator);
    defer man.deinit();

    try man.addRule(.{ .permission = "read", .pattern = "/data/*", .action = .allow });
    // Traversal outside the prefix must not match the allow rule.
    try testing.expectEqual(man.evaluate("read", "/data/../../etc/shadow"), .deny);
    // In-prefix traversal that stays inside is fine.
    try testing.expectEqual(man.evaluate("read", "/data/sub/../file.txt"), .allow);
    // A '..' that reduces the path to a single top-level segment is valid:
    // it normalizes to /data, which the /data/* rule covers.
    try testing.expectEqual(man.evaluate("read", "/data/sub/.."), .allow);
    try testing.expectEqual(man.evaluate("read", "/data/sub/../file.txt"), .allow);
    // Relative traversal that stays inside is fine too.
    try man.addRule(.{ .permission = "read", .pattern = "x/*", .action = .allow });
    try testing.expectEqual(man.evaluate("read", "x/y/.."), .allow);
}

test "Manager: traversal candidates never match broad allow rules" {
    const testing = @import("std").testing;
    var man = Manager.init(testing.allocator);
    defer man.deinit();

    // Same shape as the module's own tests: specific deny + broad allow.
    try man.addRule(.{ .permission = "read", .pattern = "/etc/*", .action = .deny });
    try man.addRule(.{ .permission = "read", .pattern = "*", .action = .allow });
    // Direct access is denied by the specific rule.
    try testing.expectEqual(man.evaluate("read", "/etc/passwd"), .deny);
    // A traversal-encoded attempt at the same file must NOT fall through to
    // the broad allow — POSIX clamps leading '..' at the root, so this would
    // open the real /etc/passwd downstream.
    try testing.expectEqual(man.evaluate("read", "/../etc/passwd"), .deny);
    try testing.expectEqual(man.evaluate("read", "/../../etc/passwd"), .deny);
}
