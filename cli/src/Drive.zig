//! Foreground terminal client. Socket, stdin and display have
//! separate readiness; display consumption only governs the snapshot credit.
const std = @import("std");
const linux = std.os.linux;
const Client = @import("session_client");
const Socket = Client.Socket;
const Protocol = Client.Protocol;
const Drive = @This();
const turn_ms = 3000;
const enter_screen = "\x1b[?1049h";
const leave_screen = "\x18\x1b[?1049l\x1b[?25h";
const Receive = enum { tag, snapshot_header, snapshot_body, result };
const Send = enum { idle, control, seen };

const Tty = struct {
    saved: linux.termios,
    signal_fd: linux.fd_t,
    previous_mask: linux.sigset_t,

    fn open(fd: linux.fd_t) !?Tty {
        var saved: linux.termios = undefined;
        switch (linux.errno(linux.tcgetattr(fd, &saved))) {
            .NOTTY => return null,
            .SUCCESS => {},
            else => return error.TtyReadFailed,
        }
        var group: linux.pid_t = undefined;
        if (linux.errno(linux.tcgetpgrp(fd, &group)) != .SUCCESS or group <= 0 or linux.getpgid(0) != @as(usize, @intCast(group)))
            return error.TtyNotForeground;

        var mask = linux.sigemptyset();
        for ([_]linux.SIG{ .INT, .TERM, .HUP, .QUIT, .PIPE, .TSTP, .TTOU, .TTIN, .WINCH }) |signal| linux.sigaddset(&mask, signal);
        var previous_mask: linux.sigset_t = undefined;
        if (linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &mask, &previous_mask)) != .SUCCESS)
            return error.TtySignalFailed;
        errdefer restoreMask(&previous_mask);
        const opened = linux.signalfd(-1, &mask, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
        if (linux.errno(opened) != .SUCCESS) return error.TtySignalFailed;
        const signal_fd: linux.fd_t = @intCast(opened);
        errdefer Socket.close(signal_fd);

        var raw = saved;
        raw.iflag.IGNBRK = false;
        raw.iflag.BRKINT = false;
        raw.iflag.PARMRK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.INLCR = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cflag.CSIZE = .CS8;
        raw.cflag.PARENB = false;
        raw.cc[@backingInt(linux.V.MIN)] = 1;
        raw.cc[@backingInt(linux.V.TIME)] = 0;
        // Snapshot output is still newline-delimited, so leave output flags alone.
        try set(fd, &raw);
        return .{ .saved = saved, .signal_fd = signal_fd, .previous_mask = previous_mask };
    }

    fn restore(self: *const Tty, fd: linux.fd_t) !void {
        defer restoreMask(&self.previous_mask);
        defer Socket.close(self.signal_fd);
        try set(fd, &self.saved);
    }

    fn size(fd: linux.fd_t) !?Protocol.Size {
        var geometry: std.posix.winsize = undefined;
        while (true) switch (linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&geometry)))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.TtySizeReadFailed,
        };
        if (geometry.row == 0 or geometry.col == 0) return null;
        const cols = @min(geometry.col, Protocol.max_axis);
        const rows = @min(geometry.row, Protocol.max_axis, @as(u16, Protocol.max_cells) / @as(u16, cols));
        return .{ .rows = rows, .cols = cols };
    }

    fn set(fd: linux.fd_t, attributes: *const linux.termios) !void {
        while (true) switch (linux.errno(linux.tcsetattr(fd, .NOW, attributes))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.TtyModeFailed,
        };
    }

    fn restoreMask(mask: *const linux.sigset_t) void {
        const result = linux.sigprocmask(linux.SIG.SETMASK, mask, null);
        std.debug.assert(linux.errno(result) == .SUCCESS);
    }
};

const Escape = struct {
    pending: bool = false,
    const prefix = 0x1d;

    fn filter(self: *Escape, bytes: []const u8, out: []u8) struct { len: usize, detach: bool } {
        var n: usize = 0;
        for (bytes) |byte| {
            if (self.pending) {
                self.pending = false;
                if (byte == 'd') return .{ .len = n, .detach = true };
                if (byte != prefix) {
                    out[n] = prefix;
                    n += 1;
                }
            } else if (byte == prefix) {
                self.pending = true;
                continue;
            }
            out[n] = byte;
            n += 1;
        }
        return .{ .len = n, .detach = false };
    }
};

