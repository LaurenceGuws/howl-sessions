//! Linux host entry point for attach, watch and drive.
const std = @import("std");
const Client = @import("session_client");
const Drive = @import("Drive.zig");
const Hopward = @import("hopward");
const RouteConfig = @import("RouteConfig.zig");
const Socket = Client.Socket;

/// The direct, Unix, and caller-owned named transports are explicit choices.
pub const Address = union(enum) {
    tcp: struct { host: []const u8, port: u64 },
    route: struct { name: []const u8, config: []const u8, ssh_config: ?[]const u8 },
    unix: []const u8,
    local: []const u8,
};

/// Connects once and owns the transport until the chosen attach mode returns.
pub fn attach(init: std.process.Init, address: Address, input: ?[]const u8, resize: ?[]const u8, watch: bool, drive: bool, out: *std.Io.Writer) !void {
    const action: Client.Action = if (resize) |size| blk: {
        const x = std.mem.indexOfScalar(u8, size, 'x') orelse return error.InvalidTerminalSize;
        const rows = std.fmt.parseUnsigned(u16, size[0..x], 10) catch return error.InvalidTerminalSize;
        const cols = std.fmt.parseUnsigned(u16, size[x + 1 ..], 10) catch return error.InvalidTerminalSize;
        if (rows == 0 or cols == 0) return error.InvalidTerminalSize;
        break :blk .{ .resize = .{ .rows = rows, .cols = cols } };
    } else if (input) |bytes| .{ .input = bytes } else .observe;
    if (action == .input and (action.input.len == 0 or action.input.len > Client.Wire.max_input_bytes))
        return error.InvalidInputSize;
    switch (address) {
        .route => |route| {
            const plan = try RouteConfig.read(init.io, route.config);
            const deadline = try Socket.Deadline.start(3000);
            var connection = try Hopward.Connection.open(init.io, &plan, route.name, route.ssh_config);
            defer connection.close(init.io);
            return run(init, connection.descriptor(), deadline, action, watch, drive, out);
        },
        .tcp => |direct| {
            if (direct.port == 0 or direct.port > std.math.maxInt(u16)) return error.InvalidPort;
            const ip = std.Io.net.Ip4Address.parse(direct.host, @intCast(direct.port)) catch return error.InvalidAddress;
            return runEndpoint(init, .{ .tcp = ip }, action, watch, drive, out);
        },
        .unix => |path| return runEndpoint(init, .{ .unix = try Socket.Path.parse(path) }, action, watch, drive, out),
        .local => |name| return runEndpoint(init, .{ .unix = try Socket.localSessionPath(init.environ_map.get("XDG_RUNTIME_DIR"), name) }, action, watch, drive, out),
    }
}

fn runEndpoint(init: std.process.Init, endpoint: Socket.Endpoint, action: Client.Action, watch: bool, drive: bool, out: *std.Io.Writer) !void {
    const deadline = try Socket.Deadline.start(3000);
    const fd = try Client.connect(endpoint, deadline);
    defer Socket.close(fd);
    return run(init, fd, deadline, action, watch, drive, out);
}

fn run(init: std.process.Init, fd: std.os.linux.fd_t, deadline: Socket.Deadline, action: Client.Action, watch: bool, drive: bool, out: *std.Io.Writer) !void {
    if (drive) return Drive.run(init, fd, deadline);
    const allocator = init.gpa;
    if (watch) {
        var stream = try Client.Watch.open(fd, deadline);
        while (try stream.next(allocator)) |snapshot| {
            defer snapshot.deinit(allocator);
            try writeSnapshot(snapshot, out);
            try out.flush();
            try stream.acknowledge();
        }
        return;
    }
    const snapshot = try Client.attach(allocator, fd, action, deadline);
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
