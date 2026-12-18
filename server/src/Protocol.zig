//! Bounded terminal snapshots. Explicit wire bytes; no native VT layouts.
const std = @import("std");

const version: u8 = 14;

/// Selects a terminal inside an explicitly named session.
pub const Attach = struct {
    /// Operation tag, session-local ID, then a length-prefixed session name.
    pub const Bytes = [45]u8;
    /// Attachment modes with stable message discriminants.
    pub const Kind = enum(u8) { once = 1, watch = 6, drive = 8 };

    kind: Kind,
    terminal: u64,
    session: []const u8,

    /// Encodes a complete attachment request.
    pub fn encode(self: Attach) !Bytes {
        if (self.terminal == 0 or self.session.len == 0 or self.session.len > 32)
            return error.InvalidTerminalSelector;
        var bytes: Bytes = @splat(0);
        bytes[0..4].* = tag(self.kind);
        std.mem.writeInt(u64, bytes[4..12], self.terminal, .big);
        bytes[12] = @intCast(self.session.len);
        @memcpy(bytes[13..][0..self.session.len], self.session);
        return bytes;
    }

    /// Returns the fixed tag for incremental frame admission.
    pub fn tag(kind: Kind) [4]u8 {
        return .{ 'H', 'S', version, @backingInt(kind) };
    }

    /// Reads a terminal selector after the caller has validated the tag.
    pub fn decode(kind: Kind, bytes: *const Bytes) !Attach {
        const id = std.mem.readInt(u64, bytes[4..12], .big);
        const length = bytes[12];
        if (id == 0 or length == 0 or length > 32) return error.InvalidTerminalSelector;
        return .{ .kind = kind, .terminal = id, .session = bytes[13..][0..length] };
    }
};

/// Read-only tail of retained primary-screen rows. Never acquires an attachment.
pub const Scrollback = struct {
    /// Identifies a read-only scrollback request.
    pub const request_tag = [4]u8{ 'H', 'S', version, 21 };
    /// Identifies its fixed response header.
    pub const reply_tag = [4]u8{ 'H', 'S', version, 22 };
    /// Terminal selector followed by a big-endian line count.
    pub const Bytes = [@sizeOf(Attach.Bytes) + 2]u8;
    /// Reply tag, status, and big-endian payload size.
    pub const Reply = [9]u8;
    /// Upper bound on a requested tail in rows.
    pub const max_lines = 256;
    /// Number of rows requested by default by the CLI.
    pub const default_lines = 100;
    /// Maximum size of one plain-text reply body.
    pub const max_bytes = 64 * 1024;
    /// Result of reading the selected terminal’s primary history.
    pub const Status = enum(u8) { ok, alternate, too_large, unix_required };

    session: []const u8,
    terminal: u64,
    lines: u16,

    /// Encodes one scoped selector and bounded line count.
    pub fn encode(self: Scrollback) !Bytes {
        if (self.lines == 0 or self.lines > max_lines) return error.InvalidScrollbackLines;
        var bytes: Bytes = undefined;
        bytes[0..@sizeOf(Attach.Bytes)].* = try (Attach{ .kind = .once, .session = self.session, .terminal = self.terminal }).encode();
        bytes[0..4].* = request_tag;
        std.mem.writeInt(u16, bytes[@sizeOf(Attach.Bytes)..], self.lines, .big);
        return bytes;
    }

    /// Validates incoming framing and borrows the session name.
    pub fn decode(bytes: *const Bytes) !Scrollback {
        if (!std.mem.eql(u8, bytes[0..4], &request_tag)) return error.InvalidScrollback;
        const target = try Attach.decode(.once, bytes[0..@sizeOf(Attach.Bytes)]);
        const lines = std.mem.readInt(u16, bytes[@sizeOf(Attach.Bytes)..], .big);
        if (lines == 0 or lines > max_lines) return error.InvalidScrollbackLines;
        return .{ .session = target.session, .terminal = target.terminal, .lines = lines };
    }

    /// Encodes the response header without allocating.
    pub fn reply(status: Status, len: u32) Reply {
        var bytes: Reply = undefined;
        bytes[0..4].* = reply_tag;
        bytes[4] = @backingInt(status);
        std.mem.writeInt(u32, bytes[5..9], len, .big);
        return bytes;
    }

    /// Validates status and size before the client allocates the body.
    pub fn replyLength(bytes: *const Reply) !u32 {
        if (!std.mem.eql(u8, bytes[0..4], &reply_tag)) return error.InvalidScrollback;
        const status = std.enums.fromInt(Status, bytes[4]) orelse return error.InvalidScrollback;
        const len = std.mem.readInt(u32, bytes[5..9], .big);
        if (len > max_bytes or (status != .ok and len != 0)) return error.InvalidScrollback;
        return switch (status) {
            .ok => len,
            .alternate => error.ScrollbackAlternateScreen,
            .too_large => error.ScrollbackTooLarge,
            .unix_required => error.ScrollbackUnixRequired,
        };
    }
};

test "scrollback has separate bounded request and reply tags" {
    const example: Scrollback = .{ .session = "work", .terminal = 5, .lines = 20 };
    var bytes = try example.encode();
    const decoded = try Scrollback.decode(&bytes);
    try std.testing.expectEqualStrings("work", decoded.session);
    try std.testing.expectEqual(@as(u64, 5), decoded.terminal);
    try std.testing.expectEqual(@as(u16, 20), decoded.lines);
    bytes[bytes.len - 2] = 2;
    try std.testing.expectError(error.InvalidScrollbackLines, Scrollback.decode(&bytes));
    try std.testing.expectError(error.InvalidScrollback, Scrollback.replyLength(&Scrollback.reply(.ok, Scrollback.max_bytes + 1)));
    try std.testing.expectError(error.ScrollbackAlternateScreen, Scrollback.replyLength(&Scrollback.reply(.alternate, 0)));
}

