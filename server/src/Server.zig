//! Owns sessions and their terminals. The foreground wire loop currently serves one terminal.
const Server = @This();
const std = @import("std");
const linux = std.os.linux;
const Terminal = @import("Terminal.zig");
const Config = @import("Config.zig");

const Socket = @import("Socket.zig");
const Protocol = @import("Protocol.zig");
const turn_ms = 3000;
const hello_capacity = 4;
const Hello = struct {
    fd: linux.fd_t,
    deadline: Socket.Deadline,
    bytes: Protocol.Attach.Bytes = undefined,
    received: usize = 0,
    reply: ?[]u8 = null,
};
const DriveRead = enum { tag, seen, input_header, input_body };
const Phase = enum { snapshot, request_header, request_body, result, watch_ack, watch_idle };

const Peer = struct {
    fd: linux.fd_t,
    deadline: Socket.Deadline,
    phase: Phase = .snapshot,
    header: [@max(@sizeOf(Protocol.RequestBytes), @sizeOf(Protocol.SeenBytes))]u8 = undefined,
    body: [Protocol.max_input_bytes]u8 = undefined,
    length: usize = 0,
    kind: Protocol.Request.Kind = .input,
    received: usize = 0,
    frame: ?[]u8 = null,
    result: Protocol.ResultBytes = undefined,
    attachment: u64 = 0,
    watch: bool = false,
    drive: bool = false,
    drive_read: DriveRead = .tag,
    drive_read_until: ?Socket.Deadline = null,
    drive_receipt: bool = false,
    drive_receipt_sent: usize = 0,
    drive_receipt_until: ?Socket.Deadline = null,
    revision: u64 = 0,
    sent: usize = 0,
};

comptime {
    std.debug.assert(Protocol.max_input_bytes <= Terminal.max_input_bytes);
}

const max_sessions = Protocol.Inventory.max_sessions;
const max_terminals_per_session = Protocol.Inventory.max_terminals;
const TerminalId = enum(u64) { _ };

const Session = struct {
    name: Socket.SessionName,
    terminals: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        id: TerminalId,
        terminal: *Terminal,
        label: Protocol.Inventory.Caption = .{},

        fn deinit(self: Entry, allocator: std.mem.Allocator) void {
            self.terminal.deinit();
            allocator.destroy(self.terminal);
        }
    };

    fn find(self: *const Session, id: TerminalId) ?*Terminal {
        for (self.terminals.items) |entry| {
            if (entry.id == id) return entry.terminal;
        }
        return null;
    }

    fn remove(self: *Session, allocator: std.mem.Allocator, id: TerminalId) bool {
        for (self.terminals.items, 0..) |entry, index| {
            if (entry.id != id) continue;
            self.terminals.orderedRemove(index).deinit(allocator);
            return true;
        }
        return false;
    }

    fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        for (self.terminals.items) |entry| entry.deinit(allocator);
        self.terminals.deinit(allocator);
    }
};

const Sessions = struct {
    items: std.ArrayList(Session) = .empty,
    last_terminal_id: u64 = 0,

    fn find(self: *const Sessions, name: []const u8) ?usize {
        for (self.items.items, 0..) |*session, index| {
            if (std.mem.eql(u8, session.name.slice(), name)) return index;
        }
        return null;
    }

    fn create(self: *Sessions, allocator: std.mem.Allocator, name: Socket.SessionName) !void {
        if (self.find(name.slice()) != null) return error.SessionNameOccupied;
        if (self.items.items.len == max_sessions) return error.SessionLimit;
        try self.items.append(allocator, .{ .name = name });
    }

    fn startTerminal(self: *Sessions, allocator: std.mem.Allocator, name: Socket.SessionName, options: Terminal.StartOptions) !Session.Entry {
        const index = self.find(name.slice()) orelse return error.SessionMissing;
        const session = &self.items.items[index];
        if (session.terminals.items.len == max_terminals_per_session) return error.TerminalLimit;
        const next = std.math.add(u64, self.last_terminal_id, 1) catch return error.TerminalIdExhausted;
        try session.terminals.ensureUnusedCapacity(allocator, 1);
        // PTY and VT storage must not move when the session index grows.
        const terminal = try allocator.create(Terminal);
        errdefer allocator.destroy(terminal);
        try terminal.start(allocator, options);
        const entry: Session.Entry = .{ .id = @fromBackingInt(@intCast(next)), .terminal = terminal };
        session.terminals.appendAssumeCapacity(entry);
        self.last_terminal_id = next;
        return entry;
    }

    fn remove(self: *Sessions, allocator: std.mem.Allocator, name: []const u8) bool {
        const index = self.find(name) orelse return false;
        var session = self.items.swapRemove(index);
        session.deinit(allocator);
        return true;
    }

    fn inventoryFrame(self: *const Sessions, allocator: std.mem.Allocator) ![]u8 {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try bytes.resize(allocator, @sizeOf(Protocol.Inventory.ReplyHeader));
        try bytes.append(allocator, @intCast(self.items.items.len));
        for (self.items.items) |*session| {
            const name = session.name.slice();
            try bytes.append(allocator, @intCast(name.len));
            try bytes.appendSlice(allocator, name);
            try bytes.append(allocator, @intCast(session.terminals.items.len));
            for (session.terminals.items) |*entry| {
                var id: [8]u8 = undefined;
                std.mem.writeInt(u64, &id, @backingInt(entry.id), .big);
                try bytes.appendSlice(allocator, &id);
                var buffer: [Protocol.Inventory.max_caption]u8 = undefined;
                const caption = if (entry.label.len != 0)
                    entry.label.slice()
                else
                    Protocol.Inventory.vtCaption(entry.terminal.observation().title() orelse "", &buffer);
                try bytes.append(allocator, @intCast(caption.len));
                try bytes.appendSlice(allocator, caption);
            }
        }
        bytes.items[0..@sizeOf(Protocol.Inventory.ReplyHeader)].* = Protocol.Inventory.header(bytes.items.len - @sizeOf(Protocol.Inventory.ReplyHeader));
        return bytes.toOwnedSlice(allocator);
    }

    fn deinit(self: *Sessions, allocator: std.mem.Allocator) void {
        for (self.items.items) |*session| session.deinit(allocator);
        self.items.deinit(allocator);
    }
};

