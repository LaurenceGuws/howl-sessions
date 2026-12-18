//! Classifies bracketed paste and local paging without scanning paste text for keys.
const std = @import("std");
const Wire = @import("session_client").Protocol.Paste;
const InputDecoder = @This();

active: bool = false,
matched: usize = 0,
page_prefix: u8 = 0,
overflow: bool = false,
len: usize = 0,
text: [Wire.max_bytes]u8 = undefined,

/// Local viewport movement; never sent as PTY input.
pub const Page = enum { older, newer, live };
const Event = union(enum) { none, keys: usize, page: Page, paste: usize, too_large };
const Scan = struct { consumed: usize, event: Event };

/// The ordinary output buffer must hold input.len plus one partial opener.
pub fn scan(self: *InputDecoder, input: []const u8, keys: []u8, page_up: bool, browsing: bool) Scan {
    std.debug.assert(keys.len >= input.len + Wire.start.len);
    var key_count: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const marker = if (self.active) Wire.end else Wire.start;
        const byte = input[i];
        if (!self.active and self.matched == 2 and
            ((byte == '5' and page_up) or (byte == '6' and browsing)))
        {
            self.page_prefix = byte;
            self.matched += 1;
            i += 1;
            continue;
        }
        if (self.page_prefix != 0) {
            const enabled = if (self.page_prefix == '5') page_up else browsing;
            if (byte == '~' and enabled) {
                if (key_count != 0) return .{ .consumed = i, .event = .{ .keys = key_count } };
                const page: Page = if (self.page_prefix == '5') .older else .newer;
                self.page_prefix = 0;
                self.matched = 0;
                return .{ .consumed = i + 1, .event = .{ .page = page } };
            }
            const prefix = self.flushOpener();
            @memcpy(keys[key_count..][0..prefix.len], prefix);
            key_count += prefix.len;
            continue;
        }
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

fn add(self: *InputDecoder, bytes: []const u8) void {
    if (self.overflow or bytes.len > self.text.len - self.len) {
        self.overflow = true;
        return;
    }
    @memcpy(self.text[self.len..][0..bytes.len], bytes);
    self.len += bytes.len;
}

/// Distinguishes a lone Escape or ordinary partial CSI from a complete opener.
pub fn pendingOpener(self: *const InputDecoder) bool {
    return !self.active and self.matched != 0;
}

/// Releases only ordinary keys after the short prefix deadline or at EOF.
pub fn flushOpener(self: *InputDecoder) []const u8 {
    if (!self.pendingOpener()) return "";
    const prefix = switch (self.page_prefix) {
        '5' => "\x1b[5",
        '6' => "\x1b[6",
        else => Wire.start[0..self.matched],
    };
    self.page_prefix = 0;
    self.matched = 0;
    return prefix;
}

test "marker fragments retain paste atomically, with surrounding keys in order" {
    var parser: InputDecoder = .{};
    var keys: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), parser.scan("a\x1b[20", &keys, false, false).event.keys);
    try std.testing.expectEqualStrings("a", keys[0..1]);
    try std.testing.expect(parser.pendingOpener());
    try std.testing.expectEqual(Event.none, parser.scan("0~one\n\x1ddtwo\x1b[2", &keys, false, false).event);
    try std.testing.expect(parser.active);
    const found = parser.scan("01~z", &keys, false, false);
    try std.testing.expectEqual(@as(usize, 3), found.consumed);
    try std.testing.expectEqualStrings("one\n\x1ddtwo", parser.text[0..found.event.paste]);
    try std.testing.expectEqual(@as(usize, 1), parser.scan("z", &keys, false, false).event.keys);
    try std.testing.expectEqualStrings("z", keys[0..1]);
}

test "an oversized paste never becomes keys; Escape and arrow still work" {
    var parser: InputDecoder = .{};
    var keys: [Wire.max_bytes + Wire.start.len]u8 = undefined;
    try std.testing.expectEqual(Event.none, parser.scan("\x1b", &keys, false, false).event);
    try std.testing.expectEqualStrings("\x1b", parser.flushOpener());
    const arrow = parser.scan("\x1b[D", &keys, false, false);
    try std.testing.expectEqualStrings("\x1b[D", keys[0..arrow.event.keys]);
    try std.testing.expectEqual(Event.none, parser.scan(Wire.start, &keys, false, false).event);
    const max: [Wire.max_bytes]u8 = @splat('z');
    try std.testing.expectEqual(Event.none, parser.scan(&max, &keys, false, false).event);
    try std.testing.expectEqual(Event.too_large, parser.scan("x\n" ++ Wire.end, &keys, false, false).event);
}

test "paging is contextual and preserves surrounding keys and paste" {
    var parser: InputDecoder = .{};
    var keys: [64]u8 = undefined;
    const prefix = parser.scan("a\x1b[5", &keys, true, false);
    try std.testing.expectEqualStrings("a", keys[0..prefix.event.keys]);
    const page = parser.scan("~b", &keys, true, false);
    try std.testing.expectEqual(Page.older, page.event.page);
    try std.testing.expectEqual(@as(usize, 1), page.consumed);
    const plain = parser.scan("b\x1b[5~\x1b[6~", &keys, false, false);
    try std.testing.expectEqualStrings("b\x1b[5~\x1b[6~", keys[0..plain.event.keys]);
    const newer = parser.scan("\x1b[6~", &keys, true, true);
    try std.testing.expectEqual(Page.newer, newer.event.page);
    const paste = parser.scan(Wire.start ++ "\x1b[5~" ++ Wire.end, &keys, true, false);
    try std.testing.expectEqualStrings("\x1b[5~", parser.text[0..paste.event.paste]);
    try std.testing.expectEqual(Event.none, parser.scan("\x1b[5", &keys, true, false).event);
    const changed = parser.scan("~", &keys, false, false);
    try std.testing.expectEqualStrings("\x1b[5~", keys[0..changed.event.keys]);
}