/// A valid request that did not select a terminal; no attachment was issued.
pub const terminal_missing = [4]u8{ 'H', 'S', version, 14 };
/// Identifies a snapshot on an attachment.
pub const snapshot_tag = [4]u8{ 'H', 'S', version, 2 };
/// Local named-session management uses a separate hello, not an attachment.
pub const manage_status = [4]u8{ 'H', 'S', version, 9 };
/// Stops only the named server on the authenticated Unix connection.
pub const manage_stop = [4]u8{ 'H', 'S', version, 10 };
/// One receipt; for stop it means the request was accepted.
pub const manage_ack = [4]u8{ 'H', 'S', version, 11 };
/// A single bounded mutation on the owner-private management socket.
pub const Change = struct {
    /// Session and terminal mutations.
    pub const Kind = enum(u8) {
        session_new = 1,
        session_rename = 2,
        session_remove = 3,
        terminal_new = 4,
        terminal_rename = 5,
        terminal_remove = 6,
    };
    /// Fixed admission tag for a Change request.
    pub const request_tag = [4]u8{ 'H', 'S', version, 17 };
    /// Tag, operation, length-prefixed session and value, and terminal ID.
    pub const Bytes = [4 + 1 + 1 + 32 + 1 + Inventory.max_caption + 8]u8;

    kind: Kind,
    session: []const u8,
    value: []const u8 = "",
    terminal: u64 = 0,

    /// Encodes without transferring borrowed pointers or uninitialized padding.
    pub fn encode(self: Change) !Bytes {
        if (self.session.len == 0 or self.session.len > 32 or self.value.len > Inventory.max_caption)
            return error.InvalidChange;
        var bytes: Bytes = @splat(0);
        bytes[0..4].* = request_tag;
        bytes[4] = @backingInt(self.kind);
        bytes[5] = @intCast(self.session.len);
        @memcpy(bytes[6..][0..self.session.len], self.session);
        bytes[38] = @intCast(self.value.len);
        @memcpy(bytes[39..][0..self.value.len], self.value);
        std.mem.writeInt(u64, bytes[bytes.len - 8 ..][0..8], self.terminal, .big);
        return bytes;
    }

    /// Bounds the decoded views to the admitted frame.
    pub fn decode(bytes: *const Bytes) !Change {
        if (!std.mem.eql(u8, bytes[0..4], &request_tag)) return error.InvalidChange;
        const kind = std.enums.fromInt(Kind, bytes[4]) orelse return error.InvalidChange;
        const name_len = bytes[5];
        const value_len = bytes[38];
        if (name_len == 0 or name_len > 32 or value_len > Inventory.max_caption) return error.InvalidChange;
        const terminal = std.mem.readInt(u64, bytes[bytes.len - 8 ..][0..8], .big);
        switch (kind) {
            .session_rename => if (value_len == 0 or terminal != 0) return error.InvalidChange,
            .session_new, .session_remove, .terminal_new => if (value_len != 0 or terminal != 0) return error.InvalidChange,
            .terminal_rename => if (terminal == 0) return error.InvalidChange,
            .terminal_remove => if (value_len != 0 or terminal == 0) return error.InvalidChange,
        }
        return .{ .kind = kind, .session = bytes[6..][0..name_len], .value = bytes[39..][0..value_len], .terminal = terminal };
    }

    /// The outcome of one local mutation.
    pub const Status = enum(u8) {
        ok,
        invalid,
        session_missing,
        session_occupied,
        session_not_empty,
        session_limit,
        failed,
        terminal_missing,
        terminal_limit,
        terminal_start_failed,
    };

    /// One authoritative receipt; only a created terminal returns an ID.
    pub const Result = struct {
        status: Status,
        created: u64 = 0,
        const tag = [4]u8{ 'H', 'S', version, 18 };
        /// Tag, result code, and optional terminal ID.
        pub const Frame = [13]u8;

        /// Encodes a result with no uninitialized padding.
        pub fn encode(self: Result) Frame {
            var bytes: Frame = undefined;
            bytes[0..4].* = tag;
            bytes[4] = @backingInt(self.status);
            std.mem.writeInt(u64, bytes[5..13], self.created, .big);
            return bytes;
        }

        /// Rejects an outcome inconsistent with the requested operation.
        pub fn decode(bytes: *const Frame, kind: Kind) !Result {
            if (!std.mem.eql(u8, bytes[0..4], &tag)) return error.InvalidChange;
            const status = std.enums.fromInt(Status, bytes[4]) orelse return error.InvalidChange;
            const id = std.mem.readInt(u64, bytes[5..13], .big);
            if ((kind == .terminal_new and status == .ok) != (id != 0)) return error.InvalidChange;
            return .{ .status = status, .created = id };
        }
    };
};

test "local mutation frames reject invalid selectors and creation receipts" {
    const edit: Change = .{ .kind = .terminal_rename, .session = "work", .terminal = 257 };
    var request = try edit.encode();
    const decoded = try Change.decode(&request);
    try std.testing.expectEqual(@as(u64, 257), decoded.terminal);
    try std.testing.expectEqualStrings("", decoded.value);
    @memset(request[request.len - 8 ..], 0);
    try std.testing.expectError(error.InvalidChange, Change.decode(&request));

    const reply = (Change.Result{ .status = .ok, .created = 257 }).encode();
    try std.testing.expectEqual(@as(u64, 257), (try Change.Result.decode(&reply, .terminal_new)).created);
    try std.testing.expectError(error.InvalidChange, Change.Result.decode(&reply, .terminal_remove));
}