allocator: std.mem.Allocator,
sessions: Sessions,
// Borrowed from the owned model for the current single-terminal wire loop.
terminal: *Terminal,
wake: Terminal.ChildWake,
listener: Socket.Listener,
hellos: [hello_capacity]?Hello = @splat(null),
peer: ?Peer = null,
last_attachment: u64 = 0,
named_management: bool = false,

fn initTest(allocator: std.mem.Allocator, address: Socket.Endpoint, options: Terminal.StartOptions) !Server {
    var listener = try openListener(address);
    errdefer listener.deinit();
    return ownListener(allocator, listener, try Socket.SessionName.parse("test"), options, .{});
}

/// Reserves the endpoint before launching a child.
pub fn openListener(address: Socket.Endpoint) !Socket.Listener {
    return Socket.Listener.open(address, hello_capacity);
}

/// On success, owns the listener and the bootstrap session's terminal.
pub fn ownListener(allocator: std.mem.Allocator, listener: Socket.Listener, session_name: Socket.SessionName, options: Terminal.StartOptions, label: Protocol.Inventory.Caption) !Server {
    var sessions: Sessions = .{};
    errdefer sessions.deinit(allocator);
    try sessions.create(allocator, session_name);
    const terminal = (try sessions.startTerminal(allocator, session_name, options)).terminal;
    sessions.items.items[0].terminals.items[0].label = label;
    const wake = try Terminal.ChildWake.open(terminal);
    return .{ .allocator = allocator, .sessions = sessions, .terminal = terminal, .wake = wake, .listener = listener };
}

/// Releases attachment, listener and wake owners before the session tree.
pub fn deinit(self: *Server) void {
    self.detach();
    for (&self.hellos) |*slot| self.closeHello(slot);
    self.listener.deinit();
    self.wake.deinit();
    self.sessions.deinit(self.allocator);
    self.* = undefined;
}

/// Result of one service turn, including a caller-owned shutdown wake.
pub const Turn = enum { more, stop, retire };

/// Keeps the foreground process alive only while an attached watch has a final
/// frame to send or await. An unresponsive watcher still has its turn deadline.
pub fn watchPending(self: *const Server) bool {
    const peer = self.peer orelse return false;
    return peer.watch and (peer.drive_receipt or peer.phase != .watch_idle or peer.revision != self.terminal.observation().semanticSequence());
}

/// One bounded readiness turn. Terminal work does not require a socket event.
pub fn step(self: *Server, timeout_ms: i32, shutdown_fd: ?linux.fd_t) !Turn {
    if (self.peer) |*peer| if (peer.phase == .watch_idle and
        peer.revision != self.terminal.observation().semanticSequence())
    {
        try self.queueSnapshot(peer);
    };
    var wait_ms = timeout_ms;
    if (self.peer) |peer| {
        const limit = try peerWait(&peer);
        if (limit == 0) self.detach() else if (limit > 0)
            wait_ms = if (wait_ms < 0) limit else @min(wait_ms, limit);
    }
    var fds = [_]linux.pollfd{
        try self.terminal.pollMaster(),
        .{ .fd = self.wake.fd, .events = linux.POLL.IN },
        .{ .fd = self.listener.fd, .events = linux.POLL.IN },
        .{ .fd = -1, .events = 0 },
        .{ .fd = shutdown_fd orelse -1, .events = linux.POLL.IN },
    } ++ @as([hello_capacity]linux.pollfd, @splat(.{ .fd = -1, .events = 0 }));
    const hello_fds = fds[5..];
    for (&self.hellos, hello_fds) |*slot, *observed| {
        const hello = slot.* orelse continue;
        const limit = try hello.deadline.remaining();
        if (limit == 0) {
            self.closeHello(slot);
            continue;
        }
        wait_ms = if (wait_ms < 0) limit else @min(wait_ms, limit);
        observed.* = .{ .fd = hello.fd, .events = if (hello.reply == null) linux.POLL.IN else linux.POLL.OUT };
    }
    if (self.peer) |peer| {
        const frame_writable = peer.phase == .snapshot or peer.phase == .result;
        const readable = if (peer.drive) !peer.drive_receipt else !frame_writable;
        const writable = frame_writable or peer.drive_receipt;
        fds[3] = .{
            .fd = peer.fd,
            .events = (if (readable) @as(i16, linux.POLL.IN) else 0) |
                (if (writable) @as(i16, linux.POLL.OUT) else 0),
        };
    }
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
    if (self.peer) |peer| if (try peerWait(&peer) == 0) {
        self.detach();
    };
    try self.servicePeer(fds[3].revents);
    for (&self.hellos, hello_fds) |*slot, observed| {
        if (try self.serviceHello(slot, observed.revents)) return .retire;
    }

    const listening = fds[2].revents;
    if (listening & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0)
        return error.ListenerClosed;
    if (listening & linux.POLL.IN != 0) try self.accept();
    return .more;
}

