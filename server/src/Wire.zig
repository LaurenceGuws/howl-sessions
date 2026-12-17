//! Bounded text-view baseline. Explicit wire bytes; no native VT layouts.
const std = @import("std");

/// Version six also admits a duplex input attachment.
pub const attach = [4]u8{ 'H', 'S', 6, 1 };
/// Identifies a snapshot on an attachment.
pub const snapshot_tag = [4]u8{ 'H', 'S', 6, 2 };
/// Requests a change-driven stream rather than a one-shot attach.
pub const watch = [4]u8{ 'H', 'S', 6, 6 };
/// Requests watch credit and a separate input-admission lane on one socket.
pub const drive = [4]u8{ 'H', 'S', 6, 8 };
/// Local named-session management uses a separate hello, not an attachment.
pub const manage_status = [4]u8{ 'H', 'S', 6, 9 };
/// Stops only the named server on the authenticated Unix connection.
pub const manage_stop = [4]u8{ 'H', 'S', 6, 10 };
/// One receipt; for stop it means the request was accepted.
pub const manage_ack = [4]u8{ 'H', 'S', 6, 11 };
/// Tags used to choose the next bounded message length on a drive socket.
pub const seen_tag = [4]u8{ 'H', 'S', 6, 7 };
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

/// Limits for the first full-view protocol.
pub const max_axis = 512;
/// Limits retained and encoded work per snapshot.
pub const max_cells = 4096;
/// At most 24 UTF-8 scalars in a VT cell.
pub const max_cluster_bytes = 96;
const max_body = max_cells * (1 + max_cluster_bytes);
/// Tag, identity, revision, length, geometry and cursor.
pub const HeaderBytes = [33]u8;

/// Bound for one raw terminal input submission.
pub const max_input_bytes = 4096;
/// Identifies an input request on an attachment.
pub const input_tag = [4]u8{ 'H', 'S', 6, 3 };
const resize_tag = [4]u8{ 'H', 'S', 6, 5 };
/// Identifies a control receipt on an attachment.
pub const result_tag = [4]u8{ 'H', 'S', 6, 4 };
/// Control header: tag, attachment ID, payload length.
pub const RequestBytes = [14]u8;
/// Input result: tag, attachment ID, outcome code.
pub const ResultBytes = [13]u8;

/// One complete request, always fenced to its sending attachment.
pub const Request = struct {
    kind: Kind,
    attachment: u64,
    length: u16,

    /// Control kinds sharing a bounded, attachment-fenced envelope.
    pub const Kind = enum { input, resize };

    /// Encodes a header before the payload; it never copies the payload.
    pub fn encode(self: Request) RequestBytes {
        var bytes: RequestBytes = undefined;
        bytes[0..4].* = switch (self.kind) {
            .input => input_tag,
            .resize => resize_tag,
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
        else
            return error.InvalidRequestFrame;
        const id = std.mem.readInt(u64, bytes[4..12], .big);
        const length = std.mem.readInt(u16, bytes[12..14], .big);
        if (id == 0 or id != attachment) return error.InvalidRequestFrame;
        switch (kind) {
            .input => if (length == 0 or length > max_input_bytes) return error.InvalidRequestFrame,
            .resize => if (length != @sizeOf(Size.Bytes)) return error.InvalidRequestFrame,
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

/// Validates grid dimensions before the sender or receiver allocates a body.
pub fn gridCellCount(rows: u16, cols: u16) !usize {
    const count = @as(usize, rows) * cols;
    if (rows == 0 or cols == 0 or rows > max_axis or cols > max_axis or count > max_cells)
        return error.InvalidSnapshot;
    return count;
}

/// Coherent visible geometry and metadata for one captured VT cut.
pub const Header = struct {
    attachment: u64,
    revision: u64,
    rows: u16,
    cols: u16,
    cursor_row: u16,
    cursor_col: u16,
    cursor_visible: bool,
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
        bytes[32] = @intFromBool(self.cursor_visible);
        return bytes;
    }

    /// Decodes and checks the entire header before a payload can be allocated.
    pub fn decode(bytes: *const HeaderBytes) !Header {
        if (!std.mem.eql(u8, bytes[0..4], &snapshot_tag) or bytes[32] > 1) return error.InvalidSnapshot;
        const header: Header = .{
            .attachment = std.mem.readInt(u64, bytes[4..12], .big),
            .revision = std.mem.readInt(u64, bytes[12..20], .big),
            .length = std.mem.readInt(u32, bytes[20..24], .big),
            .rows = std.mem.readInt(u16, bytes[24..26], .big),
            .cols = std.mem.readInt(u16, bytes[26..28], .big),
            .cursor_row = std.mem.readInt(u16, bytes[28..30], .big),
            .cursor_col = std.mem.readInt(u16, bytes[30..32], .big),
            .cursor_visible = bytes[32] == 1,
        };
        const count = try gridCellCount(header.rows, header.cols);
        if (header.attachment == 0 or header.cursor_row >= header.rows or header.cursor_col >= header.cols or
            header.length < count or header.length > count * (1 + max_cluster_bytes)) return error.InvalidSnapshot;
        return header;
    }

    /// Number of cells in an already validated header.
    pub fn cellCount(self: Header) usize {
        return @as(usize, self.rows) * self.cols;
    }
};

/// One cell in row-major order; continuation occupies a cell but emits no text.
pub const Cell = union(enum) { blank, continuation, text: []const u8 };

/// Decodes one marker and its optional UTF-8 cluster at a time.
pub const Cells = struct {
    remaining: []const u8,

    /// Reads one cell and rejects invalid UTF-8 and terminal control scalars.
    pub fn next(self: *Cells) !Cell {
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