/// Bounded local input-plan control; JSON objects are length-framed, not streams.
pub const InputPlan = struct {
    /// Budget for one encoded request or reply.
    pub const max_bytes = 4096;
    /// Maximum submitted actions.
    pub const max_steps = 32;
    /// Maximum aggregate requested wait.
    pub const max_wait_ms = 5000;
    /// Maximum simultaneously held keys.
    pub const max_held = 8;
    /// Terminal-independent key names accepted by the first plan slice.
    pub const Key = enum {
        ctrl,
        shift,
        alt,
        esc,
        enter,
        tab,
        backspace,
        up,
        down,
        left,
        right,
        a,
        b,
        c,
        d,
        e,
        f,
        g,
        h,
        i,
        j,
        k,
        l,
        m,
        n,
        o,
        p,
        q,
        r,
        s,
        t,
        u,
        v,
        w,
        x,
        y,
        z,
    };
    /// Mouse button identity, not a terminal protocol numeric code.
    pub const Button = enum { left, middle, right };
    /// Zero-based visible terminal cell.
    pub const PointerCell = struct { row: u16, col: u16 };
    /// Exact step shape; irrelevant fields are rejected by the server.
    pub const Step = struct {
        op: enum { key_down, key_up, move, button_down, button_up, wait },
        key: ?Key = null,
        button: ?Button = null,
        row: ?u16 = null,
        col: ?u16 = null,
        ms: ?u16 = null,
    };
    /// Keeps every action scoped to the selected terminal.
    pub const Request = struct {
        op: enum { run, status, cancel },
        session: []const u8,
        terminal: u64,
        steps: ?[]const Step = null,
        incarnation: ?u64 = null,
        id: ?u64 = null,
    };
    /// Steps completed at the PTY boundary, not application side effects.
    pub const Progress = struct {
        id: u64,
        processed: u8 = 0,
        written: u8 = 0,
        pending: bool = false,
        held: [max_held]?Key = @splat(null),
        held_button: ?Button = null,
        pointer: ?PointerCell = null,
        cleanup_written: u8 = 0,
        outcome: enum { running, cancelling, completed, cancelled, failed, unknown } = .running,
    };
    /// Readable current state and at most one retained terminal receipt.
    pub const Reply = struct {
        code: enum { ok, invalid, missing, busy, stale, failed },
        incarnation: ?u64 = null,
        active: ?Progress = null,
        last: ?Progress = null,
    };
    /// Admission tag for a local plan operation.
    pub const request_tag = [4]u8{ 'H', 'S', version, 19 };
    /// Reply tag for a local plan operation.
    pub const reply_tag = [4]u8{ 'H', 'S', version, 20 };
    /// Tag followed by bounded big-endian body length.
    pub const FrameHeader = [6]u8;

    /// Encode a complete frame's length.
    pub fn header(tag: [4]u8, len: usize) !FrameHeader {
        if (len == 0 or len > max_bytes) return error.InvalidPlan;
        var bytes: FrameHeader = undefined;
        bytes[0..4].* = tag;
        std.mem.writeInt(u16, bytes[4..6], @intCast(len), .big);
        return bytes;
    }

    /// Reject an unrecognized or oversized frame before consuming its body.
    pub fn length(tag: [4]u8, bytes: *const FrameHeader) !usize {
        if (!std.mem.eql(u8, bytes[0..4], &tag)) return error.InvalidPlan;
        const len = std.mem.readInt(u16, bytes[4..6], .big);
        if (len == 0 or len > max_bytes) return error.InvalidPlan;
        return len;
    }
};

/// Tags used to choose the next bounded message length on a drive socket.
pub const seen_tag = [4]u8{ 'H', 'S', version, 7 };
/// One receipt identifying the exact attachment and displayed revision.
pub const SeenBytes = [20]u8;

/// Releases one watch frame after the client has consumed it.
pub const Seen = struct {
    attachment: u64,
    revision: u64,

    /// Encodes the receipt with no native layout dependencies.
    pub fn encode(self: Seen) SeenBytes {
        var bytes: SeenBytes = undefined;
        bytes[0..4].* = seen_tag;
        std.mem.writeInt(u64, bytes[4..12], self.attachment, .big);
        std.mem.writeInt(u64, bytes[12..20], self.revision, .big);
        return bytes;
    }

    /// Matches the exact in-flight frame; stale or future receipts are invalid.
    pub fn matches(self: Seen, bytes: *const SeenBytes) bool {
        return std.mem.eql(u8, bytes, &self.encode());
    }
};

test "watch receipts cannot acknowledge another attachment or revision" {
    const seen: Seen = .{ .attachment = 7, .revision = 11 };
    const bytes = seen.encode();
    try std.testing.expect(seen.matches(&bytes));
    try std.testing.expect(!(Seen{ .attachment = 8, .revision = 11 }).matches(&bytes));
    try std.testing.expect(!(Seen{ .attachment = 7, .revision = 12 }).matches(&bytes));
}

/// Maximum rows or columns in a terminal grid.
pub const max_axis = 512;
/// Bounds snapshot work while admitting the measured 45×213 Howl viewport.
pub const max_cells = 16 * 1024;
/// At most 24 UTF-8 scalars in a VT cell.
pub const max_cluster_bytes = 96;
const max_cell_bytes = 1 + max_cluster_bytes + @sizeOf(Style.Bytes);
// One worst-case body (1,753,088 bytes) per outstanding snapshot.
const max_body = max_cells * max_cell_bytes;
/// Tag, identity, revision, length, geometry, cursor and history offset.
pub const HeaderBytes = [35]u8;

