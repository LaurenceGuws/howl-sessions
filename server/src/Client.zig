//! Foreground attach with an optional one-shot input or resize request.
const std = @import("std");
const linux = std.os.linux;
/// Stream endpoints accepted by the client.
pub const Socket = @import("Socket.zig");
/// Message types used by hosts that implement duplex display and input.
pub const Wire = @import("Wire.zig");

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

/// Optional single control request after the initial snapshot.
pub const Action = union(enum) { observe, input: []const u8, resize: Wire.Size };

/// Connects, sends the versioned attach request, and reads one bounded snapshot.
pub fn attach(allocator: std.mem.Allocator, endpoint: Socket.Endpoint, action: Action, timeout_ms: u32) !Snapshot {
    if (action == .input and (action.input.len == 0 or action.input.len > Wire.max_input_bytes))
        return error.InvalidInputSize;
    const deadline = try Socket.Deadline.start(timeout_ms);
    const fd = try connect(endpoint, deadline);
    defer Socket.close(fd);

    try writeAll(fd, deadline, &Wire.attach);
    var bytes: Wire.HeaderBytes = undefined;
    try readAll(fd, deadline, &bytes);
    const snapshot = try readSnapshot(allocator, fd, deadline, &bytes);
    errdefer snapshot.deinit(allocator);
    switch (action) {
        .observe => {},
        .input => |payload| try control(fd, deadline, snapshot.header.attachment, .input, payload),
        .resize => |size| try control(fd, deadline, snapshot.header.attachment, .resize, &size.encode()),
    }
    return snapshot;
}

/// A read-only stream with at most one unacknowledged snapshot.
pub const Watch = struct {
    fd: linux.fd_t,
    first_deadline: Socket.Deadline,
    attachment: ?u64 = null,
    revision: u64 = 0,
    pending: bool = false,

    /// Opens the read-only watch mode. It never submits a control request.
    pub fn open(endpoint: Socket.Endpoint) !Watch {
        const deadline = try Socket.Deadline.start(3000);
        const fd = try connect(endpoint, deadline);
        errdefer Socket.close(fd);
        try writeAll(fd, deadline, &Wire.watch);
        return .{ .fd = fd, .first_deadline = deadline };
    }

    /// Closes the connection independently of the terminal.
    pub fn deinit(self: *Watch) void {
        Socket.close(self.fd);
        self.* = undefined;
    }

    /// Waits for a change without idle polling; a started frame has a deadline.
    pub fn next(self: *Watch, allocator: std.mem.Allocator) !?Snapshot {
        if (self.pending) return error.UnacknowledgedSnapshot;
        const first = self.attachment == null;
        var bytes: Wire.HeaderBytes = undefined;
        const deadline = if (first) initial: {
            try readAll(self.fd, self.first_deadline, &bytes);
            break :initial self.first_deadline;
        } else next_frame: {
            while (true) {
                wait(self.fd, linux.POLL.IN, null) catch |err| switch (err) {
                    error.PeerClosed => return null,
                    else => return err,
                };
                const count = linux.recvfrom(self.fd, &bytes, 1, 0, null, null);
                switch (linux.errno(count)) {
                    .AGAIN, .INTR => continue,
                    .SUCCESS => if (count == 0) return null,
                    else => return error.ReceiveFailed,
                }
                const frame_deadline = try Socket.Deadline.start(3000);
                try readAll(self.fd, frame_deadline, bytes[1..]);
                break :next_frame frame_deadline;
            }
        };
        const snapshot = try readSnapshot(allocator, self.fd, deadline, &bytes);
        errdefer snapshot.deinit(allocator);
        if (self.attachment) |attachment| {
            if (snapshot.header.attachment != attachment or snapshot.header.revision <= self.revision)
                return error.InvalidWatchSequence;
        }
        self.attachment = snapshot.header.attachment;
        self.revision = snapshot.header.revision;
        self.pending = true;
        return snapshot;
    }

    /// Acknowledges only after the consumer has written the full snapshot.
    pub fn acknowledge(self: *Watch) !void {
        if (!self.pending) return error.NoPendingSnapshot;
        const seen: Wire.Seen = .{ .attachment = self.attachment.?, .revision = self.revision };
        try writeAll(self.fd, try Socket.Deadline.start(3000), &seen.encode());
        self.pending = false;
    }
};

/// Opens duplex mode with the ordinary attachment handshake deadline.
pub fn openDrive(endpoint: Socket.Endpoint) !linux.fd_t {
    const deadline = try Socket.Deadline.start(3000);
    const fd = try connect(endpoint, deadline);
    errdefer Socket.close(fd);
    try writeAll(fd, deadline, &Wire.drive);
    return fd;
}

fn connect(endpoint: Socket.Endpoint, deadline: Socket.Deadline) !linux.fd_t {
    const fd = try Socket.connect(endpoint);
    errdefer Socket.close(fd);

    try wait(fd, linux.POLL.OUT, deadline);
    var connect_error: c_int = 0;
    var length: linux.socklen_t = @sizeOf(c_int);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&connect_error), &length)) != .SUCCESS or
        length != @sizeOf(c_int) or connect_error != 0) return error.ConnectFailed;

    if (endpoint == .unix and !Socket.sameAccount(fd)) return error.SocketPeerNotOwner;
    return fd;
}

fn readSnapshot(allocator: std.mem.Allocator, fd: linux.fd_t, deadline: Socket.Deadline, bytes: *const Wire.HeaderBytes) !Snapshot {
    const header = try Wire.Header.decode(bytes);
    const body = try allocator.alloc(u8, header.length);
    errdefer allocator.free(body);
    try readAll(fd, deadline, body);
    try Wire.validate(header, body);
    return .{ .header = header, .body = body };
}

fn control(fd: linux.fd_t, deadline: Socket.Deadline, attachment: u64, kind: Wire.Request.Kind, payload: []const u8) !void {
    const request = (Wire.Request{ .kind = kind, .attachment = attachment, .length = @intCast(payload.len) }).encode();
    try writeAll(fd, deadline, &request);
    writeAll(fd, deadline, payload) catch return error.ControlOutcomeUnknown;
    var ack: Wire.ResultBytes = undefined;
    readAll(fd, deadline, &ack) catch return error.ControlOutcomeUnknown;
    switch (Wire.ControlResult.decode(&ack, attachment) catch return error.ControlOutcomeUnknown) {
        .accepted => {},
        .busy => return error.TerminalBusy,
        .closed => return error.ChildClosed,
        .invalid_size => return error.InvalidTerminalSize,
        .failed => return error.ControlFailed,
    }
}

fn writeAll(fd: linux.fd_t, deadline: Socket.Deadline, bytes: []const u8) !void {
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

fn readAll(fd: linux.fd_t, deadline: Socket.Deadline, output: []u8) !void {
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

fn wait(fd: linux.fd_t, events: i16, deadline: ?Socket.Deadline) !void {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = events }};
    while (true) {
        const remaining = if (deadline) |limit| try limit.remaining() else -1;
        if (remaining == 0) return error.AttachTimedOut;
        switch (linux.errno(linux.poll(&fds, fds.len, remaining))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        const ready = fds[0].revents;
        if (ready & events != 0) return;
        if (ready & (linux.POLL.ERR | linux.POLL.NVAL) != 0) return error.PollFailed;
        if (ready & linux.POLL.HUP != 0) return error.PeerClosed;
    }
}