test "interactive escape spans reads and can send a literal prefix" {
    var escape: Escape = .{};
    var out: [16]u8 = undefined;
    const first = escape.filter("a\x1d", &out);
    try std.testing.expectEqualStrings("a", out[0..first.len]);
    const second = escape.filter("\x1db\x1d", &out);
    try std.testing.expectEqualStrings("\x1db", out[0..second.len]);
    const third = escape.filter("cd\x1ddignored", &out);
    try std.testing.expectEqualStrings("\x1dcd", out[0..third.len]);
    try std.testing.expect(third.detach);
}

allocator: std.mem.Allocator,
tty: ?Tty = null,
escape: Escape = .{},
detaching: bool = false,
socket: linux.fd_t,
display: linux.fd_t,
paint_screen: bool = false,
screen_started: bool = false,
screen_size: ?Protocol.Size = null,
attachment: ?u64 = null,
revision: u64 = 0,
stdin_open: bool = true,
socket_open: bool = true,
receive: Receive = .tag,
header: Protocol.HeaderBytes = undefined,
snapshot_header: Protocol.Header = undefined,
body: ?[]u8 = null,
received: usize = 0,
read_until: ?Socket.Deadline = null,
desired_size: ?Protocol.Size = null,
remote_size: ?Protocol.Size = null,
control: [@sizeOf(Protocol.RequestBytes) + Protocol.max_input_bytes]u8 = undefined,
control_len: usize = 0,
control_until: ?Socket.Deadline = null,
seen: Protocol.SeenBytes = undefined,
seen_pending: bool = false,
sending: Send = .idle,
sent: usize = 0,
output: ?[]u8 = null,
output_sent: usize = 0,
drain_until: ?Socket.Deadline = null,