/// Bound for one raw terminal input submission.
pub const max_input_bytes = 4096;
/// Identifies an input request on an attachment.
pub const input_tag = [4]u8{ 'H', 'S', version, 3 };
/// Paste travels as text until the server can check the application's mode.
pub const Paste = struct {
    /// Bracketed paste delimiters on the terminal side, not on the wire.
    pub const start = "\x1b[200~";
    /// Bracketed paste terminator paired with start.
    pub const end = "\x1b[201~";
    /// Leave space for both delimiters in the one PTY input slot.
    pub const max_bytes = max_input_bytes - start.len - end.len;

    /// Accepts only UTF-8 text, horizontal tabs and line breaks.
    pub fn valid(bytes: []const u8) bool {
        if (bytes.len == 0 or bytes.len > max_bytes) return false;
        const utf8 = std.unicode.Utf8View.init(bytes) catch return false;
        var points = utf8.iterator();
        while (points.nextCodepoint()) |scalar| switch (scalar) {
            9, 10, 13 => {},
            else => if (!safeScalar(scalar)) return false,
        };
        return true;
    }
};
/// Identifies a complete paste request on a duplex attachment.
pub const paste_tag = [4]u8{ 'H', 'S', version, 23 };
/// Selects a frozen history offset on a duplex Unix attachment. Zero is live.
pub const ViewOffset = struct {
    /// Identifies a private history viewport request.
    pub const tag = [4]u8{ 'H', 'S', version, 24 };
    /// Big-endian row offset from the latest retained output.
    pub const Bytes = [2]u8;
};

/// Identifies a resize request on an attachment.
pub const resize_tag = [4]u8{ 'H', 'S', version, 5 };
/// Identifies a control receipt on an attachment.
pub const result_tag = [4]u8{ 'H', 'S', version, 4 };
/// Control header: tag, attachment ID, payload length.
pub const RequestBytes = [14]u8;
/// Control result: tag, attachment ID, outcome code.
pub const ResultBytes = [13]u8;

/// One complete request, always fenced to its sending attachment.
pub const Request = struct {
    kind: Kind,
    attachment: u64,
    length: u16,

    /// Control kinds sharing a bounded, attachment-fenced envelope.
    pub const Kind = enum { input, resize, paste, view };

    /// Encodes a header before the payload; it never copies the payload.
    pub fn encode(self: Request) RequestBytes {
        var bytes: RequestBytes = undefined;
        bytes[0..4].* = switch (self.kind) {
            .input => input_tag,
            .resize => resize_tag,
            .paste => paste_tag,
            .view => ViewOffset.tag,
        };
        std.mem.writeInt(u64, bytes[4..12], self.attachment, .big);
        std.mem.writeInt(u16, bytes[12..14], self.length, .big);
        return bytes;
    }

    /// Rejects stale attachments and invalid payload lengths before mutation.
    pub fn decode(bytes: *const RequestBytes, attachment: u64) !Request {
        const kind: Kind = if (std.mem.eql(u8, bytes[0..4], &input_tag))
            .input
        else if (std.mem.eql(u8, bytes[0..4], &resize_tag))
            .resize
        else if (std.mem.eql(u8, bytes[0..4], &paste_tag))
            .paste
        else if (std.mem.eql(u8, bytes[0..4], &ViewOffset.tag))
            .view
        else
            return error.InvalidRequestFrame;
        const id = std.mem.readInt(u64, bytes[4..12], .big);
        const length = std.mem.readInt(u16, bytes[12..14], .big);
        if (id == 0 or id != attachment) return error.InvalidRequestFrame;
        switch (kind) {
            .input => if (length == 0 or length > max_input_bytes) return error.InvalidRequestFrame,
            .resize => if (length != @sizeOf(Size.Bytes)) return error.InvalidRequestFrame,
            .paste => if (length == 0 or length > Paste.max_bytes) return error.InvalidRequestFrame,
            .view => if (length != @sizeOf(ViewOffset.Bytes)) return error.InvalidRequestFrame,
        }
        return .{ .kind = kind, .attachment = id, .length = length };
    }
};

/// Canonical row/column dimensions; zero and over-budget values are rejected by the server.
pub const Size = struct {
    rows: u16,
    cols: u16,

    /// Only two big-endian integers, in row/column order.
    pub const Bytes = [4]u8;

    /// Encodes the fixed-width resize payload.
    pub fn encode(self: Size) Bytes {
        var bytes: Bytes = undefined;
        std.mem.writeInt(u16, bytes[0..2], self.rows, .big);
        std.mem.writeInt(u16, bytes[2..4], self.cols, .big);
        return bytes;
    }

    /// Decodes a size from the already length-checked payload.
    pub fn decode(bytes: *const Bytes) Size {
        return .{ .rows = std.mem.readInt(u16, bytes[0..2], .big), .cols = std.mem.readInt(u16, bytes[2..4], .big) };
    }
};

/// An accepted input was queued; an accepted resize applied to PTY and VT.
pub const ControlResult = enum(u8) {
    accepted = 0,
    busy = 1,
    closed = 2,
    invalid_size = 3,
    failed = 4,
    paste_disabled = 5,
    invalid_paste = 6,
    history_unavailable = 7,

    /// Encodes the admission outcome for exactly one attachment.
    pub fn encode(self: ControlResult, attachment: u64) ResultBytes {
        var bytes: ResultBytes = undefined;
        bytes[0..4].* = result_tag;
        std.mem.writeInt(u64, bytes[4..12], attachment, .big);
        bytes[12] = @backingInt(self);
        return bytes;
    }

    /// Rejects malformed receipts and receipts for a different attachment.
    pub fn decode(bytes: *const ResultBytes, attachment: u64) !ControlResult {
        if (!std.mem.eql(u8, bytes[0..4], &result_tag) or
            attachment == 0 or std.mem.readInt(u64, bytes[4..12], .big) != attachment)
            return error.InvalidControlResult;
        return switch (bytes[12]) {
            0 => .accepted,
            1 => .busy,
            2 => .closed,
            3 => .invalid_size,
            4 => .failed,
            5 => .paste_disabled,
            6 => .invalid_paste,
            7 => .history_unavailable,
            else => error.InvalidControlResult,
        };
    }
};

