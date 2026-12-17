//! Foreground attach with an optional one-shot literal input submission.
const std = @import("std");
const linux = std.os.linux;
const Tcp = @import("session_tcp");
const Wire = @import("session_wire");

/// Client-owned frame; release it after use.
pub const Snapshot = struct {
    header: Wire.Header,
    body: []u8,

    /// Releases the frame body allocated by attach.
    pub fn deinit(self: Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }

    /// Renders the validated text grid without terminal control sequences.
    pub fn write(self: Snapshot, out: *std.Io.Writer) !void {
        try Wire.writeRows(self.header, self.body, out);
    }
};

/// Connects, sends the versioned attach request, and reads one bounded snapshot.
pub fn attach(allocator: std.mem.Allocator, endpoint: std.Io.net.Ip4Address, input: ?[]const u8, timeout_ms: u32) !Snapshot {
    if (input) |bytes| if (bytes.len == 0 or bytes.len > Wire.max_input_bytes) return error.InvalidInputSize;
    const deadline = try Tcp.Deadline.start(timeout_ms);
    const fd = try Tcp.connect(endpoint);
    defer Tcp.close(fd);

    try wait(fd, linux.POLL.OUT, deadline);
    var connect_error: c_int = 0;
    var length: linux.socklen_t = @sizeOf(c_int);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&connect_error), &length)) != .SUCCESS or
        length != @sizeOf(c_int) or connect_error != 0) return error.ConnectFailed;

    try writeAll(fd, deadline, &Wire.attach);
    var bytes: Wire.HeaderBytes = undefined;
    try readAll(fd, deadline, &bytes);
    const header = try Wire.Header.decode(&bytes);
    const body = try allocator.alloc(u8, header.length);
    errdefer allocator.free(body);
    try readAll(fd, deadline, body);
    try Wire.validate(header, body);
    if (input) |payload| {
        const request = (Wire.Input{ .attachment = header.attachment, .length = @intCast(payload.len) }).encode();
        try writeAll(fd, deadline, &request);
        writeAll(fd, deadline, payload) catch return error.InputOutcomeUnknown;
        var ack: Wire.ResultBytes = undefined;
        readAll(fd, deadline, &ack) catch return error.InputOutcomeUnknown;
        switch (Wire.InputResult.decode(&ack, header.attachment) catch return error.InputOutcomeUnknown) {
            .queued => {},
            .busy => return error.InputBusy,
            .closed => return error.ChildClosed,
        }
    }
    return .{ .header = header, .body = body };
}

fn writeAll(fd: linux.fd_t, deadline: Tcp.Deadline, bytes: []const u8) !void {
    var request = bytes;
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
}

fn readAll(fd: linux.fd_t, deadline: Tcp.Deadline, output: []u8) !void {
    var remaining = output;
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
