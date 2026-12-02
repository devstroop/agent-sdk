const std = @import("std");
const core_run = @import("../core/run.zig");
const checkpoint = @import("checkpoint.zig");

/// In-memory RunStore placeholder. A future implementation will persist
/// checkpoints to disk; this keeps the interface and ownership rules stable.
pub const RunStore = struct {
    allocator: std.mem.Allocator,
    runs: std.ArrayList(core_run.RunState) = .empty,

    pub fn init(allocator: std.mem.Allocator) RunStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *RunStore) void {
        for (self.runs.items) |*state| state.deinit(self.allocator);
        self.runs.deinit(self.allocator);
    }

    /// Persist a snapshot of a Run's state. Ownership of `state` remains with
    /// the caller; the store keeps its own copy.
    pub fn save(self: *RunStore, state: *const core_run.RunState) !void {
        var copy = try cloneState(self.allocator, state);
        errdefer copy.deinit(self.allocator);
        // Remove any existing entries with the same run_id before appending,
        // iterating backwards so removals don't shift unprocessed indices.
        var i: usize = self.runs.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.runs.items[i].run_id, state.run_id)) {
                self.runs.items[i].deinit(self.allocator);
                _ = self.runs.orderedRemove(i);
            }
        }
        try self.runs.append(self.allocator, copy);
    }

    /// Load a copy of a stored RunState. Caller owns the returned value.
    pub fn load(self: *RunStore, run_id: []const u8) !?core_run.RunState {
        for (self.runs.items) |*state| {
            if (std.mem.eql(u8, state.run_id, run_id)) {
                return try cloneState(self.allocator, state);
            }
        }
        return null;
    }

    fn isSafeRunId(run_id: []const u8) bool {
        if (run_id.len == 0) return false;
        for (run_id) |c| {
            if (c == '/' or c == '\\' or c == 0) return false;
        }
        if (std.mem.eql(u8, run_id, ".") or std.mem.eql(u8, run_id, "..")) return false;
        return true;
    }

    /// Persist a checkpoint for `state` under `dir/<run_id>.json`.
    /// The write is atomic: data goes to a temp file first, then is renamed
    /// over the destination, so a crash mid-write never leaves a truncated
    /// checkpoint behind.
    pub fn saveToFile(self: *RunStore, io: std.Io, dir: []const u8, state: *const core_run.RunState) !void {
        if (!isSafeRunId(state.run_id)) return error.InvalidRunId;
        const bytes = try checkpoint.serialize(self.allocator, state);
        defer self.allocator.free(bytes);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const path = try std.fmt.allocPrint(self.allocator, "{s}/{s}.json", .{ dir, state.run_id });
        defer self.allocator.free(path);
        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}.json.tmp", .{ dir, state.run_id });
        defer self.allocator.free(tmp_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = bytes });
        const cwd = std.Io.Dir.cwd();
        cwd.rename(tmp_path, cwd, path, io) catch |err| {
            // Best-effort cleanup of the temp file if the rename failed.
            cwd.deleteFile(io, tmp_path) catch {};
            return err;
        };
    }

    /// Load a checkpoint from `dir/<run_id>.json`. Returns null if not found.
    pub fn loadFromFile(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, run_id: []const u8) !?core_run.RunState {
        if (!isSafeRunId(run_id)) return error.InvalidRunId;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ dir, run_id });
        defer allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer allocator.free(bytes);
        return try checkpoint.deserialize(allocator, bytes);
    }

    pub fn count(self: *const RunStore) usize {
        return self.runs.items.len;
    }

    fn cloneState(allocator: std.mem.Allocator, state: *const core_run.RunState) !core_run.RunState {
        return core_run.RunState{
            .run_id = try allocator.dupe(u8, state.run_id),
            .session_id = if (state.session_id) |s| try allocator.dupe(u8, s) else null,
            .agent_name = try allocator.dupe(u8, state.agent_name),
            .agent_revision = state.agent_revision,
            .status = state.status,
            .event_seq = state.event_seq,
            .input_tokens = state.input_tokens,
            .output_tokens = state.output_tokens,
        };
    }
};

test "RunStore save/load/count" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var store = RunStore.init(allocator);
    defer store.deinit();

    var state = core_run.RunState{
        .run_id = try allocator.dupe(u8, "run-1"),
        .agent_name = try allocator.dupe(u8, "build"),
    };
    defer state.deinit(allocator);

    try store.save(&state);
    try testing.expectEqual(@as(usize, 1), store.count());

    var loaded = (try store.load("run-1")).?;
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("run-1", loaded.run_id);
    try testing.expectEqualStrings("build", loaded.agent_name);
}

test "RunStore file checkpoint round trip" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const dir = "zig-cache/run-store-test";

    var store = RunStore.init(allocator);
    defer store.deinit();

    var state = core_run.RunState{
        .run_id = try allocator.dupe(u8, "run-file"),
        .agent_name = try allocator.dupe(u8, "build"),
        .status = .running,
    };
    defer state.deinit(allocator);

    try store.saveToFile(io, dir, &state);

    var loaded = (try RunStore.loadFromFile(allocator, io, dir, "run-file")).?;
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("run-file", loaded.run_id);
    try testing.expectEqual(core_run.RunStatus.running, loaded.status);

    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
}