test "input headers and acknowledgments reject stale attachments and over-budget data" {
    var bytes = (Request{ .kind = .input, .attachment = 4, .length = max_input_bytes }).encode();
    try std.testing.expectEqual(@as(u16, max_input_bytes), (try Request.decode(&bytes, 4)).length);
    try std.testing.expectError(error.InvalidRequestFrame, Request.decode(&bytes, 5));
    std.mem.writeInt(u16, bytes[12..14], max_input_bytes + 1, .big);
    try std.testing.expectError(error.InvalidRequestFrame, Request.decode(&bytes, 4));
    const ack = ControlResult.accepted.encode(4);
    try std.testing.expectEqual(ControlResult.accepted, try ControlResult.decode(&ack, 4));
    try std.testing.expectError(error.InvalidControlResult, ControlResult.decode(&ack, 5));
}

test "paste has its own bounded request and accepts only literal text" {
    var bytes = (Request{ .kind = .paste, .attachment = 4, .length = Paste.max_bytes }).encode();
    try std.testing.expectEqual(Request.Kind.paste, (try Request.decode(&bytes, 4)).kind);
    std.mem.writeInt(u16, bytes[12..14], Paste.max_bytes + 1, .big);
    try std.testing.expectError(error.InvalidRequestFrame, Request.decode(&bytes, 4));
    try std.testing.expect(Paste.valid("ا\ntext\tmore\r"));
    try std.testing.expect(!Paste.valid("abc" ++ Paste.end ++ "more\n"));
    try std.testing.expect(!Paste.valid("a\x1dd"));
    try std.testing.expect(!Paste.valid("\xff"));
}

test "resize shares attachment fencing but requires exactly one size payload" {
    var bytes = (Request{ .kind = .resize, .attachment = 4, .length = @sizeOf(Size.Bytes) }).encode();
    try std.testing.expectEqual(Request.Kind.resize, (try Request.decode(&bytes, 4)).kind);
    try std.testing.expectError(error.InvalidRequestFrame, Request.decode(&bytes, 5));
    bytes[13] = 3;
    try std.testing.expectError(error.InvalidRequestFrame, Request.decode(&bytes, 4));
    const payload = (Size{ .rows = 5, .cols = 40 }).encode();
    try std.testing.expectEqual(Size{ .rows = 5, .cols = 40 }, Size.decode(&payload));
}

test "unsupported geometry and untrusted lengths are rejected" {
    var header = (Header{ .attachment = 1, .revision = 3, .rows = 2, .cols = 2, .cursor_row = 0, .cursor_col = 0, .cursor_visible = true, .length = 4 }).encode();
    try std.testing.expectEqual(@as(usize, 4), (try Header.decode(&header)).cellCount());
    std.mem.writeInt(u32, header[20..24], max_body + 1, .big);
    try std.testing.expectError(error.InvalidSnapshot, Header.decode(&header));
    try std.testing.expectError(error.InvalidSnapshot, gridCellCount(max_axis, max_axis));
}

test "cells reject controls, truncated clusters and trailing cells" {
    const geometry: Header = .{ .attachment = 1, .revision = 3, .rows = 1, .cols = 2, .cursor_row = 0, .cursor_col = 0, .cursor_visible = true, .length = 4 };
    try validate(geometry, "\x02\xc3\xa9\xff");
    try std.testing.expectError(error.InvalidSnapshot, validate(geometry, "\x01\x1b\x00\x00"));
    try std.testing.expectError(error.InvalidSnapshot, validate(geometry, "\x03abc"));
    try std.testing.expectError(error.InvalidSnapshot, validate(geometry, "\x00\x00\x00\x00"));
    var cells = Cells{ .remaining = "\x04abc" };
    try std.testing.expectError(error.InvalidSnapshot, cells.next());
}

test "snapshot cursor flags preserve visibility, shape and blink independently" {
    for (std.enums.values(CursorShape)) |shape| {
        for ([_]bool{ false, true }) |blink| {
            const header: Header = .{
                .attachment = 1,
                .revision = 2,
                .length = 1,
                .rows = 1,
                .cols = 1,
                .cursor_row = 0,
                .cursor_col = 0,
                .cursor_visible = !blink,
                .cursor_shape = shape,
                .cursor_blink = blink,
            };
            var bytes = header.encode();
            try std.testing.expectEqual(header, try Header.decode(&bytes));
            bytes[32] |= 64;
            try std.testing.expectError(error.InvalidSnapshot, Header.decode(&bytes));
        }
    }
}

test "snapshot history cannot claim primary rows on an alternate screen" {
    var header: Header = .{
        .attachment = 1,
        .revision = 1,
        .length = 1,
        .rows = 1,
        .cols = 1,
        .cursor_row = 0,
        .cursor_col = 0,
        .cursor_visible = false,
        .alternate_screen = true,
    };
    try std.testing.expectEqual(header, try Header.decode(&header.encode()));
    header.history_available = true;
    try std.testing.expectError(error.InvalidSnapshot, Header.decode(&header.encode()));
    header.alternate_screen = false;
    header.history_offset = 1;
    try std.testing.expectEqual(header, try Header.decode(&header.encode()));
    header.history_available = false;
    try std.testing.expectError(error.InvalidSnapshot, Header.decode(&header.encode()));
}

test "admit the full Howl grid without removing the cell or byte bound" {
    try std.testing.expectEqual(@as(usize, 45 * 213), try gridCellCount(45, 213));
    try std.testing.expectEqual(@as(usize, max_cells), try gridCellCount(64, 256));
    try std.testing.expectError(error.InvalidSnapshot, gridCellCount(65, 256));
    try std.testing.expectError(error.InvalidSnapshot, gridCellCount(1, max_axis + 1));
    const size = (Size{ .rows = 45, .cols = 213 }).encode();
    try std.testing.expectEqual(Size{ .rows = 45, .cols = 213 }, Size.decode(&size));
}

