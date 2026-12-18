//! Foreground attach with an optional one-shot input or resize request.
const std = @import("std");
const linux = std.os.linux;
/// Stream endpoints accepted by the client.
pub const Socket = @import("Socket.zig");
/// Message types used by hosts that implement duplex display and input.
pub const Protocol = @import("Protocol.zig");

/// Client-owned frame; release it after use.
pub const Snapshot = struct {
    header: Protocol.Header,
    body: []u8,

    /// Releases the frame body allocated by attach.
    pub fn deinit(self: Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }

    /// Renders the validated text grid without terminal control sequences.
    pub fn write(self: Snapshot, out: *std.Io.Writer) !void {
        try Protocol.writeRows(self.header, self.body, out);
    }
};

/// Optional single control request after the initial snapshot.
pub const Action = union(enum) { observe, input: []const u8, resize: Protocol.Size };

/// Attaches on a borrowed connected descriptor. The transport owner closes it.
pub fn attach(allocator: std.mem.Allocator, fd: linux.fd_t, session: []const u8, terminal: u64, action: Action, deadline: Socket.Deadline) !Snapshot {
    if (action == .input and (action.input.len == 0 or action.input.len > Protocol.max_input_bytes))
        return error.InvalidInputSize;
    try writeAll(fd, deadline, &(try (Protocol.Attach{ .kind = .once, .terminal = terminal, .session = session }).encode()));
    var bytes: Protocol.HeaderBytes = undefined;
    try readInitialHeader(fd, deadline, &bytes);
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

    /// Starts read-only watch mode on a borrowed connected descriptor.
    pub fn open(fd: linux.fd_t, session: []const u8, terminal: u64, deadline: Socket.Deadline) !Watch {
        try writeAll(fd, deadline, &(try (Protocol.Attach{ .kind = .watch, .terminal = terminal, .session = session }).encode()));
        return .{ .fd = fd, .first_deadline = deadline };
    }

    /// Waits for a change without idle polling; a started frame has a deadline.
    pub fn next(self: *Watch, allocator: std.mem.Allocator) !?Snapshot {
        if (self.pending) return error.UnacknowledgedSnapshot;
        const first = self.attachment == null;
        var bytes: Protocol.HeaderBytes = undefined;
        const deadline = if (first) initial: {
            try readInitialHeader(self.fd, self.first_deadline, &bytes);
            break :initial self.first_deadline;
        } else next_frame: {
            while (true) {
                wait(self.fd, linux.POLL.IN, null) catch |err| switch (err) {
                    error.PeerClosed => return null,
                    else => return err,
                };
                const count = linux.recvfrom(self.fd, &bytes, 1, linux.MSG.DONTWAIT, null, null);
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
        const seen: Protocol.Seen = .{ .attachment = self.attachment.?, .revision = self.revision };
        try writeAll(self.fd, try Socket.Deadline.start(3000), &seen.encode());
        self.pending = false;
    }
};

/// Starts duplex mode on a borrowed connected descriptor.
pub fn startDrive(fd: linux.fd_t, session: []const u8, terminal: u64, deadline: Socket.Deadline) !void {
    try writeAll(fd, deadline, &(try (Protocol.Attach{ .kind = .drive, .terminal = terminal, .session = session }).encode()));
}

/// Opens a direct endpoint. The caller owns the resulting descriptor.
pub fn connect(endpoint: Socket.Endpoint, deadline: Socket.Deadline) !linux.fd_t {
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

/// Probes a local named session or requests graceful stop without attaching.
pub fn manage(path: Socket.Path, stop: bool, deadline: Socket.Deadline) !void {
    const fd = try connect(.{ .unix = path }, deadline);
    defer Socket.close(fd);
    try writeAll(fd, deadline, if (stop) &Protocol.manage_stop else &Protocol.manage_status);
    var receipt: [Protocol.manage_ack.len]u8 = undefined;
    readAll(fd, deadline, &receipt) catch |err| {
        if (stop) return error.StopOutcomeUnknown;
        return err;
    };
    if (!std.mem.eql(u8, &receipt, &Protocol.manage_ack))
        return if (stop) error.StopOutcomeUnknown else error.InvalidManagementReply;
}

/// Sends one local mutation and refuses to infer success from disconnect.
pub fn change(path: Socket.Path, request: Protocol.Change, deadline: Socket.Deadline) !Protocol.Change.Result {
    const fd = try connect(.{ .unix = path }, deadline);
    defer Socket.close(fd);
    return changeOnStream(fd, request, deadline);
}

/// Sends one mutation over a caller-owned stream to a management listener.
pub fn changeOnStream(fd: linux.fd_t, request: Protocol.Change, deadline: Socket.Deadline) !Protocol.Change.Result {
    const bytes = try request.encode();
    try writeAll(fd, deadline, &bytes);
    var receipt: Protocol.Change.Result.Frame = undefined;
    readAll(fd, deadline, &receipt) catch return error.ChangeOutcomeUnknown;
    return Protocol.Change.Result.decode(&receipt, request.kind) catch error.ChangeOutcomeUnknown;
}

/// Submit or inspect one local plan; do not replay a missing receipt.
pub fn inputPlan(allocator: std.mem.Allocator, path: Socket.Path, request: Protocol.InputPlan.Request, deadline: Socket.Deadline) !Protocol.InputPlan.Reply {
    const Plan = Protocol.InputPlan;
    const body = try std.json.Stringify.valueAlloc(allocator, request, .{});
    defer allocator.free(body);
    const header = try Plan.header(Plan.request_tag, body.len);
    const fd = try connect(.{ .unix = path }, deadline);
    defer Socket.close(fd);
    try writeAll(fd, deadline, &header);
    try writeAll(fd, deadline, body);
    var reply: Plan.FrameHeader = undefined;
    readAll(fd, deadline, &reply) catch return error.InputPlanOutcomeUnknown;
    const len = Plan.length(Plan.reply_tag, &reply) catch return error.InputPlanOutcomeUnknown;
    var bytes: [Plan.max_bytes]u8 = undefined;
    readAll(fd, deadline, bytes[0..len]) catch return error.InputPlanOutcomeUnknown;
    const parsed = std.json.parseFromSlice(Plan.Reply, allocator, bytes[0..len], .{}) catch return error.InputPlanOutcomeUnknown;
    defer parsed.deinit();
    return parsed.value;
}

/// Reads one validated scrollback page without occupying the terminal peer slot.
pub fn writeScrollback(allocator: std.mem.Allocator, fd: linux.fd_t, deadline: Socket.Deadline, request: Protocol.Scrollback, out: *std.Io.Writer) !void {
    try writeAll(fd, deadline, &(try request.encode()));
    var reply: Protocol.Scrollback.Reply = undefined;
    try readAll(fd, deadline, reply[0..4]);
    if (std.mem.eql(u8, reply[0..4], &Protocol.terminal_missing)) return error.TerminalMissing;
    try readAll(fd, deadline, reply[4..]);
    const body = try allocator.alloc(u8, try Protocol.Scrollback.replyLength(&reply));
    defer allocator.free(body);
    try readAll(fd, deadline, body);
    if ((body.len != 0 and body[body.len - 1] != '\n') or std.mem.count(u8, body, "\n") > request.lines)
        return error.InvalidScrollback;
    const utf8 = std.unicode.Utf8View.init(body) catch return error.InvalidScrollback;
    var points = utf8.iterator();
    while (points.nextCodepoint()) |point| if (point != '\n' and !Protocol.safeScalar(point)) return error.InvalidScrollback;
    try out.writeAll(body);
}

/// Reads one server inventory without creating a terminal attachment.
pub fn writeInventory(allocator: std.mem.Allocator, fd: linux.fd_t, deadline: Socket.Deadline, view: Protocol.Inventory.View, out: *std.Io.Writer) !void {
    const body = try readInventory(allocator, fd, deadline);
    defer allocator.free(body);
    try Protocol.Inventory.write(body, view, out);
}

/// Reads a bounded inventory body; decode its typed rows before display.
pub fn readInventory(allocator: std.mem.Allocator, fd: linux.fd_t, deadline: Socket.Deadline) ![]u8 {
    try writeAll(fd, deadline, &Protocol.Inventory.request);
    var header: Protocol.Inventory.ReplyHeader = undefined;
    try readAll(fd, deadline, &header);
    const body = try allocator.alloc(u8, try Protocol.Inventory.decodeLength(&header));
    errdefer allocator.free(body);
    try readAll(fd, deadline, body);
    return body;
}

fn readSnapshot(allocator: std.mem.Allocator, fd: linux.fd_t, deadline: Socket.Deadline, bytes: *const Protocol.HeaderBytes) !Snapshot {
    const header = try Protocol.Header.decode(bytes);
    const body = try allocator.alloc(u8, header.length);
    errdefer allocator.free(body);
    try readAll(fd, deadline, body);
    try Protocol.validate(header, body);
    return .{ .header = header, .body = body };
}

fn control(fd: linux.fd_t, deadline: Socket.Deadline, attachment: u64, kind: Protocol.Request.Kind, payload: []const u8) !void {
    const request = (Protocol.Request{ .kind = kind, .attachment = attachment, .length = @intCast(payload.len) }).encode();
    try writeAll(fd, deadline, &request);
    writeAll(fd, deadline, payload) catch return error.ControlOutcomeUnknown;
    var ack: Protocol.ResultBytes = undefined;
    readAll(fd, deadline, &ack) catch return error.ControlOutcomeUnknown;
    switch (Protocol.ControlResult.decode(&ack, attachment) catch return error.ControlOutcomeUnknown) {
        .accepted => {},
        .busy => return error.TerminalBusy,
        .closed => return error.ChildClosed,
        .invalid_size => return error.InvalidTerminalSize,
        .failed, .paste_disabled, .invalid_paste, .history_unavailable => return error.ControlFailed,
    }
}

fn writeAll(fd: linux.fd_t, deadline: Socket.Deadline, bytes: []const u8) !void {
    var request = bytes;
    while (request.len != 0) {
        try wait(fd, linux.POLL.OUT, deadline);
        const sent = linux.sendto(fd, request.ptr, request.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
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

fn readInitialHeader(fd: linux.fd_t, deadline: Socket.Deadline, bytes: *Protocol.HeaderBytes) !void {
    try readAll(fd, deadline, bytes[0..4]);
    if (std.mem.eql(u8, bytes[0..4], &Protocol.terminal_missing)) return error.TerminalMissing;
    try readAll(fd, deadline, bytes[4..]);
}

fn readAll(fd: linux.fd_t, deadline: Socket.Deadline, output: []u8) !void {
    var remaining = output;
    while (remaining.len != 0) {
        try wait(fd, linux.POLL.IN, deadline);
        const count = linux.recvfrom(fd, remaining.ptr, remaining.len, linux.MSG.DONTWAIT, null, null);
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
