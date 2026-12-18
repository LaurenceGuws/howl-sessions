//! Classifies local bracketed paste without treating its payload as keys.
const std = @import("std");
const Wire = @import("session_client").Protocol.Paste;
const Paste = @This();

active: bool = false,
matched: usize = 0,
overflow: bool = false,
len: usize = 0,
text: [Wire.max_bytes]u8 = undefined,

const Event = union(enum) { none, keys: usize, paste: usize, too_large };
const Scan = struct { consumed: usize, event: Event };

/// The ordinary output buffer must hold input.len plus one partial opener.
pub fn scan(self: *Paste, input: []const u8, keys: []u8) Scan {
    std.debug.assert(keys.len >= input.len + Wire.start.len);
    var key_count: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const marker = if (self.active) Wire.end else Wire.start;
        const byte = input[i];
        if (byte == marker[self.matched]) {
            i += 1;
            self.matched += 1;
            if (self.matched != marker.len) continue;
            self.matched = 0;
            if (self.active) {
                self.active = false;
                if (self.overflow) return .{ .consumed = i, .event = .too_large };
                if (self.len != 0) return .{ .consumed = i, .event = .{ .paste = self.len } };
            } else {
                self.active = true;
                self.len = 0;
                self.overflow = false;
                if (key_count != 0) return .{ .consumed = i, .event = .{ .keys = key_count } };
            }
        } else if (self.matched != 0) {
            // This was payload or an ordinary escape sequence, not a delimiter.
            const prefix = marker[0..self.matched];
            self.matched = 0;
            if (self.active) {
                self.add(prefix);
            } else {
                @memcpy(keys[key_count..][0..prefix.len], prefix);
                key_count += prefix.len;
            }
        } else {
            i += 1;
            if (self.active) {
                self.add(&.{byte});
            } else {
                keys[key_count] = byte;
                key_count += 1;
            }
        }
    }
    return .{ .consumed = i, .event = if (key_count == 0) .none else .{ .keys = key_count } };
}

fn add(self: *Paste, bytes: []const u8) void {
    if (self.overflow or bytes.len > self.text.len - self.len) {
        self.overflow = true;
        return;
    }
    @memcpy(self.text[self.len..][0..bytes.len], bytes);
    self.len += bytes.len;
}

/// Distinguishes a lone Escape or ordinary partial CSI from a complete opener.
pub fn pendingOpener(self: *const Paste) bool {
    return !self.active and self.matched != 0;
}

/// Releases only ordinary keys after the short prefix deadline or at EOF.
pub fn flushOpener(self: *Paste) []const u8 {
    if (!self.pendingOpener()) return "";
    const prefix = Wire.start[0..self.matched];
    self.matched = 0;
    return prefix;
}

test "marker fragments retain paste atomically, with surrounding keys in order" {
    var parser: Paste = .{};
    var keys: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), parser.scan("a\x1b[20", &keys).event.keys);
    try std.testing.expectEqualStrings("a", keys[0..1]);
    try std.testing.expect(parser.pendingOpener());
    try std.testing.expectEqual(Event.none, parser.scan("0~one\n\x1ddtwo\x1b[2", &keys).event);
    try std.testing.expect(parser.active);
    const found = parser.scan("01~z", &keys);
    try std.testing.expectEqual(@as(usize, 3), found.consumed);
    try std.testing.expectEqualStrings("one\n\x1ddtwo", parser.text[0..found.event.paste]);
    try std.testing.expectEqual(@as(usize, 1), parser.scan("z", &keys).event.keys);
    try std.testing.expectEqualStrings("z", keys[0..1]);
}

test "an oversized paste never becomes keys; Escape and arrow still work" {
    var parser: Paste = .{};
    var keys: [Wire.max_bytes + Wire.start.len]u8 = undefined;
    try std.testing.expectEqual(Event.none, parser.scan("\x1b", &keys).event);
    try std.testing.expectEqualStrings("\x1b", parser.flushOpener());
    const arrow = parser.scan("\x1b[D", &keys);
    try std.testing.expectEqualStrings("\x1b[D", keys[0..arrow.event.keys]);
    try std.testing.expectEqual(Event.none, parser.scan(Wire.start, &keys).event);
    const max: [Wire.max_bytes]u8 = @splat('z');
    try std.testing.expectEqual(Event.none, parser.scan(&max, &keys).event);
    try std.testing.expectEqual(Event.too_large, parser.scan("x\n" ++ Wire.end, &keys).event);
}