fn peerWait(peer: *const Peer) !i32 {
    var wait: i32 = if (peer.phase == .watch_idle) -1 else try peer.deadline.remaining();
    for ([_]?Socket.Deadline{ peer.drive_read_until, peer.drive_receipt_until }) |maybe| {
        if (maybe) |deadline| {
            const remaining = try deadline.remaining();
            wait = if (wait < 0) remaining else @min(wait, remaining);
        }
    }
    return wait;
}

fn accept(self: *Server) !void {
    const result = linux.accept4(self.listener.fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .AGAIN, .INTR, .CONNABORTED => return,
        else => return error.AcceptFailed,
    }
    const fd: linux.fd_t = @intCast(result);
    errdefer Socket.close(fd);
    if (self.listener.endpoint == .unix and !Socket.sameAccount(fd)) {
        Socket.close(fd);
        return;
    }
    for (&self.hellos) |*slot| {
        if (slot.* != null) continue;
        slot.* = .{ .fd = fd, .deadline = try Socket.Deadline.start(turn_ms) };
        return;
    }
    Socket.close(fd);
}

fn closeHello(self: *Server, slot: *?Hello) void {
    const hello = slot.* orelse return;
    slot.* = null;
    if (hello.reply) |bytes| self.allocator.free(bytes);
    Socket.close(hello.fd);
}

fn serviceHello(self: *Server, slot: *?Hello, ready: i16) !bool {
    const hello = if (slot.*) |*pending| pending else return false;
    if (ready & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0 or
        try hello.deadline.remaining() == 0)
    {
        self.closeHello(slot);
        return false;
    }
    if (hello.reply) |reply| {
        if (ready & linux.POLL.OUT == 0) return false;
        const bytes = reply[hello.received..];
        const count = linux.sendto(hello.fd, bytes.ptr, @min(bytes.len, 4096), linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(count)) {
            .AGAIN, .INTR => return false,
            .SUCCESS => {
                hello.received += count;
                if (count == 0 or hello.received == reply.len) self.closeHello(slot);
            },
            else => self.closeHello(slot),
        }
        return false;
    }
    if (ready & linux.POLL.IN == 0) return false;

    const end: usize = if (hello.received < 4) 4 else hello.bytes.len;
    const suffix = hello.bytes[hello.received..end];
    const count = linux.recvfrom(hello.fd, suffix.ptr, suffix.len, 0, null, null);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return false,
        .SUCCESS => if (count == 0) {
            self.closeHello(slot);
            return false;
        },
        else => {
            self.closeHello(slot);
            return false;
        },
    }
    hello.received += count;
    const prefix = hello.bytes[0..@min(hello.received, 4)];
    const kind: ?Protocol.Attach.Kind = for ([_]Protocol.Attach.Kind{ .once, .watch, .drive }) |candidate| {
        if (std.mem.startsWith(u8, &Protocol.Attach.tag(candidate), prefix)) break candidate;
    } else null;
    const inventory = std.mem.startsWith(u8, &Protocol.Inventory.request, prefix);
    const manage = self.named_management and self.listener.endpoint == .unix;
    const status = manage and std.mem.startsWith(u8, &Protocol.manage_status, prefix);
    const stop = manage and std.mem.startsWith(u8, &Protocol.manage_stop, prefix);
    if (kind == null and !status and !stop and !inventory) {
        self.closeHello(slot);
        return false;
    }
    if (hello.received < 4) return false;

    if (inventory) {
        hello.reply = self.sessions.inventoryFrame(self.allocator) catch {
            self.closeHello(slot);
            return false;
        };
        hello.received = 0;
        return false;
    }
    if (status or stop) {
        // A management connection never claims the PTY peer. A four-byte
        // receipt fits on this fresh stream; never wait on a management peer.
        const written = linux.sendto(hello.fd, &Protocol.manage_ack, Protocol.manage_ack.len, linux.MSG.NOSIGNAL, null, 0);
        self.closeHello(slot);
        return stop and written == Protocol.manage_ack.len;
    }
    if (hello.received != hello.bytes.len) return false;
    const request = Protocol.Attach.decode(kind.?, &hello.bytes);
    if (request.terminal) |id| {
        // The reactor still serves only the bootstrap terminal. Never use its
        // default slot as a fallback for an explicit ID.
        const session = &self.sessions.items.items[0];
        if (session.find(@fromBackingInt(id)) != self.terminal) {
            hello.reply = self.allocator.dupe(u8, &Protocol.terminal_missing) catch {
                self.closeHello(slot);
                return false;
            };
            hello.received = 0;
            return false;
        }
    }
    if (self.peer != null) {
        self.closeHello(slot);
        return false;
    }
    const attachment = std.math.add(u64, self.last_attachment, 1) catch {
        self.closeHello(slot);
        return false;
    };
    std.debug.assert(self.peer == null);
    self.peer = .{ .fd = hello.fd, .deadline = hello.deadline, .attachment = attachment, .watch = request.kind != .once, .drive = request.kind == .drive };
    self.last_attachment = attachment;
    slot.* = null; // The active peer now owns this descriptor.
    for (&self.hellos) |*other| {
        if (other.*) |pending| if (pending.reply == null) self.closeHello(other);
    }
    try self.queueSnapshot(&self.peer.?);
    return false;
}

