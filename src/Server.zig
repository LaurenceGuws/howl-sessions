//! Single-terminal TCP server for the reconnect qualification. The peer only borrows a terminal:
//! an explicit attach request gets one owned, bounded ASCII snapshot.
const Server = @This();
const std = @import("std");
const linux = std.os.linux;
const Terminal = @import("session_terminal");
const Config = @import("session_config");

const Tcp = @import("session_tcp");
const Wire = @import("session_wire");
const handshake_ms = 3000;

const Peer = struct {
    fd: linux.fd_t,
    deadline: Tcp.Deadline,
    request: [Wire.attach.len]u8 = undefined,
    received: usize = 0,
    frame: ?Wire.Frame = null,
    sent: usize = 0,
};

terminal: *Terminal,
wake: Terminal.ChildWake,
listener: linux.fd_t,
address: linux.sockaddr.in,
peer: ?Peer = null,
last_attachment: u64 = 0,

/// Binds an explicit IPv4 address and port for a preexisting terminal.
/// Port zero asks the OS to choose a free port.
pub fn init(terminal: *Terminal, bind_address: std.Io.net.Ip4Address) !Server {
    const opened = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.SocketFailed;
    const listener: linux.fd_t = @intCast(opened);
    errdefer Tcp.close(listener);
    var address: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, bind_address.port),
        .addr = @bitCast(bind_address.bytes),
    };
    // zig-audit: acknowledge ptr_cast
    // reason: Linux expects a generic sockaddr pointer with the exact sockaddr.in storage and length passed here.
    const socket_address: *linux.sockaddr = @ptrCast(&address);
    if (linux.errno(linux.bind(listener, socket_address, @sizeOf(linux.sockaddr.in))) != .SUCCESS)
        return error.BindFailed;
    if (linux.errno(linux.listen(listener, 1)) != .SUCCESS) return error.ListenFailed;
    var address_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(listener, socket_address, &address_len)) != .SUCCESS or
        address_len != @sizeOf(linux.sockaddr.in)) return error.AddressFailed;
    return .{ .terminal = terminal, .wake = try Terminal.ChildWake.open(terminal), .listener = listener, .address = address };
}

/// Releases the sockets and wake source, never the terminal.
pub fn deinit(self: *Server) void {
    self.detach();
    Tcp.close(self.listener);
    self.wake.deinit();
    self.* = undefined;
}

/// Result of one service turn, including a caller-owned shutdown wake.
pub const Turn = enum { more, stop };

/// Reports the actual bound IPv4 endpoint, including the port selected by the OS.
pub fn endpoint(self: *const Server) std.Io.net.Ip4Address {
    return .{ .bytes = @bitCast(self.address.addr), .port = std.mem.bigToNative(u16, self.address.port) };
}

/// One bounded readiness turn. Terminal work does not require a socket event.
pub fn step(self: *Server, timeout_ms: i32, shutdown_fd: ?linux.fd_t) !Turn {
    var wait_ms = timeout_ms;
    if (self.peer) |peer| if (peer.frame == null) {
        const remaining = try peer.deadline.remaining();
        if (remaining == 0) {
            self.detach();
        } else {
            wait_ms = if (wait_ms < 0) remaining else @min(wait_ms, remaining);
        }
    };
    var fds = [_]linux.pollfd{
        try self.terminal.pollMaster(),
        .{ .fd = self.wake.fd, .events = linux.POLL.IN },
        .{ .fd = self.listener, .events = linux.POLL.IN },
        .{ .fd = -1, .events = 0 },
        .{ .fd = shutdown_fd orelse -1, .events = linux.POLL.IN },
    };
    if (self.peer) |peer| fds[3] = .{
        .fd = peer.fd,
        .events = linux.POLL.IN | (if (peer.frame != null and peer.sent != @sizeOf(Wire.Frame)) @as(i16, linux.POLL.OUT) else 0),
    };
    switch (linux.errno(linux.poll(&fds, fds.len, wait_ms))) {
        .SUCCESS => {},
        .INTR => return .more,
        else => return error.PollFailed,
    }

    if (fds[4].revents & linux.POLL.IN != 0) return .stop;
    if (fds[4].revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0)
        return error.ShutdownDescriptorFailed;
    try self.wake.service(self.terminal, fds[1].revents);
    try self.terminal.serviceMaster(fds[0].revents);
    if (self.peer) |peer| if (peer.frame == null and try peer.deadline.remaining() == 0) {
        self.detach();
    };
    self.servicePeer(fds[3].revents);

    const listening = fds[2].revents;
    if (listening & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0)
        return error.ListenerClosed;
    if (listening & linux.POLL.IN != 0) try self.accept();
    return .more;
}

