//! First read-only attach frame. Explicit bytes; no host structs on the wire.
const std = @import("std");

/// First supported development handshake and response tags.
pub const attach = [4]u8{ 'H', 'S', 1, 1 };
const snapshot_tag = [4]u8{ 'H', 'S', 1, 2 };
/// Number of printable cells in the current test view.
pub const row_bytes = 32;
/// Fixed-size snapshot: tag, attachment ID, revision, and one ASCII row.
pub const Frame = [20 + row_bytes]u8;

/// Decoded snapshot. It grants no input or resize rights.
pub const Snapshot = struct {
    attachment: u64,
    revision: u64,
    row: [row_bytes]u8,

    /// Copies a snapshot into its exact wire encoding.
    pub fn encode(self: Snapshot) Frame {
        var frame: Frame = undefined;
        frame[0..4].* = snapshot_tag;
        std.mem.writeInt(u64, frame[4..12], self.attachment, .big);
        std.mem.writeInt(u64, frame[12..20], self.revision, .big);
        frame[20..].* = self.row;
        return frame;
    }

    /// Rejects the wrong protocol and bytes unsafe to print to a terminal.
    pub fn decode(frame: *const Frame) !Snapshot {
        if (!std.mem.eql(u8, frame[0..4], &snapshot_tag)) return error.InvalidSnapshot;
        const attachment = std.mem.readInt(u64, frame[4..12], .big);
        if (attachment == 0) return error.InvalidSnapshot;
        for (frame[20..]) |byte| if (byte < 32 or byte > 126) return error.InvalidSnapshot;
        return .{
            .attachment = attachment,
            .revision = std.mem.readInt(u64, frame[12..20], .big),
            .row = frame[20..].*,
        };
    }
};
