//! Single-terminal TCP server for the reconnect qualification. The peer only borrows a terminal:
//! connecting takes one owned ASCII row snapshot, not a product wire contract.
const Server = @This();
const std = @import("std");
const linux = std.os.linux;
const Terminal = @import("session_terminal");
const Config = @import("session_config");

const row_bytes = 32;
const Frame = [8 + row_bytes]u8;

const Peer = struct {
    fd: linux.fd_t,
    frame: Frame,
    sent: usize = 0,
};

terminal: *Terminal,
wake: Terminal.ChildWake,
listener: linux.fd_t,
address: linux.sockaddr.in,
peer: ?Peer = null,

/// Binds an explicit IPv4 address and port for a preexisting terminal.
/// Port zero asks the OS to choose a free port.
pub fn init(terminal: *Terminal, bind_address: std.Io.net.Ip4Address) !Server {
    const opened = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.SocketFailed;
    const listener: linux.fd_t = @intCast(opened);
    errdefer close(listener);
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
    close(self.listener);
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
    var fds = [_]linux.pollfd{
        try self.terminal.pollMaster(),
        .{ .fd = self.wake.fd, .events = linux.POLL.IN },
        .{ .fd = self.listener, .events = linux.POLL.IN },
        .{ .fd = -1, .events = 0 },
        .{ .fd = shutdown_fd orelse -1, .events = linux.POLL.IN },
    };
    if (self.peer) |peer| fds[3] = .{
        .fd = peer.fd,
        .events = linux.POLL.IN | (if (peer.sent != peer.frame.len) @as(i16, linux.POLL.OUT) else 0),
    };
    switch (linux.errno(linux.poll(&fds, fds.len, timeout_ms))) {
        .SUCCESS => {},
        .INTR => return .more,
        else => return error.PollFailed,
    }

    if (fds[4].revents & linux.POLL.IN != 0) return .stop;
    if (fds[4].revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0)
        return error.ShutdownDescriptorFailed;
    try self.wake.service(self.terminal, fds[1].revents);
    try self.terminal.serviceMaster(fds[0].revents);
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
        close(fd);
        return;
    }

    // Copy a coherent cut before returning to mutate the terminal again.
    const observation = self.terminal.observation();
    const view = observation.semanticView(0);
    var frame: Frame = @splat(' ');
    std.mem.writeInt(u64, frame[0..8], observation.semanticSequence(), .big);
    for (0..@min(row_bytes, view.cols)) |index| {
        const scalar = view.cellAt(0, @intCast(index));
        frame[8 + index] = if (scalar == 0) ' ' else if (scalar >= 32 and scalar <= 126) @intCast(scalar) else '?';
    }
    self.peer = .{ .fd = fd, .frame = frame };
}

fn servicePeer(self: *Server, ready: i16) void {
    const peer = if (self.peer) |*peer| peer else return;
    if (ready & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) {
        self.detach();
        return;
    }
    if (ready & linux.POLL.IN != 0) {
        var byte: [1]u8 = undefined;
        const received = linux.recvfrom(peer.fd, &byte, byte.len, 0, null, null);
        switch (linux.errno(received)) {
            .AGAIN, .INTR => {},
            // EOF or an unexpected byte. This proof admits no peer input.
            else => {
                self.detach();
                return;
            },
        }
    }
    if (ready & linux.POLL.OUT == 0 or peer.sent == peer.frame.len) return;
    const remaining = peer.frame[peer.sent..];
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
    if (self.peer) |peer| close(peer.fd);
    self.peer = null;
}

fn close(fd: linux.fd_t) void {
    const result = linux.close(fd);
    std.debug.assert(linux.errno(result) == .SUCCESS);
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
        .cols = row_bytes,
    });
    defer terminal.deinit();

    const config = try Config.parse("return {listen={host='127.0.0.1',port=0}}");
    var loop = try Server.init(&terminal, config.listen);
    defer loop.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, std.mem.asBytes(&loop.address.addr));

    try waitForRow(&loop, "before:");
    const before = blk: {
        const first = try connect(&loop.address);
        defer close(first);
        break :blk try receiveFrame(&loop, first);
    };
    try std.testing.expect(std.mem.startsWith(u8, before[8..], "before:"));
    const pid = try parsePid(before[15..]);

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

    const second = try connect(&loop.address);
    defer close(second);
    const after = try receiveFrame(&loop, second);
    try std.testing.expect(std.mem.startsWith(u8, after[8..], "after:"));
    try std.testing.expectEqual(pid, try parsePid(after[14..]));
    try std.testing.expect(std.mem.readInt(u64, after[0..8], .big) > std.mem.readInt(u64, before[0..8], .big));
    try terminal.queueInput("finish\n");
    for (0..120) |_| {
        if (terminal.output_closed and terminal.child_exit != null) break;
        try stepTest(&loop);
    }
    try std.testing.expect(terminal.output_closed);
    try std.testing.expectEqual(@as(?Terminal.ChildExit, .{ .code = 7 }), terminal.child_exit);
}

fn connect(address: *const linux.sockaddr.in) !linux.fd_t {
    const opened = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(opened);
    errdefer close(fd);
    switch (linux.errno(linux.connect(fd, address, @sizeOf(linux.sockaddr.in)))) {
        .SUCCESS, .INPROGRESS => {},
        else => return error.ConnectFailed,
    }
    return fd;
}

fn receiveFrame(loop: *Server, fd: linux.fd_t) !Frame {
    var frame: Frame = undefined;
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
                if (received == frame.len) return frame;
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
        if (match) for (prefix.len..row_bytes) |index| {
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