fn snapshot(self: *Server, attachment: u64) ![]u8 {
    const observation = self.terminal.observation();
    const view = observation.semanticView(0);
    const count = try Protocol.gridCellCount(view.rows, view.cols);
    var bytes = try std.ArrayList(u8).initCapacity(self.allocator, @sizeOf(Protocol.HeaderBytes) + count * 2);
    errdefer bytes.deinit(self.allocator);
    try bytes.resize(self.allocator, @sizeOf(Protocol.HeaderBytes));

    for (0..view.rows) |row| for (0..view.cols) |col| {
        const r: u16 = @intCast(row);
        const c: u16 = @intCast(col);
        const cell = view.cellInfoAt(r, c);
        if (cell.x != 0 or cell.y != 0) {
            try bytes.append(self.allocator, 255);
        } else if (cell.codepoint == 0) {
            try bytes.append(self.allocator, 0);
        } else {
            var scalars: [24]u21 = undefined;
            var encoded: [Protocol.max_cluster_bytes]u8 = undefined;
            var size: usize = 0;
            for (view.cellScalarsAt(r, c, &scalars)) |point| {
                const scalar = if (Protocol.safeScalar(point)) point else 0xfffd;
                size += std.unicode.utf8Encode(scalar, encoded[size..]) catch
                    try std.unicode.utf8Encode(0xfffd, encoded[size..]);
            }
            try bytes.append(self.allocator, @intCast(size));
            try bytes.appendSlice(self.allocator, encoded[0..size]);
        }
    };
    const header: Protocol.Header = .{
        .attachment = attachment,
        .revision = observation.semanticSequence(),
        .rows = view.rows,
        .cols = view.cols,
        .cursor_row = view.cursor_row,
        .cursor_col = view.cursor_col,
        .cursor_visible = view.cursor_visible,
        .length = @intCast(bytes.items.len - @sizeOf(Protocol.HeaderBytes)),
    };
    bytes.items[0..@sizeOf(Protocol.HeaderBytes)].* = header.encode();
    return bytes.toOwnedSlice(self.allocator);
}

fn queueSnapshot(self: *Server, peer: *Peer) !void {
    peer.deadline = try Socket.Deadline.start(turn_ms);
    peer.frame = self.snapshot(peer.attachment) catch {
        self.detach();
        return;
    };
    peer.revision = self.terminal.observation().semanticSequence();
    peer.phase = .snapshot;
}

fn servicePeer(self: *Server, ready: i16) !void {
    const peer = if (self.peer) |*peer| peer else return;
    if (ready & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) {
        self.detach();
        return;
    }
    if (peer.drive) {
        if (ready & linux.POLL.IN != 0 and !peer.drive_receipt) try self.readDrive(peer);
        const current = if (self.peer) |*present| present else return;
        if (ready & linux.POLL.OUT != 0) {
            // Finish a partially sent snapshot before any receipt. An
            // untouched snapshot does not delay an input acceptance receipt.
            if (current.drive_receipt and (current.phase != .snapshot or current.sent == 0))
                self.writeDriveReceipt(current)
            else if (current.phase == .snapshot)
                try self.writePeer(current);
        }
        return;
    }
    switch (peer.phase) {
        .snapshot, .result => if (ready & linux.POLL.OUT != 0) try self.writePeer(peer),
        .request_header, .request_body, .watch_ack, .watch_idle => if (ready & linux.POLL.IN != 0) try self.readPeer(peer),
    }
}

fn readPeer(self: *Server, peer: *Peer) !void {
    const buffer: []u8 = switch (peer.phase) {
        .request_header => peer.header[0..@sizeOf(Protocol.RequestBytes)],
        .watch_ack => peer.header[0..@sizeOf(Protocol.SeenBytes)],
        .watch_idle => peer.header[0..1],
        .request_body => peer.body[0..peer.length],
        .snapshot, .result => return,
    };
    const suffix = buffer[peer.received..];
    const count = linux.recvfrom(peer.fd, suffix.ptr, suffix.len, 0, null, null);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (count == 0) {
            self.detach();
            return;
        },
        else => {
            self.detach();
            return;
        },
    }
    peer.received += count;
    if (peer.received != buffer.len) return;
    peer.received = 0;
    switch (peer.phase) {
        .watch_ack => {
            const seen: Protocol.Seen = .{ .attachment = peer.attachment, .revision = peer.revision };
            if (!seen.matches(peer.header[0..@sizeOf(Protocol.SeenBytes)])) {
                self.detach();
                return;
            }
            peer.phase = .watch_idle;
        },
        .watch_idle => self.detach(),
        .request_header => {
            const request = Protocol.Request.decode(peer.header[0..@sizeOf(Protocol.RequestBytes)], peer.attachment) catch {
                self.detach();
                return;
            };
            peer.length = request.length;
            peer.kind = request.kind;
            peer.phase = .request_body;
        },
        .request_body => {
            // One admission point, only after the entire fenced frame is
            // received. Nothing incomplete reaches the terminal input slot.
            peer.deadline = try Socket.Deadline.start(turn_ms);
            const outcome: Protocol.ControlResult = switch (peer.kind) {
                .input => self.queueInput(buffer),
                .resize => self.resize(Protocol.Size.decode(buffer[0..@sizeOf(Protocol.Size.Bytes)])),
            };
            peer.result = outcome.encode(peer.attachment);
            peer.phase = .result;
        },
        .snapshot, .result => {},
    }
}