fn accept(self: *Server) !void {
    const result = linux.accept4(self.listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .AGAIN, .INTR, .CONNABORTED => return,
        else => return error.AcceptFailed,
    }
    const fd: linux.fd_t = @intCast(result);
    if (self.peer != null) {
        Tcp.close(fd);
        return;
    }
    errdefer Tcp.close(fd);
    self.peer = .{ .fd = fd, .deadline = try Tcp.Deadline.start(handshake_ms) };
}

fn snapshot(self: *Server) ?Wire.Frame {
    self.last_attachment = std.math.add(u64, self.last_attachment, 1) catch return null;
    const observation = self.terminal.observation();
    const view = observation.semanticView(0);
    var row: [Wire.row_bytes]u8 = @splat(' ');
    for (0..@min(row.len, view.cols)) |index| {
        const scalar = view.cellAt(0, @intCast(index));
        row[index] = if (scalar == 0) ' ' else if (scalar >= 32 and scalar <= 126) @intCast(scalar) else '?';
    }
    return (Wire.Snapshot{
        .attachment = self.last_attachment,
        .revision = observation.semanticSequence(),
        .row = row,
    }).encode();
}

fn servicePeer(self: *Server, ready: i16) void {
    const peer = if (self.peer) |*peer| peer else return;
    if (ready & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) {
        self.detach();
        return;
    }
    if (ready & linux.POLL.IN != 0) {
        var unexpected: [1]u8 = undefined;
        const awaiting = peer.frame == null;
        const buffer = if (awaiting) peer.request[peer.received..] else &unexpected;
        const received = linux.recvfrom(peer.fd, buffer.ptr, buffer.len, 0, null, null);
        switch (linux.errno(received)) {
            .AGAIN, .INTR => {},
            .SUCCESS => {
                if (received == 0 or !awaiting) {
                    self.detach();
                    return;
                }
                peer.received += received;
                if (!std.mem.eql(u8, peer.request[0..peer.received], Wire.attach[0..peer.received])) {
                    self.detach();
                    return;
                }
                if (peer.received == Wire.attach.len) {
                    peer.frame = self.snapshot() orelse {
                        self.detach();
                        return;
                    };
                }
            },
            else => {
                self.detach();
                return;
            },
        }
    }
    if (ready & linux.POLL.OUT == 0) return;
    const frame = if (peer.frame) |*frame| frame else return;
    if (peer.sent == frame.len) return;
    const remaining = frame[peer.sent..];
    const sent = linux.sendto(peer.fd, remaining.ptr, remaining.len, linux.MSG.NOSIGNAL, null, 0);
    switch (linux.errno(sent)) {
        .SUCCESS => if (sent != 0) {
            peer.sent += sent;
        } else self.detach(),
        .AGAIN, .INTR => {},
        else => self.detach(),
    }
}

fn detach(self: *Server) void {
    if (self.peer) |peer| Tcp.close(peer.fd);
    self.peer = null;
}

