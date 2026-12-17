//! Linux host entry point for attach, watch and drive.
const std = @import("std");
const Client = @import("session_client");
const Drive = @import("Drive.zig");
const Hopward = @import("hopward");
const Config = @import("Config.zig");
const Socket = Client.Socket;

/// Local sockets and caller-owned remote routes have different cleanup owners.
pub const Address = union(enum) {
    local: Socket.Endpoint,
    remote: struct { name: []const u8, config: []const u8, ssh_config: ?[]const u8 },
};

/// Choose a single one-shot action, a read-only watch, or duplex drive.
pub const Mode = union(enum) { once: Client.Action, watch, drive, inventory };

/// Connects once and owns the transport until the chosen attach mode returns.
pub fn attach(init: std.process.Init, address: Address, mode: Mode, out: *std.Io.Writer) !void {
    if (mode == .once and mode.once == .input and
        (mode.once.input.len == 0 or mode.once.input.len > Client.Protocol.max_input_bytes)) return error.InvalidInputSize;
    switch (address) {
        .local => |endpoint| {
            const deadline = try Socket.Deadline.start(3000);
            const fd = try Client.connect(endpoint, deadline);
            defer Socket.close(fd);
            return run(init, fd, deadline, mode, out);
        },
        .remote => |remote| {
            const plan = try Config.read(init.io, remote.config);
            const deadline = try Socket.Deadline.start(3000);
            var connection = try Hopward.Connection.open(init.io, &plan, remote.name, remote.ssh_config);
            defer connection.close(init.io);
            return run(init, connection.descriptor(), deadline, mode, out);
        },
    }
}

fn run(init: std.process.Init, fd: std.os.linux.fd_t, deadline: Socket.Deadline, mode: Mode, out: *std.Io.Writer) !void {
    const allocator = init.gpa;
    switch (mode) {
        .drive => return Drive.run(init, fd, deadline),
        .inventory => return Client.writeInventory(allocator, fd, deadline, out),
        .watch => {
            var stream = try Client.Watch.open(fd, deadline);
            while (try stream.next(allocator)) |snapshot| {
                defer snapshot.deinit(allocator);
                try writeSnapshot(snapshot, out);
                try out.flush();
                try stream.acknowledge();
            }
        },
        .once => |action| {
            const snapshot = try Client.attach(allocator, fd, action, deadline);
            defer snapshot.deinit(allocator);
            try writeSnapshot(snapshot, out);
            switch (action) {
                .observe => {},
                .input => try out.writeAll("input queued\n"),
                .resize => |size| try out.print("resize applied {d}x{d}\n", .{ size.rows, size.cols }),
            }
        },
    }
}

fn writeSnapshot(snapshot: Client.Snapshot, out: *std.Io.Writer) !void {
    const header = snapshot.header;
    try out.print("attachment {d} revision {d} size {d}x{d} cursor {d},{d} visible={}\n", .{
        header.attachment, header.revision, header.rows, header.cols, header.cursor_row, header.cursor_col, header.cursor_visible,
    });
    try snapshot.write(out);
}