fn readDrive(self: *Server, peer: *Peer) !void {
    const buffer: []u8 = switch (peer.drive_read) {
        .tag => peer.header[0..4],
        .seen => peer.header[0..@sizeOf(Protocol.SeenBytes)],
        .input_header => peer.header[0..@sizeOf(Protocol.RequestBytes)],
        .input_body => peer.body[0..peer.length],
    };
    const suffix = buffer[peer.received..];
    const count = linux.recvfrom(peer.fd, suffix.ptr, suffix.len, 0, null, null);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (count == 0) {
            self.detach();
            return;
        },
        else => {
            self.detach();
            return;
        },
    }
    if (peer.drive_read == .tag and peer.received == 0)
        peer.drive_read_until = try Socket.Deadline.start(turn_ms);
    peer.received += count;
    if (peer.received < buffer.len) return;
    switch (peer.drive_read) {
        .tag => {
            peer.drive_read = if (std.mem.eql(u8, buffer, &Protocol.seen_tag))
                .seen
            else if (std.mem.eql(u8, buffer, &Protocol.input_tag))
                .input_header
            else {
                self.detach();
                return;
            };
        },
        .seen => {
            const seen: Protocol.Seen = .{ .attachment = peer.attachment, .revision = peer.revision };
            if (peer.phase != .watch_ack or !seen.matches(peer.header[0..@sizeOf(Protocol.SeenBytes)])) {
                self.detach();
                return;
            }
            peer.phase = .watch_idle;
            resetDriveRead(peer);
        },
        .input_header => {
            const request = Protocol.Request.decode(peer.header[0..@sizeOf(Protocol.RequestBytes)], peer.attachment) catch {
                self.detach();
                return;
            };
            peer.length = request.length;
            peer.received = 0;
            peer.drive_read = .input_body;
        },
        .input_body => {
            peer.drive_receipt_until = try Socket.Deadline.start(turn_ms);
            peer.result = self.queueInput(buffer).encode(peer.attachment);
            peer.drive_receipt = true;
            peer.drive_receipt_sent = 0;
            resetDriveRead(peer);
        },
    }
}

fn resetDriveRead(peer: *Peer) void {
    peer.drive_read = .tag;
    peer.received = 0;
    peer.drive_read_until = null;
}

fn writeDriveReceipt(self: *Server, peer: *Peer) void {
    const suffix = peer.result[peer.drive_receipt_sent..];
    const count = linux.sendto(peer.fd, suffix.ptr, suffix.len, linux.MSG.NOSIGNAL, null, 0);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (count == 0) {
            self.detach();
            return;
        },
        else => {
            self.detach();
            return;
        },
    }
    peer.drive_receipt_sent += count;
    if (peer.drive_receipt_sent == peer.result.len) {
        peer.drive_receipt = false;
        peer.drive_receipt_until = null;
    }
}

fn queueInput(self: *Server, bytes: []const u8) Protocol.ControlResult {
    self.terminal.queueInput(bytes) catch |err| return switch (err) {
        error.InputPending => .busy,
        error.ChildClosed => .closed,
        error.InputTooLarge => .failed,
    };
    return .accepted;
}

fn resize(self: *Server, size: Protocol.Size) Protocol.ControlResult {
    if (self.terminal.child_exit != null or self.terminal.write_closed) return .closed;
    const cells = Protocol.gridCellCount(size.rows, size.cols) catch return .invalid_size;
    std.debug.assert(cells != 0);
    self.terminal.resize(size.rows, size.cols) catch |err| return switch (err) {
        error.InvalidDimensions => .invalid_size,
        error.InputPending => .busy,
        error.NotStarted => .closed,
        else => .failed,
    };
    return .accepted;
}

fn writePeer(self: *Server, peer: *Peer) !void {
    const bytes = if (peer.phase == .snapshot) peer.frame.? else &peer.result;
    const suffix = bytes[peer.sent..];
    const count = linux.sendto(peer.fd, suffix.ptr, suffix.len, linux.MSG.NOSIGNAL, null, 0);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (count == 0) {
            self.detach();
            return;
        },
        else => {
            self.detach();
            return;
        },
    }
    peer.sent += count;
    if (peer.sent != bytes.len) return;
    if (peer.phase == .result) {
        self.detach();
        return;
    }
    self.allocator.free(peer.frame.?);
    peer.frame = null;
    peer.sent = 0;
    peer.deadline = try Socket.Deadline.start(turn_ms);
    peer.phase = if (peer.watch) .watch_ack else .request_header;
}

fn detach(self: *Server) void {
    if (self.peer) |peer| {
        if (peer.frame) |frame| self.allocator.free(frame);
        Socket.close(peer.fd);
    }
    self.peer = null;
}

