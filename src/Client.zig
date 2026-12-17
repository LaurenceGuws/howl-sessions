//! One read-only foreground attach. No input or resize requests yet.
const std = @import("std");
const linux = std.os.linux;
const Tcp = @import("session_tcp");
const Wire = @import("session_wire");

/// Connects, sends the versioned attach request, and reads one bounded snapshot.
pub fn attach(endpoint: std.Io.net.Ip4Address, timeout_ms: u32) !Wire.Snapshot {
    const deadline = try Tcp.Deadline.start(timeout_ms);
    const fd = try Tcp.connect(endpoint);
    defer Tcp.close(fd);

    try wait(fd, linux.POLL.OUT, deadline);
    var connect_error: c_int = 0;
    var length: linux.socklen_t = @sizeOf(c_int);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&connect_error), &length)) != .SUCCESS or
        length != @sizeOf(c_int) or connect_error != 0) return error.ConnectFailed;

    var request: []const u8 = &Wire.attach;
    while (request.len != 0) {
        try wait(fd, linux.POLL.OUT, deadline);
        const sent = linux.sendto(fd, request.ptr, request.len, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(sent)) {
            .SUCCESS => {
                if (sent == 0) return error.PeerClosed;
                request = request[sent..];
            },
            .AGAIN, .INTR => {},
            else => return error.SendFailed,
        }
    }
    var frame: Wire.Frame = undefined;
    var remaining: []u8 = &frame;
    while (remaining.len != 0) {
        try wait(fd, linux.POLL.IN, deadline);
        const count = linux.recvfrom(fd, remaining.ptr, remaining.len, 0, null, null);
        switch (linux.errno(count)) {
            .SUCCESS => {
                if (count == 0) return error.PeerClosed;
                remaining = remaining[count..];
            },
            .AGAIN, .INTR => {},
            else => return error.ReceiveFailed,
        }
    }
    return Wire.Snapshot.decode(&frame);
}

fn wait(fd: linux.fd_t, events: i16, deadline: Tcp.Deadline) !void {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = events }};
    while (true) {
        const remaining = try deadline.remaining();
        if (remaining == 0) return error.AttachTimedOut;
        switch (linux.errno(linux.poll(&fds, fds.len, remaining))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        const ready = fds[0].revents;
        if (ready & events != 0) return;
        if (ready & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) return error.PeerClosed;
    }
}
