const std = @import("std");
const types = @import("types/server.zig");

/// SSE parser for OpenCode event stream.
///
/// Reads from a raw reader (HTTP response body), parses standard SSE protocol,
/// and calls a callback for each parsed GlobalEvent. The callback receives
/// both the context and the parsed event.
pub const ParseError = error{
    JsonParse,
    DataTooLarge,
} || std.Io.Reader.Error || std.mem.Allocator.Error;

/// Upper bound for a single SSE `data` payload. A well-formed event is far
/// below this; an unbounded peer could otherwise grow `data_buf` without
/// limit (memory exhaustion).
const max_data_len: usize = 1024 * 1024;

/// Upper bound for a single SSE field name. Field names are protocol
/// keywords ("data", "event", "id", "retry"); anything longer is garbage
/// from a hostile peer and must not grow `field_buf` without limit.
const max_field_len: usize = 256;

pub fn parseEvents(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    buf: []u8,
    context: anytype,
    callback: fn (@TypeOf(context), types.GlobalEvent) anyerror!void,
) anyerror!void {
    const State = enum {
        field_start,
        reading_data,
        reading_data_value,
        reading_event,
        reading_id,
        reading_retry,
        skip_until_eol,
        skip_comment,
    };

    var state: State = .field_start;
    var pending_space_strip: bool = false;
    var data_buf = try std.ArrayList(u8).initCapacity(allocator, 4096);
    defer data_buf.deinit(allocator);
    var field_buf = try std.ArrayList(u8).initCapacity(allocator, 256);
    defer field_buf.deinit(allocator);

    while (true) {
        const n = try std.Io.Reader.readSliceShort(reader, buf);
        if (n == 0) {
            if (data_buf.items.len > 0) {
                if (data_buf.items[data_buf.items.len - 1] == '\r') {
                    _ = data_buf.pop();
                }
                try emitEventSse(allocator, data_buf.items, context, callback);
            }
            return;
        }

        var i: usize = 0;
        while (i < n) : (i += 1) {
            const ch = buf[i];

            switch (state) {
                .field_start => {
                    if (ch == '\n') {
                        if (data_buf.items.len > 0) {
                            if (data_buf.items[data_buf.items.len - 1] == '\r') {
                                _ = data_buf.pop();
                            }
                            const json_str = data_buf.items;
                            try emitEventSse(allocator, json_str, context, callback);
                            data_buf.clearRetainingCapacity();
                        }
                        continue;
                    }
                    if (ch == ':') {
                        state = .skip_comment;
                        continue;
                    }
                    if (ch == 'd') {
                        field_buf.clearRetainingCapacity();
                        try field_buf.append(allocator, ch);
                        state = .reading_data;
                        continue;
                    }
                    if (ch == 'e') {
                        field_buf.clearRetainingCapacity();
                        try field_buf.append(allocator, ch);
                        state = .reading_event;
                        continue;
                    }
                    if (ch == 'i') {
                        field_buf.clearRetainingCapacity();
                        try field_buf.append(allocator, ch);
                        state = .reading_id;
                        continue;
                    }
                    if (ch == 'r') {
                        field_buf.clearRetainingCapacity();
                        try field_buf.append(allocator, ch);
                        state = .reading_retry;
                        continue;
                    }
                    state = .skip_until_eol;
                },

                .reading_data => {
                    if (ch == ':') {
                        if (std.mem.eql(u8, field_buf.items, "data")) {
                            if (data_buf.items.len > 0) {
                                // The separator counts toward the payload cap so
                                // multi-line data cannot exceed it either.
                                if (data_buf.items.len >= max_data_len) return error.DataTooLarge;
                                try data_buf.append(allocator, '\n');
                            }
                            const colon_at_last = (i == n - 1);
                            const space_consumed = (i + 1 < n and buf[i + 1] == ' ');
                            if (space_consumed) i += 1;
                            i += 1;
                            while (i < n and buf[i] != '\n') : (i += 1) {
                                if (data_buf.items.len >= max_data_len) return error.DataTooLarge;
                                try data_buf.append(allocator, buf[i]);
                            }
                            if (i >= n) {
                                state = .reading_data_value;
                                // Only strip the optional single space if the colon was the
                                // last byte in this buffer and no space was consumed yet.
                                pending_space_strip = colon_at_last and !space_consumed;
                            } else {
                                // Strip a single trailing CR from CRLF line endings.
                                if (data_buf.items.len > 0 and data_buf.items[data_buf.items.len - 1] == '\r') {
                                    _ = data_buf.pop();
                                }
                                state = .field_start;
                            }
                            continue;
                        } else {
                            state = .skip_until_eol;
                            continue;
                        }
                    }
                    if (ch == '\n') {
                        state = .field_start;
                        continue;
                    }
                    if (field_buf.items.len >= max_field_len) return error.DataTooLarge;
                    try field_buf.append(allocator, ch);
                },

                .reading_data_value => {
                    if (pending_space_strip) {
                        pending_space_strip = false;
                        if (ch == ' ') continue;
                    }
                    if (ch == '\n') {
                        if (data_buf.items.len > 0 and data_buf.items[data_buf.items.len - 1] == '\r') {
                            _ = data_buf.pop();
                        }
                        state = .field_start;
                    } else {
                        if (data_buf.items.len >= max_data_len) return error.DataTooLarge;
                        try data_buf.append(allocator, ch);
                    }
                },
                .reading_event => {
                    if (ch == ':') {
                        state = .skip_until_eol;
                        continue;
                    }
                    if (ch == '\n') {
                        state = .field_start;
                        continue;
                    }
                    if (field_buf.items.len >= max_field_len) return error.DataTooLarge;
                    try field_buf.append(allocator, ch);
                },

                .reading_id => {
                    if (ch == ':') {
                        state = .skip_until_eol;
                        continue;
                    }
                    if (ch == '\n') {
                        state = .field_start;
                        continue;
                    }
                    if (field_buf.items.len >= max_field_len) return error.DataTooLarge;
                    try field_buf.append(allocator, ch);
                },

                .reading_retry => {
                    if (ch == ':') {
                        state = .skip_until_eol;
                        continue;
                    }
                    if (ch == '\n') {
                        state = .field_start;
                        continue;
                    }
                    if (field_buf.items.len >= max_field_len) return error.DataTooLarge;
                    try field_buf.append(allocator, ch);
                },

                .skip_until_eol => {
                    if (ch == '\n') {
                        state = .field_start;
                    }
                },

                .skip_comment => {
                    if (ch == '\n') {
                        state = .field_start;
                    }
                },
            }
        }
    }
}

/// Parse one SSE `data` payload into a GlobalEvent and invoke the callback.
///
/// NOTE: `parsed` is deinit'd as soon as this function returns, so the event
/// passed to `callback` is only valid for the duration of the call. Callbacks
/// that need to retain event data must deep-copy it (e.g. `allocator.dupe`).
fn emitEventSse(
    allocator: std.mem.Allocator,
    json_str: []const u8,
    context: anytype,
    callback: fn (@TypeOf(context), types.GlobalEvent) anyerror!void,
) anyerror!void {
    const parsed = std.json.parseFromSlice(
        types.GlobalEvent,
        allocator,
        json_str,
        .{},
    ) catch |err| {
        std.log.warn("SSE: failed to parse JSON: {} (data: {s})", .{ err, json_str[0..@min(json_str.len, 200)] });
        return;
    };
    defer parsed.deinit();
    try callback(context, parsed.value);
}