test "styles are bounded and validated without changing plain-text output" {
    const style: Style = .{ .fg = .indexed(123), .bg = .rgb(0x112233), .flags = 17 };
    var body = style.encode() ++ "\x01x\x00".*;
    const header: Header = .{ .attachment = 1, .revision = 1, .rows = 1, .cols = 2, .cursor_row = 0, .cursor_col = 0, .cursor_visible = true, .length = body.len };
    var cells: Cells = .{ .remaining = &body };
    try std.testing.expectEqualStrings("x", (try cells.next()).text);
    try std.testing.expectEqual(style, cells.style);
    try std.testing.expect((try cells.next()) == .blank);
    try std.testing.expectEqual(style, cells.style);
    var buffer: [8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try writeRows(header, &body, &out);
    try std.testing.expectEqualStrings("x\n", out.buffered());
    cells = .{ .remaining = body[0..9] };
    try std.testing.expectError(error.InvalidSnapshot, cells.next());
    body[1] = 64;
    try std.testing.expectError(error.InvalidSnapshot, validate(header, &body));
    body[1] = 0;
    body[2] = 128;
    try std.testing.expectError(error.InvalidSnapshot, validate(header, &body));
    body[2] = 0;
    body[10] = 255;
    try std.testing.expectError(error.InvalidSnapshot, validate(header, &body));
}

/// Validates grid dimensions before the sender or receiver allocates a body.
pub fn gridCellCount(rows: u16, cols: u16) !usize {
    const count = @as(usize, rows) * cols;
    if (rows == 0 or cols == 0 or rows > max_axis or cols > max_axis or count > max_cells)
        return error.InvalidSnapshot;
    return count;
}

/// Cursor shape values in the snapshot flags, independent of VT layout.
pub const CursorShape = enum(u2) { block = 0, underline = 1, bar = 2, none = 3 };

/// Coherent visible geometry and metadata for one captured VT cut.
pub const Header = struct {
    attachment: u64,
    revision: u64,
    rows: u16,
    cols: u16,
    cursor_row: u16,
    cursor_col: u16,
    cursor_visible: bool,
    cursor_shape: CursorShape = .block,
    cursor_blink: bool = true,
    alternate_screen: bool = false,
    history_available: bool = false,
    history_offset: u16 = 0,
    length: u32,

    /// Encodes big-endian fields without exposing the Zig struct layout.
    pub fn encode(self: Header) HeaderBytes {
        var bytes: HeaderBytes = undefined;
        bytes[0..4].* = snapshot_tag;
        std.mem.writeInt(u64, bytes[4..12], self.attachment, .big);
        std.mem.writeInt(u64, bytes[12..20], self.revision, .big);
        std.mem.writeInt(u32, bytes[20..24], self.length, .big);
        std.mem.writeInt(u16, bytes[24..26], self.rows, .big);
        std.mem.writeInt(u16, bytes[26..28], self.cols, .big);
        std.mem.writeInt(u16, bytes[28..30], self.cursor_row, .big);
        std.mem.writeInt(u16, bytes[30..32], self.cursor_col, .big);
        // Cursor visibility, shape and blink, then the active bank and history availability.
        bytes[32] = @as(u8, @intFromBool(self.cursor_visible)) |
            (@as(u8, @backingInt(self.cursor_shape)) << 1) |
            (@as(u8, @intFromBool(self.cursor_blink)) << 3) |
            (@as(u8, @intFromBool(self.alternate_screen)) << 4) |
            (@as(u8, @intFromBool(self.history_available)) << 5);
        std.mem.writeInt(u16, bytes[33..35], self.history_offset, .big);
        return bytes;
    }

    /// Decodes and checks the entire header before a payload can be allocated.
    pub fn decode(bytes: *const HeaderBytes) !Header {
        if (!std.mem.eql(u8, bytes[0..4], &snapshot_tag) or bytes[32] & 0xc0 != 0) return error.InvalidSnapshot;
        const header: Header = .{
            .attachment = std.mem.readInt(u64, bytes[4..12], .big),
            .revision = std.mem.readInt(u64, bytes[12..20], .big),
            .length = std.mem.readInt(u32, bytes[20..24], .big),
            .rows = std.mem.readInt(u16, bytes[24..26], .big),
            .cols = std.mem.readInt(u16, bytes[26..28], .big),
            .cursor_row = std.mem.readInt(u16, bytes[28..30], .big),
            .cursor_col = std.mem.readInt(u16, bytes[30..32], .big),
            .cursor_visible = bytes[32] & 1 != 0,
            .cursor_shape = @fromBackingInt(@as(u2, @truncate(bytes[32] >> 1))),
            .cursor_blink = bytes[32] & 8 != 0,
            .alternate_screen = bytes[32] & 16 != 0,
            .history_available = bytes[32] & 32 != 0,
            .history_offset = std.mem.readInt(u16, bytes[33..35], .big),
        };
        const count = try gridCellCount(header.rows, header.cols);
        if (header.attachment == 0 or header.cursor_row >= header.rows or header.cursor_col >= header.cols or
            header.length < count or header.length > count * max_cell_bytes or
            header.history_offset > Scrollback.max_lines or
            (header.alternate_screen and header.history_available) or
            (header.history_offset != 0 and (!header.history_available or header.cursor_visible))) return error.InvalidSnapshot;
        return header;
    }

    /// Number of cells in an already validated header.
    pub fn cellCount(self: Header) usize {
        return @as(usize, self.rows) * self.cols;
    }
};

/// A terminal color retains its default/indexed identity or carries opaque RGB.
pub const Color = enum(u32) {
    default = 0,
    _,

    /// Preserves an index in the host terminal palette.
    pub fn indexed(index: u8) Color {
        return @fromBackingInt(@intCast(1 + @as(u32, index)));
    }

    /// Preserves the three RGB channels.
    pub fn rgb(value: u24) Color {
        return @fromBackingInt(@intCast(0x1000000 + @as(u32, value)));
    }

    fn decode(value: u32) !Color {
        switch (value) {
            0...256, 0x1000000...0x1ffffff => return @fromBackingInt(@intCast(value)),
            else => return error.InvalidSnapshot,
        }
    }
};

/// An optional run change before a cell. The default style starts each snapshot.
pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    /// Explicit SGR subset: bold, dim, italic, underline, reverse, strike.
    flags: u6 = 0,
    const marker = 254;
    const Bytes = [10]u8;

    /// Encodes the style marker and its fixed-size fields.
    pub fn encode(self: Style) Bytes {
        var bytes: Bytes = .{ marker, self.flags } ++ @as([8]u8, @splat(0));
        std.mem.writeInt(u32, bytes[2..6], @backingInt(self.fg), .big);
        std.mem.writeInt(u32, bytes[6..10], @backingInt(self.bg), .big);
        return bytes;
    }

    fn decode(bytes: *const Bytes) !Style {
        if (bytes[1] > 63) return error.InvalidSnapshot;
        return .{
            .fg = try Color.decode(std.mem.readInt(u32, bytes[2..6], .big)),
            .bg = try Color.decode(std.mem.readInt(u32, bytes[6..10], .big)),
            .flags = @intCast(bytes[1]),
        };
    }
};