/// Drives a TTY with immediate input, or forwards piped input byte-for-byte.
pub fn run(init: std.process.Init, fd: linux.fd_t, terminal: ?u64, deadline: Socket.Deadline) !void {
    try Client.startDrive(fd, terminal, deadline);
    const stdout = std.Io.File.stdout();
    const kind = (try stdout.stat(init.io)).kind;
    // Reopen pipes and terminals as a separate open file description so
    // NONBLOCK cannot leak to the parent shell. Do not reopen regular files:
    // their inherited offset and redirection semantics must be preserved.
    const separate = kind == .named_pipe or kind == .character_device;
    const display = if (separate) try std.posix.openat(std.Io.Dir.cwd().handle, "/proc/self/fd/1", .{
        .ACCMODE = .WRONLY,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0) else stdout.handle;
    defer if (separate) Socket.close(display);

    var drive: Drive = .{ .allocator = init.gpa, .socket = fd, .display = display, .read_until = try Socket.Deadline.start(turn_ms) };
    defer {
        if (drive.body) |buffer| init.gpa.free(buffer);
        if (drive.output) |buffer| init.gpa.free(buffer);
    }
    const input = std.Io.File.stdin().handle;
    drive.tty = try Tty.open(input);
    const term = init.environ_map.get("TERM") orelse "";
    if (drive.tty != null and term.len != 0 and !std.mem.eql(u8, term, "dumb")) {
        // Only paint the same foreground controlling terminal, never a pipe,
        // file or a different TTY opened as stdout.
        var group: linux.pid_t = undefined;
        drive.paint_screen = linux.errno(linux.tcgetpgrp(display, &group)) == .SUCCESS;
    }
    const result = drive.pump(input);
    const screen_result = drive.leaveScreen();
    if (drive.tty) |*tty| try tty.restore(input);
    try screen_result;
    try result;
}

fn pump(self: *Drive, fd: linux.fd_t) !void {
    if (self.tty != null) self.desired_size = try Tty.size(fd);
    while ((self.socket_open or self.output != null) and !(self.detaching and self.control_until == null))
        try self.step(fd);
    if (self.control_until != null) return error.ControlOutcomeUnknown;
}

fn step(self: *Drive, input_fd: linux.fd_t) !void {
    if (self.socket_open and !self.detaching and self.attachment != null and self.control_until == null) {
        if (self.desired_size) |size| {
            const previous = self.remote_size.?;
            if (previous.rows != size.rows or previous.cols != size.cols) {
                self.control[@sizeOf(Protocol.RequestBytes)..][0..@sizeOf(Protocol.Size.Bytes)].* = size.encode();
                try self.queueControl(.resize, @sizeOf(Protocol.Size.Bytes));
                self.remote_size = size;
            }
        }
    }
    var timeout: i32 = -1;
    for ([_]?Socket.Deadline{ self.read_until, self.control_until, self.drain_until }, 0..) |limit, index| {
        if (limit) |deadline| {
            const remaining = try deadline.remaining();
            if (remaining == 0) return switch (index) {
                0 => error.AttachTimedOut,
                1 => error.ControlOutcomeUnknown,
                else => error.DisplayStalled,
            };
            timeout = if (timeout < 0) remaining else @min(timeout, remaining);
        }
    }
    if (self.sending == .idle) {
        if (self.seen_pending)
            self.sending = .seen
        else if (self.control_len != 0)
            self.sending = .control;
    }
    var fds = [_]linux.pollfd{
        .{ .fd = if (self.socket_open) self.socket else -1, .events = linux.POLL.IN | (if (self.sending != .idle) @as(i16, linux.POLL.OUT) else 0) },
        .{ .fd = if (self.stdin_open and !self.detaching and self.socket_open and self.attachment != null and self.control_until == null) input_fd else -1, .events = linux.POLL.IN },
        .{ .fd = if (self.output != null) self.display else -1, .events = linux.POLL.OUT },
        .{ .fd = if (self.tty) |tty| tty.signal_fd else -1, .events = linux.POLL.IN },
    };
    switch (linux.errno(linux.poll(&fds, fds.len, timeout))) {
        .SUCCESS => {},
        .INTR => return,
        else => return error.PollFailed,
    }
    var resized = false;
    if (fds[3].revents & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) {
        var info: linux.signalfd_siginfo = undefined;
        const bytes = std.mem.asBytes(&info);
        const count = linux.read(fds[3].fd, bytes.ptr, bytes.len);
        if (count != bytes.len) return error.TtySignalFailed;
        if (info.signo != @backingInt(linux.SIG.WINCH))
            return if (self.control_until != null) error.ControlOutcomeUnknown else error.DriveInterrupted;
        self.desired_size = try Tty.size(input_fd);
        resized = true;
    }
    if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) try self.readSocket();
    if (fds[0].revents & (linux.POLL.ERR | linux.POLL.NVAL) != 0)
        return if (self.control_until != null) error.ControlOutcomeUnknown else error.PeerClosed;
    if (self.socket_open and fds[0].revents & linux.POLL.OUT != 0) try self.writeSocket();
    if (!resized and fds[1].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) try self.readInput(input_fd);
    if (fds[1].revents & (linux.POLL.ERR | linux.POLL.NVAL) != 0) return error.StdinFailed;
    if (fds[2].revents & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) return error.DisplayClosed;
    if (fds[2].revents & linux.POLL.OUT != 0) try self.writeDisplay();
}

fn readInput(self: *Drive, fd: linux.fd_t) !void {
    if (!self.socket_open) return;
    const header_len = @sizeOf(Protocol.RequestBytes);
    const data = self.control[header_len..];
    var raw: [Protocol.max_input_bytes - 1]u8 = undefined;
    const target = if (self.tty != null) &raw else data;
    const read = linux.read(fd, target.ptr, target.len);
    switch (linux.errno(read)) {
        .AGAIN, .INTR => return,
        .SUCCESS => {},
        else => return error.StdinFailed,
    }
    if (read == 0) {
        self.stdin_open = false;
        return;
    }
    const length = if (self.tty != null) filtered: {
        const filtered = self.escape.filter(raw[0..read], data);
        self.detaching = filtered.detach;
        break :filtered filtered.len;
    } else read;
    if (length == 0) return;
    try self.queueControl(.input, length);
}