test "terminal positions compact without moving or reusing identities" {
    const allocator = std.testing.allocator;
    var sessions: Sessions = .{};
    defer sessions.deinit(allocator);
    const work = try Socket.SessionName.parse("work");
    const lab = try Socket.SessionName.parse("lab");
    const command: Terminal.StartOptions = .{
        .executable = "/usr/bin/bash",
        .arguments = &.{ "--noprofile", "--norc", "-c", "IFS= read -r line; [[ $line == done ]] || exit 90; exit 7" },
        .environment = .empty,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .rows = 3,
        .cols = 32,
    };

    try sessions.create(allocator, work);
    try std.testing.expectError(error.SessionNameOccupied, sessions.create(allocator, work));
    for (1..9) |expected| {
        const entry = try sessions.startTerminal(allocator, work, command);
        try std.testing.expectEqual(@as(u64, expected), @backingInt(entry.id));
    }
    const ninth = try sessions.startTerminal(allocator, work, command);
    try std.testing.expectEqual(@as(u64, 9), @backingInt(ninth.id));
    try sessions.create(allocator, lab);
    try sessions.items.ensureTotalCapacity(allocator, max_sessions);
    const current = &sessions.items.items[sessions.find(work.slice()).?];

    // Removing from the middle preserves all later positions relative to
    // each other. Removing everything else makes ID 9 the first tab.
    try std.testing.expect(current.remove(allocator, @fromBackingInt(@intCast(4))));
    try std.testing.expectEqual(@as(u64, 5), @backingInt(current.terminals.items[3].id));
    for (1..9) |id| {
        if (id != 4) try std.testing.expect(current.remove(allocator, @fromBackingInt(@intCast(id))));
        try std.testing.expect(current.find(@fromBackingInt(@intCast(id))) == null);
    }
    try std.testing.expectEqual(@as(usize, 1), current.terminals.items.len);
    try std.testing.expectEqual(ninth.id, current.terminals.items[0].id);
    try std.testing.expectEqual(ninth.terminal, current.find(ninth.id).?);

    const next = try sessions.startTerminal(allocator, work, command);
    try std.testing.expectEqual(@as(u64, 10), @backingInt(next.id));
    try std.testing.expectEqual(next.id, current.terminals.items[1].id);
    try std.testing.expect(current.remove(allocator, ninth.id));
    try std.testing.expectEqual(next.id, current.terminals.items[0].id);
    try std.testing.expect(!current.remove(allocator, ninth.id));
    try std.testing.expect(current.find(ninth.id) == null);
    try next.terminal.queueInput("done\n");
    try std.testing.expectEqual(Terminal.ChildExit{ .code = 7 }, try next.terminal.runUntilExit(2000));

    const independent = try sessions.startTerminal(allocator, lab, command);
    try std.testing.expectEqual(@as(u64, 11), @backingInt(independent.id));
    current.terminals.items[0].label = try Protocol.Inventory.Caption.parse("Build");
    const inventory = try sessions.inventoryFrame(allocator);
    defer allocator.free(inventory);
    var output: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try Protocol.Inventory.write(inventory[@sizeOf(Protocol.Inventory.ReplyHeader)..], &writer);
    try std.testing.expectEqualStrings("work\n  10\t1 · Build\nlab\n  11\tterm1\n", writer.buffered());
    try std.testing.expect(current.find(independent.id) == null);
    try std.testing.expect(sessions.remove(allocator, work.slice()));
    const other = &sessions.items.items[sessions.find(lab.slice()).?];
    try std.testing.expectEqual(independent.terminal, other.find(independent.id).?);
    try independent.terminal.queueInput("done\n");
    try std.testing.expectEqual(Terminal.ChildExit{ .code = 7 }, try independent.terminal.runUntilExit(2000));
    sessions.last_terminal_id = std.math.maxInt(u64);
    try std.testing.expectError(error.TerminalIdExhausted, sessions.startTerminal(allocator, lab, command));
    try std.testing.expectEqual(@as(usize, 1), other.terminals.items.len);
}

test "loopback reconnect observes the same child after canonical progress while detached" {
    const config = try Config.parse("return {listen={host='127.0.0.1',port=0}}");
    var loop = try Server.initTest(std.testing.allocator, config.listen, .{
        .executable = "/usr/bin/bash",
        .arguments = &.{
            "--noprofile", "--norc", "-c",
            \\set -eu
            \\/usr/bin/stty -echo
            \\printf 'before:%s;\033[2;3H界\033[2;6Hé\033[3;1Hend\033[2;7H' "$$"
            \\IFS= read -r advance
            \\[[ $advance == advance ]] || exit 90
            \\printf '\033[1;1H\033[2Kafter:%s;\033[2;7H' "$$"
            \\IFS= read -r finish
            \\[[ $finish == finish ]] || exit 91
            \\exit 7
        },
        .environment = .empty,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .rows = 3,
        .cols = 32,
    });
    defer loop.deinit();
    const terminal = loop.terminal;
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &loop.listener.endpoint.tcp.bytes);

    try waitForRow(&loop, "before:");
    {
        const invalid = try Socket.connect(loop.listener.endpoint);
        defer Socket.close(invalid);
        try stepTest(&loop);
        try sendTest(invalid, &.{ 'H', 'S', 6, 1 });
        try stepTest(&loop);
        try std.testing.expect(loop.peer == null);
    }
    const before = blk: {
        const first = try Socket.connect(loop.listener.endpoint);
        defer Socket.close(first);
        try stepTest(&loop);
        const request = (Protocol.Attach{ .kind = .once, .terminal = 1 }).encode();
        try sendTest(first, request[0..2]);
        try stepTest(&loop);
        try std.testing.expect(loop.peer == null);
        try std.testing.expectEqual(@as(usize, 2), loop.hellos[0].?.received);
        try sendTest(first, request[2..8]);
        try stepTest(&loop);
        try stepTest(&loop);
        try std.testing.expect(loop.peer == null);
        try std.testing.expectEqual(@as(usize, 8), loop.hellos[0].?.received);
        try sendTest(first, request[8..]);
        const snap = try receiveSnapshot(&loop, first);
        const incomplete = (Protocol.Request{ .kind = .input, .attachment = snap.attachment, .length = 6 }).encode();
        try sendTest(first, &incomplete);
        try stepTest(&loop);
        try sendTest(first, "wrong");
        for (0..40) |_| {
            if (loop.peer.?.received == 5) break;
            try stepTest(&loop);
        }
        try std.testing.expectEqual(Phase.request_body, loop.peer.?.phase);
        try std.testing.expectEqual(@as(usize, 5), loop.peer.?.received);
        break :blk snap;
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

    const second = try Socket.connect(loop.listener.endpoint);
    defer Socket.close(second);
    try stepTest(&loop);
    try sendTest(second, &(Protocol.Attach{ .kind = .once }).encode());
    const after = try receiveSnapshot(&loop, second);
    try std.testing.expect(std.mem.startsWith(u8, &after.row, "after:"));
    try std.testing.expectEqual(pid, try parsePid(after.row[6..]));
    try std.testing.expect(after.revision > before.revision);
    try std.testing.expect(after.attachment > before.attachment);
    const finish = "finish\n";
    const request = (Protocol.Request{ .kind = .input, .attachment = after.attachment, .length = finish.len }).encode();
    try sendTest(second, &request);
    try stepTest(&loop);
    try sendTest(second, finish);
    var receipt: Protocol.ResultBytes = undefined;
    try receiveTest(&loop, second, &receipt);
    try std.testing.expectEqual(Protocol.ControlResult.accepted, try Protocol.ControlResult.decode(&receipt, after.attachment));
    for (0..120) |_| {
        if (terminal.output_closed and terminal.child_exit != null) break;
        try stepTest(&loop);
    }
    try std.testing.expect(terminal.output_closed);
    try std.testing.expectEqual(@as(?Terminal.ChildExit, .{ .code = 7 }), terminal.child_exit);
}