test "loopback reconnect observes the same child after canonical progress while detached" {
    var terminal: Terminal = undefined;
    try terminal.start(std.testing.allocator, .{
        .executable = "/usr/bin/bash",
        .arguments = &.{
            "--noprofile", "--norc", "-c",
            \\set -eu
            \\/usr/bin/stty -echo
            \\printf 'before:%s;' "$$"
            \\IFS= read -r advance
            \\[[ $advance == advance ]] || exit 90
            \\printf '\r\033[2Kafter:%s;' "$$"
            \\IFS= read -r finish
            \\[[ $finish == finish ]] || exit 91
            \\exit 7
        },
        .environment = .empty,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .rows = 3,
        .cols = Wire.row_bytes,
    });
    defer terminal.deinit();

    const config = try Config.parse("return {listen={host='127.0.0.1',port=0}}");
    var loop = try Server.init(&terminal, config.listen);
    defer loop.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, std.mem.asBytes(&loop.address.addr));

    try waitForRow(&loop, "before:");
    {
        const invalid = try Tcp.connect(loop.endpoint());
        defer Tcp.close(invalid);
        try stepTest(&loop);
        try sendTest(invalid, &.{ 'H', 'S', 2, 1 });
        try stepTest(&loop);
        try std.testing.expect(loop.peer == null);
    }
    const before = blk: {
        const first = try Tcp.connect(loop.endpoint());
        defer Tcp.close(first);
        try stepTest(&loop);
        try sendTest(first, Wire.attach[0..2]);
        try stepTest(&loop);
        try std.testing.expect(loop.peer.?.frame == null);
        try sendTest(first, Wire.attach[2..]);
        break :blk try receiveSnapshot(&loop, first);
    };
    try std.testing.expect(std.mem.startsWith(u8, &before.row, "before:"));
    const pid = try parsePid(before.row[7..]);

    for (0..120) |_| {
        if (loop.peer == null) break;
        try stepTest(&loop);
    }
    try std.testing.expect(loop.peer == null);
    try std.testing.expect(terminal.child_exit == null);

    // Deterministic local stimulus only after TCP detach. No network poll or
    // peer is needed to get the new canonical row from the same child.
    try terminal.queueInput("advance\n");
    try waitForRow(&loop, "after:");
    try std.testing.expect(loop.peer == null);
    try std.testing.expect(terminal.child_exit == null);

    const second = try Tcp.connect(loop.endpoint());
    defer Tcp.close(second);
    try stepTest(&loop);
    try sendTest(second, &Wire.attach);
    const after = try receiveSnapshot(&loop, second);
    try std.testing.expect(std.mem.startsWith(u8, &after.row, "after:"));
    try std.testing.expectEqual(pid, try parsePid(after.row[6..]));
    try std.testing.expect(after.revision > before.revision);
    try std.testing.expect(after.attachment > before.attachment);
    try terminal.queueInput("finish\n");
    for (0..120) |_| {
        if (terminal.output_closed and terminal.child_exit != null) break;
        try stepTest(&loop);
    }
    try std.testing.expect(terminal.output_closed);
    try std.testing.expectEqual(@as(?Terminal.ChildExit, .{ .code = 7 }), terminal.child_exit);
}

fn sendTest(fd: linux.fd_t, request: []const u8) !void {
    try std.testing.expectEqual(request.len, linux.sendto(fd, request.ptr, request.len, linux.MSG.NOSIGNAL, null, 0));
}

fn receiveSnapshot(loop: *Server, fd: linux.fd_t) !Wire.Snapshot {
    var frame: Wire.Frame = undefined;
    var received: usize = 0;
    for (0..120) |_| {
        // A receiver must not depend on the sender's write boundaries.
        const bytes = frame[received..][0..@min(3, frame.len - received)];
        const n = linux.recvfrom(fd, bytes.ptr, bytes.len, 0, null, null);
        switch (linux.errno(n)) {
            .AGAIN, .INTR => try stepTest(loop),
            .SUCCESS => {
                if (n == 0) return error.UnexpectedPeerEof;
                received += n;
                if (received == frame.len) return Wire.Snapshot.decode(&frame);
            },
            else => return error.ReceiveFailed,
        }
    }
    return error.FrameTimeout;
}

fn waitForRow(loop: *Server, prefix: []const u8) !void {
    for (0..120) |_| {
        const view = loop.terminal.observation().semanticView(0);
        var match = true;
        for (prefix, 0..) |byte, index| {
            if (view.cellAt(0, @intCast(index)) != byte) {
                match = false;
                break;
            }
        }
        if (match) for (prefix.len..Wire.row_bytes) |index| {
            if (view.cellAt(0, @intCast(index)) == ';') return;
        };
        try stepTest(loop);
    }
    return error.RowTimeout;
}

fn parsePid(bytes: []const u8) !u32 {
    const end = std.mem.indexOfScalar(u8, bytes, ';') orelse return error.MissingPidTerminator;
    return std.fmt.parseInt(u32, bytes[0..end], 10);
}

fn stepTest(server: *Server) !void {
    try std.testing.expectEqual(Turn.more, try server.step(25, null));
}
