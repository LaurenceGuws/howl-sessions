//! History navigation is local; none of these keys are sent to the PTY.
const std = @import("std");
const HistoryKeys = @This();

const State = enum { plain, escape, csi, older, newer };
/// A change to the local history viewport.
pub const Action = enum { live, older, newer };

state: State = .plain,

/// Consumes a fragment of local keys and returns at most one navigation action.
pub fn feed(self: *HistoryKeys, bytes: []const u8) ?Action {
    for (bytes) |byte| switch (self.state) {
        .plain => if (byte == 0x1b) {
            self.state = .escape;
        },
        .escape => {
            self.state = if (byte == '[') .csi else .plain;
            if (byte != '[') return .live;
        },
        .csi => self.state = switch (byte) {
            '5' => .older,
            '6' => .newer,
            else => .plain,
        },
        .older, .newer => {
            const action: Action = if (self.state == .older) .older else .newer;
            self.state = .plain;
            if (byte == '~') return action;
        },
    };
    return null;
}

/// A prefix needs a short deadline so lone Escape exits history.
pub fn pending(self: *const HistoryKeys) bool {
    return self.state != .plain;
}

/// Finishes a lone Escape and discards other incomplete sequences.
pub fn expire(self: *HistoryKeys) ?Action {
    const action: ?Action = if (self.state == .escape) .live else null;
    self.state = .plain;
    return action;
}

test "page keys survive fragmented reads without turning Escape into app input" {
    var keys: HistoryKeys = .{};
    try std.testing.expectEqual(@as(?Action, null), keys.feed("\x1b["));
    try std.testing.expect(keys.pending());
    try std.testing.expectEqual(@as(?Action, .older), keys.feed("5~"));
    try std.testing.expectEqual(@as(?Action, .newer), keys.feed("\x1b[6~"));
    try std.testing.expectEqual(@as(?Action, null), keys.feed("\x1b"));
    try std.testing.expectEqual(@as(?Action, .live), keys.expire());
    try std.testing.expectEqual(@as(?Action, null), keys.feed("ordinary text"));
}