/// One cell in row-major order; continuation occupies a cell but emits no text.
pub const Cell = union(enum) { blank, continuation, text: []const u8 };

/// Decodes cells and retains the current style across rows.
pub const Cells = struct {
    remaining: []const u8,
    style: Style = .{},

    /// Reads one cell and rejects invalid UTF-8 and terminal control scalars.
    pub fn next(self: *Cells) !Cell {
        if (self.remaining.len != 0 and self.remaining[0] == Style.marker) {
            if (self.remaining.len < @sizeOf(Style.Bytes) + 1) return error.InvalidSnapshot;
            self.style = try Style.decode(self.remaining[0..@sizeOf(Style.Bytes)]);
            self.remaining = self.remaining[@sizeOf(Style.Bytes)..];
            if (self.remaining[0] == 255) return error.InvalidSnapshot;
        }
        if (self.remaining.len == 0) return error.InvalidSnapshot;
        const len = self.remaining[0];
        self.remaining = self.remaining[1..];
        if (len == 0) return .blank;
        if (len == 255) return .continuation;
        if (len > max_cluster_bytes or len > self.remaining.len) return error.InvalidSnapshot;
        const text = self.remaining[0..len];
        const utf8 = std.unicode.Utf8View.init(text) catch return error.InvalidSnapshot;
        var points = utf8.iterator();
        while (points.nextCodepoint()) |scalar| if (!safeScalar(scalar)) return error.InvalidSnapshot;
        self.remaining = self.remaining[len..];
        return .{ .text = text };
    }
};

/// Checks exact cell count and rejects any trailing byte before rendering.
pub fn validate(header: Header, body: []const u8) !void {
    if (body.len != header.length) return error.InvalidSnapshot;
    var cells: Cells = .{ .remaining = body };
    for (0..header.cellCount()) |_| {
        // zig-audit: acknowledge discard
        // reason: We check every cell here, before making any snapshot bytes visible.
        _ = try cells.next();
    }
    if (cells.remaining.len != 0) return error.InvalidSnapshot;
}

/// Excludes terminal controls and bidi formatting controls from the text view.
pub fn safeScalar(scalar: u21) bool {
    return switch (scalar) {
        0...31, 127...159, 0x202A...0x202E, 0x2066...0x2069 => false,
        else => true,
    };
}

/// Writes the validated view as plain text without trailing blank cells.
pub fn writeRows(header: Header, body: []const u8, out: *std.Io.Writer) !void {
    try validate(header, body);
    var cells: Cells = .{ .remaining = body };
    for (0..header.rows) |_| {
        var blanks: usize = 0;
        for (0..header.cols) |_| switch (try cells.next()) {
            .blank => blanks += 1,
            .continuation => {},
            .text => |text| {
                try out.splatByteAll(' ', blanks);
                blanks = 0;
                try out.writeAll(text);
            },
        };
        try out.writeByte('\n');
    }
}