fn queueControl(self: *Drive, kind: Protocol.Request.Kind, length: usize) !void {
    const header_len = @sizeOf(Protocol.RequestBytes);
    const header: Protocol.Request = .{ .kind = kind, .attachment = self.attachment.?, .length = @intCast(length) };
    self.control[0..header_len].* = header.encode();
    self.control_len = header_len + length;
    self.control_until = try Socket.Deadline.start(turn_ms);
}

fn readSocket(self: *Drive) !void {
    const target: []u8 = switch (self.receive) {
        .tag => self.header[0..4],
        .snapshot_header => &self.header,
        .snapshot_body => self.body.?,
        .result => self.header[0..@sizeOf(Protocol.ResultBytes)],
    };
    const tail = target[self.received..];
    const read = linux.recvfrom(self.socket, tail.ptr, tail.len, linux.MSG.DONTWAIT, null, null);
    switch (linux.errno(read)) {
        .AGAIN, .INTR => return,
        .SUCCESS => {},
        else => return if (self.control_until != null) error.ControlOutcomeUnknown else error.ReceiveFailed,
    }
    if (read == 0) {
        if (self.receive != .tag or self.received != 0 or self.attachment == null) return error.PeerClosed;
        self.socket_open = false;
        self.read_until = null;
        if (self.output != null) self.drain_until = try Socket.Deadline.start(turn_ms);
        return;
    }
    if (self.read_until == null) self.read_until = try Socket.Deadline.start(turn_ms);
    self.received += read;
    if (self.received != target.len) return;
    switch (self.receive) {
        .tag => {
            if (self.attachment == null and std.mem.eql(u8, target, &Protocol.terminal_missing)) return error.TerminalMissing;
            self.receive = if (std.mem.eql(u8, target, &Protocol.snapshot_tag))
                .snapshot_header
            else if (std.mem.eql(u8, target, &Protocol.result_tag) and self.control_until != null)
                .result
            else
                return error.InvalidDriveFrame;
        },
        .snapshot_header => {
            if (self.output != null or self.seen_pending) return error.InvalidDriveFrame;
            self.snapshot_header = try Protocol.Header.decode(&self.header);
            if (self.attachment) |attachment| {
                if (self.snapshot_header.attachment != attachment or self.snapshot_header.revision <= self.revision)
                    return error.InvalidWatchSequence;
            }
            self.body = try self.allocator.alloc(u8, self.snapshot_header.length);
            self.receive = .snapshot_body;
            self.received = 0;
        },
        .snapshot_body => {
            const body = self.body.?;
            try self.render(body);
            self.allocator.free(body);
            self.body = null;
            if (self.attachment == null)
                self.remote_size = .{ .rows = self.snapshot_header.rows, .cols = self.snapshot_header.cols };
            self.attachment = self.snapshot_header.attachment;
            self.revision = self.snapshot_header.revision;
            self.nextFrame();
        },
        .result => {
            const result = try Protocol.ControlResult.decode(self.header[0..@sizeOf(Protocol.ResultBytes)], self.attachment.?);
            switch (result) {
                .accepted => {},
                .busy => return error.TerminalBusy,
                .closed => return error.ChildClosed,
                .invalid_size => return error.InvalidTerminalSize,
                else => return error.ControlFailed,
            }
            self.control_until = null;
            self.nextFrame();
        },
    }
}

fn nextFrame(self: *Drive) void {
    self.receive = .tag;
    self.received = 0;
    self.read_until = null;
}

fn render(self: *Drive, body: []const u8) !void {
    var storage: std.Io.Writer.Allocating = .init(self.allocator);
    defer storage.deinit();
    const header = self.snapshot_header;
    if (self.paint_screen) {
        if (self.screen_size == null) try storage.writer.writeAll(enter_screen);
        const old = self.screen_size;
        const clear = old == null or old.?.rows != header.rows or old.?.cols != header.cols;
        try drawScreen(header, body, clear, &storage.writer);
    } else {
        try storage.writer.print("attachment {d} revision {d} size {d}x{d}\n", .{ header.attachment, header.revision, header.rows, header.cols });
        try Protocol.writeRows(header, body, &storage.writer);
    }
    self.output = try storage.toOwnedSlice();
    if (self.paint_screen) self.screen_size = .{ .rows = header.rows, .cols = header.cols };
    self.output_sent = 0;
}

