//! Budget helpers.

const std = @import("std");

pub const Budget = struct {
    max_tokens: ?u64 = null,
    used_tokens: u64 = 0,

    pub fn remaining(self: Budget) ?u64 {
        if (self.max_tokens) |m| {
            if (m > self.used_tokens) return m - self.used_tokens;
            return 0;
        }
        return null;
    }

    pub fn allows(self: Budget, additional: u64) bool {
        if (self.remaining()) |r| return r >= additional;
        return true;
    }
};
