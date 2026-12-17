//! Linux host entry point for attach, watch and drive.
const std = @import("std");
const Client = @import("Client.zig");
const Drive = @import("Drive.zig");

/// Dispatches a Linux client attach without access to server internals.
pub fn attach(init: std.process.Init, host: []const u8, port: u64, input: ?[]const u8, resize: ?[]const u8, watch: bool, drive: bool, out: *std.Io.Writer) !void {
    if (port == 0 or port > std.math.maxInt(u16)) return error.InvalidPort;
    const endpoint = std.Io.net.Ip4Address.parse(host, @intCast(port)) catch return error.InvalidAddress;
    const allocator = init.gpa;
    if (drive) return Drive.run(init, endpoint);
    if (watch) {
        var stream = try Client.Watch.open(endpoint);
        defer stream.deinit();
        while (try stream.next(allocator)) |snapshot| {
            defer snapshot.deinit(allocator);
            try writeSnapshot(snapshot, out);
            try out.flush();
            try stream.acknowledge();
        }
        return;
    }
    const action: Client.Action = if (resize) |size| blk: {
        const x = std.mem.indexOfScalar(u8, size, 'x') orelse return error.InvalidTerminalSize;
        const rows = std.fmt.parseUnsigned(u16, size[0..x], 10) catch return error.InvalidTerminalSize;
        const cols = std.fmt.parseUnsigned(u16, size[x + 1 ..], 10) catch return error.InvalidTerminalSize;
        if (rows == 0 or cols == 0) return error.InvalidTerminalSize;
        break :blk .{ .resize = .{ .rows = rows, .cols = cols } };
    } else if (input) |bytes| .{ .input = bytes } else .observe;
    const snapshot = try Client.attach(allocator, endpoint, action, 3000);
    defer snapshot.deinit(allocator);
    try writeSnapshot(snapshot, out);
    switch (action) {
        .observe => {},
        .input => try out.writeAll("input queued\n"),
        .resize => |size| try out.print("resize applied {d}x{d}\n", .{ size.rows, size.cols }),
    }
}

fn writeSnapshot(snapshot: Client.Snapshot, out: *std.Io.Writer) !void {
    const header = snapshot.header;
    try out.print("attachment {d} revision {d} size {d}x{d} cursor {d},{d} visible={}\n", .{
        header.attachment, header.revision, header.rows, header.cols, header.cursor_row, header.cursor_col, header.cursor_visible,
    });
    try snapshot.write(out);
}