fn drawScreen(header: Protocol.Header, body: []const u8, clear: bool, out: *std.Io.Writer) !void {
    try Protocol.validate(header, body);
    try out.writeAll(if (clear) "\x1b[?25l\x1b[2J" else "\x1b[?25l");
    var cells: Protocol.Cells = .{ .remaining = body };
    for (0..header.rows) |row| {
        // Absolute placement cancels deferred wrap at the right edge.
        try out.print("\x1b[{d};1H", .{row + 1});
        var blanks: usize = 0;
        for (0..header.cols) |_| switch (try cells.next()) {
            .blank => blanks += 1,
            .continuation => {},
            .text => |text| {
                try out.splatByteAll(' ', blanks);
                blanks = 0;
                try out.writeAll(text);
            },
        };
        if (blanks != 0) try out.writeAll("\x1b[K");
    }
    try out.print("\x1b[{d};{d}H", .{ header.cursor_row + 1, header.cursor_col + 1 });
    if (header.cursor_visible) try out.writeAll("\x1b[?25h");
}

fn leaveScreen(self: *Drive) !void {
    if (!self.screen_started) return;
    const deadline = try Socket.Deadline.start(250);
    var remaining: []const u8 = leave_screen;
    while (remaining.len != 0) {
        const timeout = try deadline.remaining();
        if (timeout == 0) return error.ScreenRestoreFailed;
        var fds = [_]linux.pollfd{.{ .fd = self.display, .events = linux.POLL.OUT }};
        switch (linux.errno(linux.poll(&fds, fds.len, timeout))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ScreenRestoreFailed,
        }
        if (fds[0].revents & linux.POLL.OUT == 0) return error.ScreenRestoreFailed;
        const count = linux.write(self.display, remaining.ptr, remaining.len);
        switch (linux.errno(count)) {
            .AGAIN, .INTR => continue,
            .SUCCESS => if (count == 0) return error.ScreenRestoreFailed,
            else => return error.ScreenRestoreFailed,
        }
        remaining = remaining[count..];
    }
}

test "screen redraw positions the cursor and never publishes malformed text" {
    const header: Protocol.Header = .{
        .attachment = 1,
        .revision = 1,
        .rows = 2,
        .cols = 2,
        .cursor_row = 1,
        .cursor_col = 0,
        .cursor_visible = false,
        .length = 5,
    };
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.InvalidSnapshot, drawScreen(header, &.{ 1, 27, 0, 0, 0 }, true, &out));
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
    try drawScreen(header, &.{ 1, 'x', 0, 0, 0 }, true, &out);
    try std.testing.expectEqualStrings("\x1b[?25l\x1b[2J\x1b[1;1Hx\x1b[K\x1b[2;1H\x1b[K\x1b[2;1H", out.buffered());
}

fn writeDisplay(self: *Drive) !void {
    const output = self.output orelse return;
    const tail = output[self.output_sent..];
    const written = linux.write(self.display, tail.ptr, @min(4096, tail.len));
    switch (linux.errno(written)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (written == 0) return error.DisplayClosed,
        else => return error.DisplayClosed,
    }
    self.screen_started = self.paint_screen;
    self.output_sent += written;
    if (self.output_sent != output.len) return;
    self.allocator.free(output);
    self.output = null;
    self.seen = (Protocol.Seen{ .attachment = self.attachment.?, .revision = self.revision }).encode();
    self.seen_pending = true;
}

fn writeSocket(self: *Drive) !void {
    const bytes: []const u8 = switch (self.sending) {
        .idle => return,
        .control => self.control[0..self.control_len],
        .seen => &self.seen,
    };
    const tail = bytes[self.sent..];
    const written = linux.sendto(self.socket, tail.ptr, tail.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
    switch (linux.errno(written)) {
        .AGAIN, .INTR => return,
        .SUCCESS => if (written == 0) return error.PeerClosed,
        else => return if (self.control_until != null) error.ControlOutcomeUnknown else error.SendFailed,
    }
    self.sent += written;
    if (self.sent != bytes.len) return;
    switch (self.sending) {
        .control => self.control_len = 0,
        .seen => self.seen_pending = false,
        .idle => {},
    }
    self.sending = .idle;
    self.sent = 0;
}