test "empty connects cannot claim the attachment; hello slots are bounded and expire" {
    var server = try Server.initTest(std.testing.allocator, .{ .tcp = .loopback(0) }, .{
        .executable = "/usr/bin/bash",
        .arguments = &.{ "--noprofile", "--norc", "-c", "IFS= read -r unused" },
        .environment = .empty,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .rows = 3,
        .cols = 32,
    });
    defer server.deinit();

    var empty: [hello_capacity]linux.fd_t = undefined;
    var opened: usize = 0;
    defer for (empty[0..opened]) |fd| Socket.close(fd);
    for (&empty, 0..) |*fd, index| {
        fd.* = try Socket.connect(server.listener.endpoint);
        opened += 1;
        try stepTest(&server);
        try std.testing.expect(server.hellos[index] != null);
    }
    try std.testing.expect(server.peer == null);
    try std.testing.expectEqual(@as(u64, 0), server.last_attachment);

    const overflow = try Socket.connect(server.listener.endpoint);
    defer Socket.close(overflow);
    try stepTest(&server);
    try expectClosedTest(overflow);

    // Move only this candidate's clock to expiry, without sleeping. The
    // others are still connected when the next candidate sends its hello.
    server.hellos[0].?.deadline = .{ .ns = 0 };
    try stepTest(&server);
    try expectClosedTest(empty[0]);
    try std.testing.expect(server.hellos[1] != null);

    const watcher = try Socket.connect(server.listener.endpoint);
    defer Socket.close(watcher);
    try stepTest(&server);
    const request = (Protocol.Attach{ .kind = .watch }).encode();
    try sendTest(watcher, request[0..2]);
    try stepTest(&server);
    try std.testing.expectEqual(@as(usize, 2), server.hellos[0].?.received);
    try std.testing.expect(server.peer == null);
    try sendTest(watcher, request[2..]);
    const first = try receiveWatchHeader(&server, watcher);
    try std.testing.expectEqual(@as(u64, 1), first.attachment);

    for (empty[1..], server.hellos[1..]) |fd, slot| {
        try std.testing.expect(slot == null);
        try expectClosedTest(fd);
    }
    const contender = try Socket.connect(server.listener.endpoint);
    defer Socket.close(contender);
    try stepTest(&server);
    try sendTest(contender, &(Protocol.Attach{ .kind = .once }).encode());
    try stepTest(&server);
    try stepTest(&server);
    try expectClosedTest(contender);
    try std.testing.expectEqual(first.attachment, server.peer.?.attachment);
}

fn expectClosedTest(fd: linux.fd_t) !void {
    var unexpected: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.recvfrom(fd, &unexpected, unexpected.len, 0, null, null));
}

test "watch holds one frame while the terminal advances and then sends the latest cut" {
    try exerciseWatch(false);
}

test "duplex receives two input receipts before acknowledging the pending view" {
    try exerciseWatch(true);
}

fn exerciseWatch(drive: bool) !void {
    var server = try Server.initTest(std.testing.allocator, .{ .tcp = .loopback(0) }, .{
        .executable = "/usr/bin/bash",
        .arguments = &.{
            "--noprofile", "--norc", "-c",
            \\set -eu
            \\/usr/bin/stty -echo
            \\printf 'before:0;\033[2;7H'
            \\IFS= read -r first
            \\printf '\033[1;1H\033[2Kafter:1;\033[2;7H'
            \\IFS= read -r second
            \\printf '\033[1;1H\033[2Kafter:2;\033[2;7H'
            \\IFS= read -r finish
        },
        .environment = .empty,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .rows = 3,
        .cols = 32,
    });
    defer server.deinit();
    const terminal = server.terminal;
    try waitForRow(&server, "before:0");
    const watcher = try Socket.connect(server.listener.endpoint);
    defer Socket.close(watcher);
    try stepTest(&server);
    try sendTest(watcher, &(Protocol.Attach{ .kind = if (drive) .drive else .watch, .terminal = 1 }).encode());
    const first = try receiveWatchHeader(&server, watcher);

    if (drive) try sendDriveTest(&server, watcher, first.attachment, "advance\n") else try terminal.queueInput("advance\n");
    try waitForRow(&server, "after:1");
    if (drive) try sendDriveTest(&server, watcher, first.attachment, "advance\n") else try terminal.queueInput("advance\n");
    try waitForRow(&server, "after:2");

    try std.testing.expectEqual(Phase.watch_ack, server.peer.?.phase);
    try std.testing.expect(server.peer.?.frame == null);
    var unexpected: [1]u8 = undefined;
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.recvfrom(watcher, &unexpected, unexpected.len, 0, null, null)));

    const seen = (Protocol.Seen{ .attachment = first.attachment, .revision = first.revision }).encode();
    try sendTest(watcher, &seen);
    const latest = try receiveWatchHeader(&server, watcher);
    try std.testing.expectEqual(first.attachment, latest.attachment);
    try std.testing.expect(latest.revision > first.revision);
    try std.testing.expectEqual(terminal.observation().semanticSequence(), latest.revision);
}

