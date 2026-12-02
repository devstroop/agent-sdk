//! core/event.zig — Event and EventEnvelope primitives.

const std = @import("std");

/// Minimal event kinds for runtime lifecycle.
pub const EventKind = enum {
    run_created,
    run_started,
    run_suspended,
    run_resumed,
    run_checkpointed,
    run_completed,
    run_failed,
    run_cancelled,
    model_stream_delta,
    tool_called,
    tool_result,
};

/// An event envelope: sequenced, timestamped, replayable.
pub const EventEnvelope = struct {
    seq: u64,
    timestamp_ms: i64,
    kind: EventKind,
    run_id: []const u8,
    payload: ?[]const u8 = null,

    pub fn deinit(self: *EventEnvelope, allocator: std.mem.Allocator) void {
        allocator.free(self.run_id);
        if (self.payload) |p| allocator.free(p);
    }
};

/// Sink for runtime events. Frontends may provide one to observe a Run.
pub const EventSink = struct {
    context: *anyopaque,
    emit: *const fn (ctx: *anyopaque, envelope: EventEnvelope) void,

    pub fn call(self: EventSink, envelope: EventEnvelope) void {
        self.emit(self.context, envelope);
    }
};

pub fn makeEnvelope(allocator: std.mem.Allocator, io: std.Io, seq: u64, kind: EventKind, run_id: []const u8, payload: ?[]const u8) !EventEnvelope {
    const rid = try allocator.dupe(u8, run_id);
    errdefer allocator.free(rid);
    const pay = if (payload) |p| try allocator.dupe(u8, p) else null;
    errdefer if (pay) |p| allocator.free(p);
    return EventEnvelope{
        .seq = seq,
        .timestamp_ms = std.Io.Timestamp.now(io, .real).toMilliseconds(),
        .kind = kind,
        .run_id = rid,
        .payload = pay,
    };
}

test "EventEnvelope make/deinit" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var env = try makeEnvelope(allocator, io, 1, .run_created, "r1", "hello");
    defer env.deinit(allocator);
    try testing.expectEqual(@as(u64, 1), env.seq);
    try testing.expectEqualStrings("r1", env.run_id);
    try testing.expectEqualStrings("hello", env.payload.?);
}