/// Bounded one-shot server inventory, separate from terminal attachments.
pub const Inventory = struct {
    /// One-shot inventory request tag.
    pub const request = [4]u8{ 'H', 'S', version, 12 };
    const reply = [4]u8{ 'H', 'S', version, 13 };
    /// Reply tag and big-endian payload length.
    pub const ReplyHeader = [8]u8;
    /// Maximum session rows inside a single server inventory.
    pub const max_sessions = 16;
    /// Maximum terminal rows within one session.
    pub const max_terminals = 16;
    const max_name = 32;
    /// Byte budget for each plain-text caption.
    pub const max_caption = 96;
    const max_inventory_body = 1 + max_sessions * (2 + max_name + max_terminals * (9 + max_caption));

    /// A shared manual chip caption, empty when the VT supplies the title.
    pub const Caption = struct {
        bytes: [max_caption]u8 = undefined,
        len: u8 = 0,

        /// Rejects overflowing, malformed, and non-display text.
        pub fn parse(text: []const u8) !Caption {
            if (!validCaption(text)) return error.InvalidCaption;
            var value: Caption = .{ .len = @intCast(text.len) };
            @memcpy(value.bytes[0..text.len], text);
            return value;
        }

        /// Bounded text owned by this record.
        pub fn slice(self: *const Caption) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    fn validCaption(text: []const u8) bool {
        if (text.len > max_caption) return false;
        const view = std.unicode.Utf8View.init(text) catch return false;
        var points = view.iterator();
        while (points.nextCodepoint()) |point| if (!safeScalar(point)) return false;
        return true;
    }

    /// Copies a VT title as bounded display text without a second retained title.
    pub fn vtCaption(title: []const u8, buffer: *[max_caption]u8) []const u8 {
        const view = std.unicode.Utf8View.init(title) catch return "";
        var points = view.iterator();
        var count: usize = 0;
        while (points.nextCodepointSlice()) |part| {
            if (!safeScalar(std.unicode.utf8Decode(part) catch break)) continue;
            if (part.len > buffer.len - count) break;
            @memcpy(buffer[count..][0..part.len], part);
            count += part.len;
        }
        return buffer[0..count];
    }

    /// The byte count covers the entire bounded metadata payload.
    pub fn header(length: usize) ReplyHeader {
        std.debug.assert(length > 0 and length <= max_inventory_body);
        var bytes: ReplyHeader = undefined;
        bytes[0..4].* = reply;
        std.mem.writeInt(u32, bytes[4..8], @intCast(length), .big);
        return bytes;
    }

    /// Rejects unexpected types and unbounded sizes before allocation.
    pub fn decodeLength(bytes: *const ReplyHeader) !usize {
        if (!std.mem.eql(u8, bytes[0..4], &reply)) return error.InvalidInventory;
        const length = std.mem.readInt(u32, bytes[4..8], .big);
        if (length == 0 or length > max_inventory_body) return error.InvalidInventory;
        return length;
    }

    /// Selects an overview, names, or the terminal rows in one named session.
    pub const View = union(enum) { all, sessions, terminals: []const u8 };

    /// A terminal's stable ID and borrowed display caption.
    pub const Item = struct { id: u64, caption: []const u8 };
    /// A named session with terminal rows in server order.
    pub const Session = struct {
        name: []const u8,
        items: [max_terminals]Item = undefined,
        count: u8,

        /// Borrows only the initialized prefix.
        pub fn terminals(self: *const Session) []const Item {
            return self.items[0..self.count];
        }
    };
    /// A validated inventory whose text borrows its original wire bytes.
    pub const Catalog = struct {
        items: [max_sessions]Session = undefined,
        count: u8,

        /// Borrows only the initialized prefix.
        pub fn sessions(self: *const Catalog) []const Session {
            return self.items[0..self.count];
        }
    };

    /// Decodes one entire frame before any consumer can display it.
    pub fn decode(bytes: []const u8) !Catalog {
        var remaining = bytes;
        const count = (try take(&remaining, 1))[0];
        if (count > max_sessions) return error.InvalidInventory;
        var result: Catalog = .{ .count = count };
        for (0..count) |index| {
            const name_len = (try take(&remaining, 1))[0];
            if (name_len == 0 or name_len > max_name) return error.InvalidInventory;
            const name = try take(&remaining, name_len);
            for (name) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidInventory;
            }
            for (result.items[0..index]) |prior| {
                if (std.mem.eql(u8, prior.name, name)) return error.InvalidInventory;
            }
            const terminal_count = (try take(&remaining, 1))[0];
            if (terminal_count > max_terminals) return error.InvalidInventory;
            const session = &result.items[index];
            session.* = .{ .name = name, .count = terminal_count };
            for (0..terminal_count) |item_index| {
                const id = std.mem.readInt(u64, (try take(&remaining, 8))[0..8], .big);
                if (id == 0) return error.InvalidInventory;
                for (session.items[0..item_index]) |prior| if (prior.id == id) return error.InvalidInventory;
                const caption_len = (try take(&remaining, 1))[0];
                const caption = try take(&remaining, caption_len);
                if (!validCaption(caption)) return error.InvalidInventory;
                session.items[item_index] = .{ .id = id, .caption = caption };
            }
        }
        if (remaining.len != 0) return error.InvalidInventory;
        return result;
    }

    /// Validates the entire payload before making any of it visible.
    pub fn write(body: []const u8, view: View, out: *std.Io.Writer) !void {
        const catalog = try decode(body);
        var found = view != .terminals;
        for (catalog.sessions()) |*session| {
            if (view != .terminals) try out.print("{s}\n", .{session.name});
            const selected = view == .all or (view == .terminals and std.mem.eql(u8, view.terminals, session.name));
            if (!selected) continue;
            found = true;
            for (session.terminals(), 1..) |item, index| {
                if (item.caption.len == 0)
                    try out.print("  {d}  term{d}\n", .{ item.id, index })
                else
                    try out.print("  {d}  {d} · {s}\n", .{ item.id, index, item.caption });
            }
        }
        if (!found) return error.SessionMissing;
    }

    fn take(body: *[]const u8, count: usize) ![]const u8 {
        if (count > body.len) return error.InvalidInventory;
        const bytes = body.*[0..count];
        body.* = body.*[count..];
        return bytes;
    }
};

test "inventory rejects truncated and unsafe metadata before writing anything" {
    var buf: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const missing_caption = [_]u8{ 1, 1, 's', 1, 0, 0, 0, 0, 0, 0, 0, 9, 2, 'x' };
    try std.testing.expectError(error.InvalidInventory, Inventory.write(&missing_caption, .all, &out));
    try std.testing.expectEqual(@as(usize, 0), out.end);
    const unsafe = [_]u8{ 1, 1, 's', 1, 0, 0, 0, 0, 0, 0, 0, 9, 1, 27 };
    try std.testing.expectError(error.InvalidInventory, Inventory.write(&unsafe, .all, &out));
    try std.testing.expectEqual(@as(usize, 0), out.end);
    const duplicate = [_]u8{ 1, 1, 's', 2, 0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0, 0, 9, 0 };
    try std.testing.expectError(error.InvalidInventory, Inventory.write(&duplicate, .all, &out));
    try std.testing.expectEqual(@as(usize, 0), out.end);
    const plain = [_]u8{ 1, 1, 's', 1, 0, 0, 0, 0, 0, 0, 0, 9, 0 };
    try Inventory.write(&plain, .all, &out);
    try std.testing.expectEqualStrings("s\n  9  term1\n", out.buffered());
}
