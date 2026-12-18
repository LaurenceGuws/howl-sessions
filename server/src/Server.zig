//! Owns sessions and services each terminal and attachment on one readiness loop.
const Server = @This();
const std = @import("std");
const linux = std.os.linux;
const Terminal = @import("Terminal.zig");
const Config = @import("Config.zig");

const Socket = @import("Socket.zig");
const Protocol = @import("Protocol.zig");
const InputPlan = @import("InputPlan.zig");
const Plan = Protocol.InputPlan;
const turn_ms = 3000;
const hello_capacity = 4;
const Hello = struct {
    fd: linux.fd_t,
    deadline: Socket.Deadline,
    bytes: [@sizeOf(Plan.FrameHeader) + Plan.max_bytes]u8 = undefined,
    received: usize = 0,
    reply: ?[]u8 = null,
};
const DriveRead = enum { tag, seen, control_header, control_body };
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
    // A history request can publish a new frame without a VT change.
    revision: u64 = 0,
    source_revision: u64 = 0,
    // Freeze this peer's view, not the PTY or its canonical history.
    history_offset: u16 = 0,
    view_changed: bool = false,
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
    keep_empty: bool = false,
    // Removing a tab changes its neighbours' positions, never their IDs.
    last_terminal_id: u64 = 0,
    terminals: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        id: TerminalId,
        terminal: *Terminal,
        label: Protocol.Inventory.Caption = .{},
        peer: ?Peer = null,
        incarnation: u64,
        input: InputPlan = .{},

        fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
            self.detach(allocator);
            self.input.deinit(allocator);
            self.terminal.deinit();
            allocator.destroy(self.terminal);
        }

        // Losing a controller leaves the PTY and its VT intact.
        fn detach(self: *Entry, allocator: std.mem.Allocator) void {
            const peer = self.peer orelse return;
            if (peer.frame) |frame| allocator.free(frame);
            Socket.close(peer.fd);
            self.peer = null;
        }

        fn completed(self: *const Entry) ?Terminal.ChildExit {
            const result = self.terminal.child_exit orelse return null;
            if (!self.terminal.output_closed) return null;
            if (self.peer) |peer| {
                if (peer.watch and (peer.drive_receipt or peer.phase != .watch_idle or
                    peer.source_revision != self.terminal.observation().semanticSequence())) return null;
            }
            return result;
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
            var entry_to_remove = self.terminals.orderedRemove(index);
            entry_to_remove.deinit(allocator);
            return true;
        }
        return false;
    }

    fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        for (self.terminals.items) |*entry| entry.deinit(allocator);
        self.terminals.deinit(allocator);
    }
};