fn sendDriveTest(server: *Server, socket: linux.fd_t, attachment: u64, payload: []const u8) !void {
    const header = (Protocol.Request{ .kind = .input, .attachment = attachment, .length = @intCast(payload.len) }).encode();
    try sendTest(socket, &header);
    try sendTest(socket, payload);
    var receipt: Protocol.ResultBytes = undefined;
    try receiveTest(server, socket, &receipt);
    try std.testing.expectEqual(Protocol.ControlResult.accepted, try Protocol.ControlResult.decode(&receipt, attachment));
}

fn receiveWatchHeader(server: *Server, socket: linux.fd_t) !Protocol.Header {
    var bytes: Protocol.HeaderBytes = undefined;
    try receiveTest(server, socket, &bytes);
    const header = try Protocol.Header.decode(&bytes);
    const body = try std.testing.allocator.alloc(u8, header.length);
    defer std.testing.allocator.free(body);
    try receiveTest(server, socket, body);
    try Protocol.validate(header, body);
    return header;
}

fn sendTest(fd: linux.fd_t, request: []const u8) !void {
    try std.testing.expectEqual(request.len, linux.sendto(fd, request.ptr, request.len, linux.MSG.NOSIGNAL, null, 0));
}

const TestSnapshot = struct { attachment: u64, revision: u64, row: [32]u8 };

fn receiveSnapshot(loop: *Server, fd: linux.fd_t) !TestSnapshot {
    var bytes: Protocol.HeaderBytes = undefined;
    try receiveTest(loop, fd, &bytes);
    const header = try Protocol.Header.decode(&bytes);
    try std.testing.expectEqual(@as(u16, 3), header.rows);
    try std.testing.expectEqual(@as(u16, 32), header.cols);
    const allocator = std.testing.allocator;
    const body = try allocator.alloc(u8, header.length);
    defer allocator.free(body);
    try receiveTest(loop, fd, body);
    try Protocol.validate(header, body);
    const view = loop.terminal.observation().semanticView(0);
    try std.testing.expectEqual(view.cursor_row, header.cursor_row);
    try std.testing.expectEqual(view.cursor_col, header.cursor_col);
    try std.testing.expectEqual(view.cursor_visible, header.cursor_visible);
    try std.testing.expectEqual(@as(u16, 1), header.cursor_row);
    try std.testing.expectEqual(@as(u16, 6), header.cursor_col);
    var cells: Protocol.Cells = .{ .remaining = body };
    var row: [32]u8 = @splat(' ');
    for (0..header.rows) |r| for (0..header.cols) |c| {
        const decoded = try cells.next();
        const canonical = view.cellInfoAt(@intCast(r), @intCast(c));
        if (canonical.x != 0 or canonical.y != 0) {
            try std.testing.expect(decoded == .continuation);
        } else if (canonical.codepoint == 0) {
            try std.testing.expect(decoded == .blank);
        } else {
            try std.testing.expect(decoded == .text);
            var expected: [24]u21 = undefined;
            const scalars = view.cellScalarsAt(@intCast(r), @intCast(c), &expected);
            const utf8 = try std.unicode.Utf8View.init(decoded.text);
            var actual = utf8.iterator();
            for (scalars) |scalar| try std.testing.expectEqual(@as(?u21, scalar), actual.nextCodepoint());
            try std.testing.expectEqual(@as(?u21, null), actual.nextCodepoint());
            if (r == 0) row[c] = decoded.text[0];
        }
        if (r == 1) switch (c) {
            0, 1, 4, 6, 31 => try std.testing.expect(decoded == .blank),
            2 => try std.testing.expectEqualStrings("界", decoded.text),
            3 => try std.testing.expect(decoded == .continuation),
            5 => try std.testing.expectEqualStrings("é", decoded.text),
            else => {},
        };
    };
    try std.testing.expectEqual(@as(usize, 0), cells.remaining.len);
    return .{ .attachment = header.attachment, .revision = header.revision, .row = row };
}

fn receiveTest(loop: *Server, fd: linux.fd_t, output: []u8) !void {
    var received: usize = 0;
    for (0..1024) |_| {
        const bytes = output[received..][0..@min(3, output.len - received)];
        const n = linux.recvfrom(fd, bytes.ptr, bytes.len, 0, null, null);
        switch (linux.errno(n)) {
            .AGAIN, .INTR => try stepTest(loop),
            .SUCCESS => {
                if (n == 0) return error.UnexpectedPeerEof;
                received += n;
                if (received == output.len) return;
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
        if (match) for (prefix.len..32) |index| {
            if (view.cellAt(0, @intCast(index)) == ';' and view.cursor_row == 1 and view.cursor_col == 6) return;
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