const Sessions = struct {
    items: std.ArrayList(Session) = .empty,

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

    fn startTerminal(self: *Sessions, allocator: std.mem.Allocator, name: Socket.SessionName, options: Terminal.StartOptions) !*Session.Entry {
        const index = self.find(name.slice()) orelse return error.SessionMissing;
        const session = &self.items.items[index];
        if (session.terminals.items.len == max_terminals_per_session) return error.TerminalLimit;
        const next = std.math.add(u64, session.last_terminal_id, 1) catch return error.TerminalIdExhausted;
        try session.terminals.ensureUnusedCapacity(allocator, 1);
        // PTY and VT storage must not move when the session index grows.
        const terminal = try allocator.create(Terminal);
        errdefer allocator.destroy(terminal);
        const incarnation = try terminalIncarnation();
        try terminal.start(allocator, options);
        const entry: Session.Entry = .{ .id = @fromBackingInt(@intCast(next)), .terminal = terminal, .incarnation = incarnation };
        session.terminals.appendAssumeCapacity(entry);
        session.last_terminal_id = next;
        return &session.terminals.items[session.terminals.items.len - 1];
    }

    fn remove(self: *Sessions, allocator: std.mem.Allocator, name: []const u8) bool {
        const index = self.find(name) orelse return false;
        var session = self.items.orderedRemove(index);
        session.deinit(allocator);
        return true;
    }

    fn select(self: *Sessions, name: []const u8, terminal: u64) ?*Session.Entry {
        const index = self.find(name) orelse return null;
        for (self.items.items[index].terminals.items) |*entry| {
            if (@backingInt(entry.id) != terminal) continue;
            if (entry.terminal.output_closed and entry.terminal.child_exit != null) return null;
            return entry;
        }
        return null;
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

fn terminalIncarnation() !u64 {
    while (true) {
        var id: u64 = 0;
        const bytes = std.mem.asBytes(&id);
        const count = linux.getrandom(bytes.ptr, bytes.len, 0);
        if (linux.errno(count) == .INTR) continue;
        if (count != bytes.len) return error.TerminalIdentityUnavailable;
        // Preserve exact JSON integer round-trips in browser and CLI clients.
        id = @as(u53, @truncate(id));
        if (id != 0) return id;
    }
}

allocator: std.mem.Allocator,
sessions: Sessions,
wake: Terminal.ChildWake,
listener: Socket.Listener,
startup: Terminal.StartOptions,
hellos: [hello_capacity]?Hello = @splat(null),
last_attachment: u64 = 0,
last_exit: Terminal.ChildExit = .{ .code = 0 },
named_management: bool = false,
keep_listening_empty: bool = false,

fn initTest(allocator: std.mem.Allocator, address: Socket.Endpoint, options: Terminal.StartOptions) !Server {
    var listener = try openListener(address);
    errdefer listener.deinit();
    return ownListener(allocator, listener, try Socket.SessionName.parse("test"), options, .{}, 1);
}

/// Reserves the endpoint before launching any child.
pub fn openListener(address: Socket.Endpoint) !Socket.Listener {
    return Socket.Listener.open(address, hello_capacity);
}

/// Owns the listener, optionally bootstrapping one session and its terminals.
/// Borrows the startup argv and environment for the server lifetime.
pub fn ownListener(allocator: std.mem.Allocator, listener: Socket.Listener, session_name: Socket.SessionName, options: Terminal.StartOptions, label: Protocol.Inventory.Caption, count: usize) !Server {
    if (count > max_terminals_per_session) return error.InvalidTerminalCount;
    var sessions: Sessions = .{};
    errdefer sessions.deinit(allocator);
    if (count != 0) {
        try sessions.create(allocator, session_name);
        for (0..count) |index| {
            const entry = try sessions.startTerminal(allocator, session_name, options);
            if (index == 0) entry.label = label;
        }
    }
    var wake = try Terminal.ChildWake.open();
    errdefer wake.deinit();
    // A child may already have exited before the signal mask was installed.
    for (sessions.items.items) |session| for (session.terminals.items) |entry| try entry.terminal.observeChildExit();
    return .{
        .allocator = allocator,
        .sessions = sessions,
        .wake = wake,
        .listener = listener,
        .startup = options,
        .keep_listening_empty = count == 0,
    };
}

/// Releases pending sockets, the listener, and the owned terminals.
pub fn deinit(self: *Server) void {
    for (&self.hellos) |*slot| self.closeHello(slot);
    self.listener.deinit();
    self.sessions.deinit(self.allocator);
    self.wake.deinit();
    self.* = undefined;
}

/// Result of one readiness turn.
pub const Turn = union(enum) { more, stop, retire, finished: Terminal.ChildExit };

/// One bounded readiness turn. Terminal work does not require a socket event.
pub fn step(self: *Server, timeout_ms: i32, shutdown_fd: ?linux.fd_t) !Turn {
    var wait_ms = timeout_ms;
    const disabled: linux.pollfd = .{ .fd = -1, .events = 0 };
    var fds: [3 + hello_capacity + 2 * max_sessions * max_terminals_per_session]linux.pollfd = undefined;
    fds[0] = .{ .fd = shutdown_fd orelse -1, .events = linux.POLL.IN };
    fds[1] = .{ .fd = self.wake.fd, .events = linux.POLL.IN };
    fds[2] = .{ .fd = self.listener.fd, .events = linux.POLL.IN };
    const hello_fds = fds[3..][0..hello_capacity];
    var end: usize = 3 + hello_capacity;

    var session_index: usize = 0;
    while (session_index < self.sessions.items.items.len) {
        const session = &self.sessions.items.items[session_index];
        var index: usize = 0;
        while (index < session.terminals.items.len) {
            const entry = &session.terminals.items[index];
            if (try entry.input.turn(entry.terminal, self.allocator)) |limit|
                wait_ms = if (wait_ms < 0) limit else @min(wait_ms, limit);
            if (entry.peer) |*peer| {
                if (peer.history_offset != 0 and (entry.terminal.observation().semanticView(peer.history_offset).history_offset == 0 or
                    (entry.terminal.child_exit != null and entry.terminal.output_closed)))
                {
                    peer.history_offset = 0;
                    peer.view_changed = true;
                }
                if (peer.phase == .watch_idle and (peer.view_changed or (peer.history_offset == 0 and
                    peer.source_revision != entry.terminal.observation().semanticSequence())))
                    try self.queueSnapshot(entry, peer);
            }
            if (entry.peer) |*peer| {
                const limit = try peerWait(peer);
                if (limit == 0) entry.detach(self.allocator) else if (limit > 0)
                    wait_ms = if (wait_ms < 0) limit else @min(wait_ms, limit);
            }
            // A timed-out peer may have been the final owner keeping a
            // drained terminal alive. Retire it before blocking in poll.
            if (entry.completed()) |result| {
                self.last_exit = result;
                var retired = session.terminals.orderedRemove(index);
                retired.deinit(self.allocator);
                continue;
            }
            fds[end] = try entry.terminal.pollMaster();
            fds[end + 1] = disabled;
            if (entry.peer) |peer| {
                const frame_writable = peer.phase == .snapshot or peer.phase == .result;
                const readable = if (peer.drive) !peer.drive_receipt else !frame_writable;
                const writable = frame_writable or peer.drive_receipt;
                fds[end + 1] = .{
                    .fd = peer.fd,
                    .events = (if (readable) @as(i16, linux.POLL.IN) else 0) |
                        (if (writable) @as(i16, linux.POLL.OUT) else 0),
                };
            }
            end += 2;
            index += 1;
        }
        if (session.terminals.items.len == 0 and !session.keep_empty) {
            var retired = self.sessions.items.orderedRemove(session_index);
            retired.deinit(self.allocator);
        } else session_index += 1;
    }
    const finishing = !self.keep_listening_empty and self.sessions.items.items.len == 0;
    if (finishing) fds[2] = disabled;
    var replies_pending = false;
    for (&self.hellos, hello_fds) |*slot, *observed| {
        observed.* = disabled;
        const hello = slot.* orelse continue;
        if (finishing and hello.reply == null) {
            self.closeHello(slot);
            continue;
        }
        const limit = try hello.deadline.remaining();
        if (limit == 0) {
            self.closeHello(slot);
            continue;
        }
        wait_ms = if (wait_ms < 0) limit else @min(wait_ms, limit);
        replies_pending = replies_pending or hello.reply != null;
        observed.* = .{ .fd = hello.fd, .events = if (hello.reply == null) linux.POLL.IN else linux.POLL.OUT };
    }
    if (finishing and !replies_pending) return .{ .finished = self.last_exit };
    switch (linux.errno(linux.poll(&fds, end, wait_ms))) {
        .SUCCESS => {},
        .INTR => return .more,
        else => return error.PollFailed,
    }

    if (fds[0].revents & linux.POLL.IN != 0) return .stop;
    if (fds[0].revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0)
        return error.ShutdownDescriptorFailed;
    const child_woke = try self.wake.consume(fds[1].revents);
    var index: usize = 3 + hello_capacity;
    for (self.sessions.items.items) |*session| for (session.terminals.items) |*entry| {
        if (child_woke) try entry.terminal.observeChildExit();
        try entry.terminal.serviceMaster(fds[index].revents);
        if (entry.peer) |*peer| if (try peerWait(peer) == 0) {
            entry.detach(self.allocator);
        };
        try self.servicePeer(entry, fds[index + 1].revents);
        index += 2;
    };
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

    const end: usize = if (hello.received < 4)
        4
    else if (std.mem.eql(u8, hello.bytes[0..4], &Plan.request_tag)) plan: {
        const header_len = @sizeOf(Plan.FrameHeader);
        if (hello.received < header_len) break :plan header_len;
        const len = Plan.length(Plan.request_tag, hello.bytes[0..header_len]) catch {
            self.closeHello(slot);
            return false;
        };
        break :plan header_len + len;
    } else if (std.mem.eql(u8, hello.bytes[0..4], &Protocol.Change.request_tag))
        @sizeOf(Protocol.Change.Bytes)
    else if (std.mem.eql(u8, hello.bytes[0..4], &Protocol.Scrollback.request_tag))
        @sizeOf(Protocol.Scrollback.Bytes)
    else
        @sizeOf(Protocol.Attach.Bytes);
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
    const scrollback = std.mem.startsWith(u8, &Protocol.Scrollback.request_tag, prefix);
    const manage = self.named_management and self.listener.endpoint == .unix;
    const status = manage and std.mem.startsWith(u8, &Protocol.manage_status, prefix);
    const stop = manage and std.mem.startsWith(u8, &Protocol.manage_stop, prefix);
    const change = manage and std.mem.startsWith(u8, &Protocol.Change.request_tag, prefix);
    const plan = manage and std.mem.startsWith(u8, &Plan.request_tag, prefix);
    if (kind == null and !status and !stop and !inventory and !change and !plan and !scrollback) {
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
    if (scrollback) {
        if (hello.received != @sizeOf(Protocol.Scrollback.Bytes)) return false;
        hello.reply = self.scrollbackFrame(hello.bytes[0..@sizeOf(Protocol.Scrollback.Bytes)]) catch {
            self.closeHello(slot);
            return false;
        };
        hello.received = 0;
        return false;
    }
    if (plan) {
        const header_len = @sizeOf(Plan.FrameHeader);
        if (hello.received < header_len) return false;
        const len = Plan.length(Plan.request_tag, hello.bytes[0..header_len]) catch {
            self.closeHello(slot);
            return false;
        };
        if (hello.received != header_len + len) return false;
        hello.reply = self.planReply(hello.bytes[header_len..hello.received]) catch {
            self.closeHello(slot);
            return false;
        };
        hello.received = 0;
        return false;
    }
    if (change) {
        if (hello.received != @sizeOf(Protocol.Change.Bytes)) return false;
        const reply = self.allocator.alloc(u8, @sizeOf(Protocol.Change.Result.Frame)) catch {
            self.closeHello(slot);
            return false;
        };
        hello.reply = reply;
        hello.received = 0;
        const request = Protocol.Change.decode(hello.bytes[0..@sizeOf(Protocol.Change.Bytes)]) catch {
            reply[0..@sizeOf(Protocol.Change.Result.Frame)].* = (Protocol.Change.Result{ .status = .invalid }).encode();
            return false;
        };
        var result: Protocol.Change.Result = .{ .status = .ok };
        result.status = try self.applyChange(request, &result.created);
        reply[0..@sizeOf(Protocol.Change.Result.Frame)].* = result.encode();
        return false;
    }
    if (status or stop) {
        // A management connection never claims the PTY peer. A four-byte
        // receipt fits on this fresh stream; never wait on a management peer.
        const written = linux.sendto(hello.fd, &Protocol.manage_ack, Protocol.manage_ack.len, linux.MSG.NOSIGNAL, null, 0);
        self.closeHello(slot);
        return stop and written == Protocol.manage_ack.len;
    }
    if (hello.received != @sizeOf(Protocol.Attach.Bytes)) return false;
    const request = Protocol.Attach.decode(kind.?, hello.bytes[0..@sizeOf(Protocol.Attach.Bytes)]) catch {
        self.closeHello(slot);
        return false;
    };
    const entry = self.sessions.select(request.session, request.terminal) orelse {
        hello.reply = self.allocator.dupe(u8, &Protocol.terminal_missing) catch {
            self.closeHello(slot);
            return false;
        };
        hello.received = 0;
        return false;
    };
    if (entry.peer != null) {
        self.closeHello(slot);
        return false;
    }
    const attachment = std.math.add(u64, self.last_attachment, 1) catch {
        self.closeHello(slot);
        return false;
    };
    entry.peer = .{ .fd = hello.fd, .deadline = hello.deadline, .attachment = attachment, .watch = request.kind != .once, .drive = request.kind == .drive };
    self.last_attachment = attachment;
    slot.* = null; // This terminal now owns the descriptor.
    try self.queueSnapshot(entry, &entry.peer.?);
    return false;
}

fn planReply(self: *Server, bytes: []const u8) ![]u8 {
    const result = self.planRequest(bytes);
    const payload = try std.json.Stringify.valueAlloc(self.allocator, result, .{});
    defer self.allocator.free(payload);
    const header = try Plan.header(Plan.reply_tag, payload.len);
    const reply = try self.allocator.alloc(u8, header.len + payload.len);
    @memcpy(reply[0..header.len], &header);
    @memcpy(reply[header.len..], payload);
    return reply;
}

fn planRequest(self: *Server, bytes: []const u8) Plan.Reply {
    const parsed = std.json.parseFromSlice(Plan.Request, self.allocator, bytes, .{}) catch return .{ .code = .invalid };
    defer parsed.deinit();
    const request = parsed.value;
    const entry = self.sessions.select(request.session, request.terminal) orelse return .{ .code = .missing };
    var code: @FieldType(Plan.Reply, "code") = .ok;
    switch (request.op) {
        .status => if (request.steps != null or request.id != null or request.incarnation != null) {
            code = .invalid;
        },
        .run => run: {
            if (request.steps == null or request.id != null) {
                code = .invalid;
                break :run;
            }
            if (request.incarnation) |expected| if (expected != entry.incarnation) {
                code = .stale;
                break :run;
            };
            if (entry.peer != null or entry.terminal.inputPending() or entry.input.active != null) {
                code = .busy;
                break :run;
            }
            if (entry.input.last) |last| if (last.outcome == .unknown) {
                code = .failed;
                break :run;
            };
            const view = entry.terminal.observation().semanticView(0);
            entry.input.start(self.allocator, request.steps.?, view.rows, view.cols) catch |err| {
                code = if (err == error.InvalidPlan) .invalid else .failed;
            };
        },
        .cancel => cancel: {
            if (request.steps != null or request.id == null or request.incarnation == null) {
                code = .invalid;
                break :cancel;
            }
            if (request.incarnation.? != entry.incarnation) {
                code = .stale;
                break :cancel;
            }
            entry.input.cancel(request.id.?) catch {
                code = .stale;
            };
        },
    }
    return .{ .code = code, .incarnation = entry.incarnation, .active = if (entry.input.active) |active| active.progress else null, .last = entry.input.last };
}

fn applyChange(self: *Server, request: Protocol.Change, created: *u64) !Protocol.Change.Status {
    const name = Socket.SessionName.parse(request.session) catch return .invalid;
    if (request.kind == .session_new) {
        self.sessions.create(self.allocator, name) catch |err| return switch (err) {
            error.SessionNameOccupied => .session_occupied,
            error.SessionLimit => .session_limit,
            else => .failed,
        };
        self.sessions.items.items[self.sessions.items.items.len - 1].keep_empty = true;
        return .ok;
    }
    const index = self.sessions.find(name.slice()) orelse return .session_missing;
    const session = &self.sessions.items.items[index];
    switch (request.kind) {
        .session_rename => {
            const next = Socket.SessionName.parse(request.value) catch return .invalid;
            if (self.sessions.find(next.slice())) |other| if (other != index) return .session_occupied;
            session.name = next;
        },
        .session_remove => {
            if (session.terminals.items.len != 0) return .session_not_empty;
            if (!self.sessions.remove(self.allocator, name.slice())) return .session_missing;
        },
        .terminal_new => return self.openTerminal(session, created),
        .terminal_rename => {
            const caption = Protocol.Inventory.Caption.parse(request.value) catch return .invalid;
            for (session.terminals.items) |*entry| {
                if (@backingInt(entry.id) != request.terminal) continue;
                entry.label = caption;
                return .ok;
            }
            return .terminal_missing;
        },
        .terminal_remove => {
            if (!session.remove(self.allocator, @fromBackingInt(request.terminal))) return .terminal_missing;
        },
        .session_new => return .invalid,
    }
    return .ok;
}

fn openTerminal(self: *Server, session: *Session, created: *u64) !Protocol.Change.Status {
    if (session.terminals.items.len == max_terminals_per_session) return .terminal_limit;
    const result: Protocol.Change.Status = launched: {
        self.wake.restoreBeforeSpawn();
        defer self.wake.blockAfterSpawn();
        const entry = self.sessions.startTerminal(self.allocator, session.name, self.startup) catch break :launched .terminal_start_failed;
        created.* = @backingInt(entry.id);
        break :launched .ok;
    };
    // A concurrent exit can lose its notification while the mask is restored.
    // Recheck all PTYs, including on failed exec, before returning to poll.
    for (self.sessions.items.items) |*current| for (current.terminals.items) |*entry|
        try entry.terminal.observeChildExit();
    return result;
}

fn scrollbackFrame(self: *Server, bytes: *const Protocol.Scrollback.Bytes) ![]u8 {
    const Scrollback = Protocol.Scrollback;
    const request = try Scrollback.decode(bytes);
    if (self.listener.endpoint != .unix)
        return self.allocator.dupe(u8, &Scrollback.reply(.unix_required, 0));
    const entry = self.sessions.select(request.session, request.terminal) orelse
        return self.allocator.dupe(u8, &Protocol.terminal_missing);
    const header_len = @sizeOf(Scrollback.Reply);
    const buffer = try self.allocator.alloc(u8, header_len + Scrollback.max_bytes);
    errdefer self.allocator.free(buffer);
    var out = std.Io.Writer.fixed(buffer[header_len..]);
    const status: Scrollback.Status = status: {
        entry.terminal.writeScrollback(request.lines, &out) catch |err| switch (err) {
            error.ScrollbackAlternateScreen => break :status .alternate,
            error.WriteFailed => break :status .too_large,
            else => return err,
        };
        break :status .ok;
    };
    const length = if (status == .ok) out.end else 0;
    buffer[0..header_len].* = Scrollback.reply(status, @intCast(length));
    return self.allocator.realloc(buffer, header_len + length);
}

fn snapshotColor(color: @import("howl_vt").Terminal.Color) Protocol.Color {
    return switch (color.colorKind()) {
        .default => .default,
        .indexed => .indexed(@intCast(color.colorValue())),
        .rgb, .rgba => .rgb(@truncate(color.colorValue())),
    };
}

fn snapshotCursor(shape: @import("howl_vt").Terminal.CursorShape) Protocol.CursorShape {
    return switch (shape) {
        .block => .block,
        .underline => .underline,
        .bar => .bar,
        .none => .none,
    };
}

fn snapshot(self: *Server, terminal: *const Terminal, peer: *const Peer, revision: u64) ![]u8 {
    const observation = terminal.observation();
    const view = observation.semanticView(peer.history_offset);
    const count = try Protocol.gridCellCount(view.rows, view.cols);
    var bytes = try std.ArrayList(u8).initCapacity(self.allocator, @sizeOf(Protocol.HeaderBytes) + count * 2);
    errdefer bytes.deinit(self.allocator);
    try bytes.resize(self.allocator, @sizeOf(Protocol.HeaderBytes));

    var style: Protocol.Style = .{};
    for (0..view.rows) |row| for (0..view.cols) |col| {
        const r: u16 = @intCast(row);
        const c: u16 = @intCast(col);
        const cell = view.cellInfoAt(r, c);
        if (!cell.attrs.invisible and (cell.x != 0 or cell.y != 0)) {
            try bytes.append(self.allocator, 255);
            continue;
        }
        const attrs = cell.attrs;
        const next: Protocol.Style = .{
            .fg = snapshotColor(attrs.fg),
            .bg = snapshotColor(attrs.bg),
            .flags = @as(u6, @intFromBool(attrs.bold)) |
                (@as(u6, @intFromBool(attrs.dim)) << 1) |
                (@as(u6, @intFromBool(attrs.italic)) << 2) |
                (@as(u6, @intFromBool(attrs.underline)) << 3) |
                (@as(u6, @intFromBool(attrs.reverse)) << 4) |
                (@as(u6, @intFromBool(attrs.strikethrough)) << 5),
        };
        if (!std.meta.eql(style, next)) {
            try bytes.appendSlice(self.allocator, &next.encode());
            style = next;
        }
        if (cell.codepoint == 0 or attrs.invisible) {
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
        .attachment = peer.attachment,
        .revision = revision,
        .rows = view.rows,
        .cols = view.cols,
        .cursor_row = view.cursor_row,
        .cursor_col = view.cursor_col,
        .cursor_visible = view.cursor_visible,
        .cursor_shape = snapshotCursor(view.cursor_shape),
        .cursor_blink = view.cursor_blink,
        .alternate_screen = view.is_alternate_screen,
        .history_available = self.listener.endpoint == .unix and view.history_count != 0,
        .history_offset = @intCast(view.history_offset),
        .length = @intCast(bytes.items.len - @sizeOf(Protocol.HeaderBytes)),
    };
    bytes.items[0..@sizeOf(Protocol.HeaderBytes)].* = header.encode();
    return bytes.toOwnedSlice(self.allocator);
}

fn queueSnapshot(self: *Server, entry: *Session.Entry, peer: *Peer) !void {
    peer.deadline = try Socket.Deadline.start(turn_ms);
    const source = entry.terminal.observation().semanticSequence();
    const revision = @max(source, peer.revision +| 1);
    peer.frame = self.snapshot(entry.terminal, peer, revision) catch {
        entry.detach(self.allocator);
        return;
    };
    peer.revision = revision;
    peer.source_revision = source;
    peer.view_changed = false;
    peer.phase = .snapshot;
}

fn servicePeer(self: *Server, entry: *Session.Entry, ready: i16) !void {
    const peer = if (entry.peer) |*peer| peer else return;
    if (ready & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) {
        entry.detach(self.allocator);
        return;
    }
    if (peer.drive) {
        if (ready & linux.POLL.IN != 0 and !peer.drive_receipt) try self.readDrive(entry, peer);
        const current = if (entry.peer) |*present| present else return;
        if (ready & linux.POLL.OUT != 0) {
            // Finish a partially sent snapshot before any receipt. An
            // untouched snapshot does not delay an input acceptance receipt.
            if (current.drive_receipt and (current.phase != .snapshot or current.sent == 0))
                self.writeDriveReceipt(entry, current)
            else if (current.phase == .snapshot)
                try self.writePeer(entry, current);
        }
        return;
    }
    switch (peer.phase) {
        .snapshot, .result => if (ready & linux.POLL.OUT != 0) try self.writePeer(entry, peer),
        .request_header, .request_body, .watch_ack, .watch_idle => if (ready & linux.POLL.IN != 0) try self.readPeer(entry, peer),
    }
}

fn readPeer(self: *Server, entry: *Session.Entry, peer: *Peer) !void {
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
            entry.detach(self.allocator);
            return;
        },
        else => {
            entry.detach(self.allocator);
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
                entry.detach(self.allocator);
                return;
            }
            peer.phase = .watch_idle;
        },
        .watch_idle => entry.detach(self.allocator),
        .request_header => {
            const request = Protocol.Request.decode(peer.header[0..@sizeOf(Protocol.RequestBytes)], peer.attachment) catch {
                entry.detach(self.allocator);
                return;
            };
            if (request.kind == .paste or request.kind == .view) {
                entry.detach(self.allocator);
                return;
            }
            peer.length = request.length;
            peer.kind = request.kind;
            peer.phase = .request_body;
        },
        .request_body => {
            // One admission point, only after the entire fenced frame is
            // received. Nothing incomplete reaches the terminal input slot.
            peer.deadline = try Socket.Deadline.start(turn_ms);
            peer.result = applyControl(entry, peer.kind, buffer).encode(peer.attachment);
            peer.phase = .result;
        },
        .snapshot, .result => {},
    }
}

fn readDrive(self: *Server, entry: *Session.Entry, peer: *Peer) !void {
    const buffer: []u8 = switch (peer.drive_read) {
        .tag => peer.header[0..4],
        .seen => peer.header[0..@sizeOf(Protocol.SeenBytes)],
        .control_header => peer.header[0..@sizeOf(Protocol.RequestBytes)],
        .control_body => peer.body[0..peer.length],
    };
    const suffix = buffer[peer.received..];
    const count = linux.recvfrom(peer.fd, suffix.ptr, suffix.len, 0, null, null);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (count == 0) {
            entry.detach(self.allocator);
            return;
        },
        else => {
            entry.detach(self.allocator);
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
            else if (std.mem.eql(u8, buffer, &Protocol.input_tag) or std.mem.eql(u8, buffer, &Protocol.resize_tag) or
                std.mem.eql(u8, buffer, &Protocol.paste_tag) or std.mem.eql(u8, buffer, &Protocol.ViewOffset.tag))
                .control_header
            else {
                entry.detach(self.allocator);
                return;
            };
        },
        .seen => {
            const seen: Protocol.Seen = .{ .attachment = peer.attachment, .revision = peer.revision };
            if (peer.phase != .watch_ack or !seen.matches(peer.header[0..@sizeOf(Protocol.SeenBytes)])) {
                entry.detach(self.allocator);
                return;
            }
            peer.phase = .watch_idle;
            resetDriveRead(peer);
        },
        .control_header => {
            const request = Protocol.Request.decode(peer.header[0..@sizeOf(Protocol.RequestBytes)], peer.attachment) catch {
                entry.detach(self.allocator);
                return;
            };
            peer.length = request.length;
            peer.kind = request.kind;
            peer.received = 0;
            peer.drive_read = .control_body;
        },
        .control_body => {
            peer.drive_receipt_until = try Socket.Deadline.start(turn_ms);
            const result: Protocol.ControlResult = if (peer.kind == .view) view: {
                if (self.listener.endpoint != .unix) break :view .history_unavailable;
                const offset = @min(Protocol.Scrollback.max_lines, std.mem.readInt(u16, buffer[0..2], .big));
                // The bank or retention may have changed after the last frame.
                const view = entry.terminal.observation().semanticView(offset);
                if (offset != 0 and view.history_offset == 0) break :view .history_unavailable;
                peer.history_offset = @intCast(view.history_offset);
                peer.view_changed = true;
                break :view .accepted;
            } else if (peer.history_offset != 0)
                .history_unavailable
            else
                applyControl(entry, peer.kind, buffer);
            peer.result = result.encode(peer.attachment);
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

fn writeDriveReceipt(self: *Server, entry: *Session.Entry, peer: *Peer) void {
    const suffix = peer.result[peer.drive_receipt_sent..];
    const count = linux.sendto(peer.fd, suffix.ptr, suffix.len, linux.MSG.NOSIGNAL, null, 0);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (count == 0) {
            entry.detach(self.allocator);
            return;
        },
        else => {
            entry.detach(self.allocator);
            return;
        },
    }
    peer.drive_receipt_sent += count;
    if (peer.drive_receipt_sent == peer.result.len) {
        peer.drive_receipt = false;
        peer.drive_receipt_until = null;
    }
}

fn applyControl(entry: *Session.Entry, kind: Protocol.Request.Kind, buffer: []const u8) Protocol.ControlResult {
    if (entry.input.active != null) return .busy;
    return switch (kind) {
        .input => queueInput(entry.terminal, buffer),
        .paste => blk: {
            entry.terminal.queuePaste(buffer) catch |err| break :blk switch (err) {
                error.PasteDisabled => .paste_disabled,
                error.InvalidPaste => .invalid_paste,
                error.ChildClosed => .closed,
                error.InputPending => .busy,
                error.InputTooLarge => .failed,
            };
            break :blk .accepted;
        },
        .resize => resize(entry.terminal, Protocol.Size.decode(buffer[0..@sizeOf(Protocol.Size.Bytes)])),
        .view => .history_unavailable,
    };
}

fn queueInput(terminal: *Terminal, bytes: []const u8) Protocol.ControlResult {
    terminal.queueInput(bytes) catch |err| return switch (err) {
        error.InputPending => .busy,
        error.ChildClosed => .closed,
        error.InputTooLarge => .failed,
    };
    return .accepted;
}

fn resize(terminal: *Terminal, size: Protocol.Size) Protocol.ControlResult {
    if (terminal.child_exit != null or terminal.write_closed) return .closed;
    const cells = Protocol.gridCellCount(size.rows, size.cols) catch return .invalid_size;
    std.debug.assert(cells != 0);
    terminal.resize(size.rows, size.cols) catch |err| return switch (err) {
        error.InvalidDimensions => .invalid_size,
        error.InputPending => .busy,
        error.NotStarted => .closed,
        else => .failed,
    };
    return .accepted;
}

fn writePeer(self: *Server, entry: *Session.Entry, peer: *Peer) !void {
    const bytes = if (peer.phase == .snapshot) peer.frame.? else &peer.result;
    const suffix = bytes[peer.sent..];
    const count = linux.sendto(peer.fd, suffix.ptr, suffix.len, linux.MSG.NOSIGNAL, null, 0);
    switch (linux.errno(count)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (count == 0) {
            entry.detach(self.allocator);
            return;
        },
        else => {
            entry.detach(self.allocator);
            return;
        },
    }
    peer.sent += count;
    if (peer.sent != bytes.len) return;
    if (peer.phase == .result) {
        entry.detach(self.allocator);
        return;
    }
    self.allocator.free(peer.frame.?);
    peer.frame = null;
    peer.sent = 0;
    peer.deadline = try Socket.Deadline.start(turn_ms);
    peer.phase = if (peer.watch) .watch_ack else .request_header;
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
    const ninth_id = ninth.id;
    const ninth_terminal = ninth.terminal;
    try std.testing.expectEqual(@as(u64, 9), @backingInt(ninth_id));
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
    try std.testing.expectEqual(ninth_id, current.terminals.items[0].id);
    try std.testing.expectEqual(ninth_terminal, current.find(ninth_id).?);

    const next = try sessions.startTerminal(allocator, work, command);
    const next_id = next.id;
    const next_terminal = next.terminal;
    try std.testing.expectEqual(@as(u64, 10), @backingInt(next_id));
    try std.testing.expectEqual(next_id, current.terminals.items[1].id);
    try std.testing.expect(current.remove(allocator, ninth_id));
    try std.testing.expectEqual(next_id, current.terminals.items[0].id);
    try std.testing.expect(!current.remove(allocator, ninth_id));
    try std.testing.expect(current.find(ninth_id) == null);
    try next_terminal.queueInput("done\n");
    try std.testing.expectEqual(Terminal.ChildExit{ .code = 7 }, try next_terminal.runUntilExit(2000));

    const independent = try sessions.startTerminal(allocator, lab, command);
    try std.testing.expectEqual(@as(u64, 1), @backingInt(independent.id));
    current.terminals.items[0].label = try Protocol.Inventory.Caption.parse("Build");
    const inventory = try sessions.inventoryFrame(allocator);
    defer allocator.free(inventory);
    var output: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try Protocol.Inventory.write(inventory[@sizeOf(Protocol.Inventory.ReplyHeader)..], .all, &writer);
    try std.testing.expectEqualStrings("work\n  10  1 · Build\nlab\n  1  term1\n", writer.buffered());
    try std.testing.expect(current.find(independent.id) == null);
    try std.testing.expect(sessions.remove(allocator, work.slice()));
    const other = &sessions.items.items[sessions.find(lab.slice()).?];
    try std.testing.expectEqual(independent.terminal, other.find(independent.id).?);
    try independent.terminal.queueInput("done\n");
    try std.testing.expectEqual(Terminal.ChildExit{ .code = 7 }, try independent.terminal.runUntilExit(2000));
    other.last_terminal_id = std.math.maxInt(u64);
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
            \\printf '\033[5 qbefore:%s;\033[2;3H界\033[2;6Hé\033[3;1Hend\033[2;7H' "$$"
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
    const entry = &loop.sessions.items.items[0].terminals.items[0];
    const terminal = entry.terminal;
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &loop.listener.endpoint.tcp.bytes);

    try waitForRow(&loop, "before:");
    {
        const invalid = try Socket.connect(loop.listener.endpoint);
        defer Socket.close(invalid);
        try stepTest(&loop);
        try sendTest(invalid, &.{ 'H', 'S', 6, 1 });
        try stepTest(&loop);
        try std.testing.expect(entry.peer == null);
    }
    const before = blk: {
        const first = try Socket.connect(loop.listener.endpoint);
        defer Socket.close(first);
        try stepTest(&loop);
        const request = try (Protocol.Attach{ .kind = .once, .terminal = 1, .session = "test" }).encode();
        try sendTest(first, request[0..2]);
        try stepTest(&loop);
        try std.testing.expect(entry.peer == null);
        try std.testing.expectEqual(@as(usize, 2), loop.hellos[0].?.received);
        try sendTest(first, request[2..8]);
        try stepTest(&loop);
        try stepTest(&loop);
        try std.testing.expect(entry.peer == null);
        try std.testing.expectEqual(@as(usize, 8), loop.hellos[0].?.received);
        try sendTest(first, request[8..]);
        const snap = try receiveSnapshot(&loop, first);
        const incomplete = (Protocol.Request{ .kind = .input, .attachment = snap.attachment, .length = 6 }).encode();
        try sendTest(first, &incomplete);
        try stepTest(&loop);
        try sendTest(first, "wrong");
        for (0..40) |_| {
            if (entry.peer.?.received == 5) break;
            try stepTest(&loop);
        }
        try std.testing.expectEqual(Phase.request_body, entry.peer.?.phase);
        try std.testing.expectEqual(@as(usize, 5), entry.peer.?.received);
        break :blk snap;
    };
    try std.testing.expect(std.mem.startsWith(u8, &before.row, "before:"));
    const pid = try parsePid(before.row[7..]);

    for (0..120) |_| {
        if (entry.peer == null) break;
        try stepTest(&loop);
    }
    try std.testing.expect(entry.peer == null);
    try std.testing.expect(terminal.child_exit == null);

    // Deterministic local stimulus only after TCP detach. No network poll or
    // peer is needed to get the new canonical row from the same child.
    try terminal.queueInput("advance\n");
    try waitForRow(&loop, "after:");
    try std.testing.expect(entry.peer == null);
    try std.testing.expect(terminal.child_exit == null);

    const second = try Socket.connect(loop.listener.endpoint);
    defer Socket.close(second);
    try stepTest(&loop);
    try sendTest(second, &(try (Protocol.Attach{ .kind = .once, .terminal = 1, .session = "test" }).encode()));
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
    const entry = &server.sessions.items.items[0].terminals.items[0];

    var empty: [hello_capacity]linux.fd_t = undefined;
    var opened: usize = 0;
    defer for (empty[0..opened]) |fd| Socket.close(fd);
    for (&empty, 0..) |*fd, index| {
        fd.* = try Socket.connect(server.listener.endpoint);
        opened += 1;
        try stepTest(&server);
        try std.testing.expect(server.hellos[index] != null);
    }
    try std.testing.expect(entry.peer == null);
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
    const request = try (Protocol.Attach{ .kind = .watch, .terminal = 1, .session = "test" }).encode();
    try sendTest(watcher, request[0..2]);
    try stepTest(&server);
    try std.testing.expectEqual(@as(usize, 2), server.hellos[0].?.received);
    try std.testing.expect(entry.peer == null);
    try sendTest(watcher, request[2..]);
    const first = try receiveWatchHeader(&server, watcher);
    try std.testing.expectEqual(@as(u64, 1), first.attachment);

    for (server.hellos[1..]) |slot| {
        try std.testing.expectEqual(@as(usize, 0), slot.?.received);
    }
    server.hellos[1].?.deadline = .{ .ns = 0 };
    try stepTest(&server);
    try expectClosedTest(empty[1]);
    const contender = try Socket.connect(server.listener.endpoint);
    defer Socket.close(contender);
    try stepTest(&server);
    try sendTest(contender, &(try (Protocol.Attach{ .kind = .once, .terminal = 1, .session = "test" }).encode()));
    try stepTest(&server);
    try stepTest(&server);
    try expectClosedTest(contender);
    try std.testing.expectEqual(first.attachment, entry.peer.?.attachment);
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
    const entry = &server.sessions.items.items[0].terminals.items[0];
    const terminal = entry.terminal;
    try waitForRow(&server, "before:0");
    const watcher = try Socket.connect(server.listener.endpoint);
    defer Socket.close(watcher);
    try stepTest(&server);
    try sendTest(watcher, &(try (Protocol.Attach{ .kind = if (drive) .drive else .watch, .terminal = 1, .session = "test" }).encode()));
    const first = try receiveWatchHeader(&server, watcher);

    if (drive) try sendDriveTest(&server, watcher, first.attachment, "advance\n") else try terminal.queueInput("advance\n");
    try waitForRow(&server, "after:1");
    if (drive) try sendDriveTest(&server, watcher, first.attachment, "advance\n") else try terminal.queueInput("advance\n");
    try waitForRow(&server, "after:2");

    try std.testing.expectEqual(Phase.watch_ack, entry.peer.?.phase);
    try std.testing.expect(entry.peer.?.frame == null);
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
    const view = loop.sessions.items.items[0].terminals.items[0].terminal.observation().semanticView(0);
    try std.testing.expectEqual(view.cursor_row, header.cursor_row);
    try std.testing.expectEqual(view.cursor_col, header.cursor_col);
    try std.testing.expectEqual(view.cursor_visible, header.cursor_visible);
    try std.testing.expectEqual(Protocol.CursorShape.bar, header.cursor_shape);
    try std.testing.expect(header.cursor_blink);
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
        const view = loop.sessions.items.items[0].terminals.items[0].terminal.observation().semanticView(0);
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
    try std.testing.expect(try server.step(25, null) == .more);
}
