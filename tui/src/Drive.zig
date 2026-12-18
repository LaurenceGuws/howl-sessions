//! Foreground terminal client. Socket, stdin and display have
//! separate readiness; display consumption only governs the snapshot credit.
const std = @import("std");
const linux = std.os.linux;
const Client = @import("session_client");
const Socket = Client.Socket;
const Protocol = Client.Protocol;
const Paste = @import("Paste.zig");
const HistoryKeys = @import("HistoryKeys.zig");
const input_chunk = 1024;
const Drive = @This();
const turn_ms = 3000;
const enter_screen = "\x1b[?1049h\x1b[?2004h";
const leave_screen = "\x18\x1b[?2004l\x1b[0m\x1b[?1049l\x1b[0 q\x1b[?25h";
const Receive = enum { tag, snapshot_header, snapshot_body, result };
const Send = enum { idle, control, seen };

const Tty = struct {
    saved: linux.termios,
    signal_fd: linux.fd_t,
    previous_mask: linux.sigset_t,

    fn open(fd: linux.fd_t) !Tty {
        var saved: linux.termios = undefined;
        switch (linux.errno(linux.tcgetattr(fd, &saved))) {
            .NOTTY => return error.TtyRequired,
            .SUCCESS => {},
            else => return error.TtyReadFailed,
        }
        try requireForeground(fd);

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
        try set(fd, &raw);
        return .{ .saved = saved, .signal_fd = signal_fd, .previous_mask = previous_mask };
    }

    fn restore(self: *const Tty, fd: linux.fd_t, discard_input: bool) !void {
        defer restoreMask(&self.previous_mask);
        defer Socket.close(self.signal_fd);
        try setMode(fd, &self.saved, if (discard_input) .FLUSH else .NOW);
    }

    fn size(fd: linux.fd_t) !?Protocol.Size {
        var geometry: std.posix.winsize = undefined;
        while (true) switch (linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&geometry)))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.TtySizeReadFailed,
        };
        if (geometry.row == 0 or geometry.col == 0) return null;
        if (Protocol.gridCellCount(geometry.row, geometry.col)) |_| {} else |_| return error.LocalViewportTooLarge;
        return .{ .rows = geometry.row, .cols = geometry.col };
    }

    fn set(fd: linux.fd_t, attributes: *const linux.termios) !void {
        return setMode(fd, attributes, .NOW);
    }

    fn setMode(fd: linux.fd_t, attributes: *const linux.termios, mode: linux.TCSA) !void {
        while (true) switch (linux.errno(linux.tcsetattr(fd, mode, attributes))) {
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
    const Action = enum { none, detach, history };

    fn filter(self: *Escape, bytes: []const u8, out: []u8) struct { len: usize, action: Action } {
        var n: usize = 0;
        for (bytes) |byte| {
            if (self.pending) {
                self.pending = false;
                if (byte == 'd') return .{ .len = n, .action = .detach };
                if (byte == 's') return .{ .len = n, .action = .history };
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
        return .{ .len = n, .action = .none };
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
    try std.testing.expectEqual(Escape.Action.detach, third.action);
    try std.testing.expectEqual(Escape.Action.history, escape.filter("\x1ds", &out).action);
}

allocator: std.mem.Allocator,
tty: Tty,
escape: Escape = .{},
paste: Paste = .{},
marker_until: ?Socket.Deadline = null,
history_keys: HistoryKeys = .{},
history_key_until: ?Socket.Deadline = null,
history_on: bool = false,
history_open: bool = false,
history_target: bool = false,
view_until: ?Socket.Deadline = null,
local_input: [input_chunk]u8 = undefined,
local_start: usize = 0,
local_end: usize = 0,
detaching: bool = false,
socket: linux.fd_t,
display: linux.fd_t,
screen_started: bool = false,
screen_size: ?Protocol.Size = null,
screen_cursor: ?u8 = null,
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

/// Refuses background jobs instead of changing the shell's terminal state.
pub fn requireForeground(fd: linux.fd_t) !void {
    var group: linux.pid_t = undefined;
    if (linux.errno(linux.tcgetpgrp(fd, &group)) != .SUCCESS or group <= 0 or
        linux.getpgid(0) != @as(usize, @intCast(group))) return error.TtyNotForeground;
}

/// Drives one selected terminal through the caller's foreground controlling TTY.
pub fn run(allocator: std.mem.Allocator, fd: linux.fd_t, session: []const u8, terminal: u64) !void {
    const display = try std.posix.openat(std.Io.Dir.cwd().handle, "/dev/tty", .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0);
    defer Socket.close(display);
    try requireForeground(display);
    const size = try Tty.size(display);
    const deadline = try Socket.Deadline.start(turn_ms);
    try Client.startDrive(fd, session, terminal, deadline);
    const tty = try Tty.open(display);
    var drive: Drive = .{ .allocator = allocator, .socket = fd, .display = display, .read_until = deadline, .tty = tty, .desired_size = size };
    defer {
        if (drive.body) |buffer| allocator.free(buffer);
        if (drive.output) |buffer| allocator.free(buffer);
    }
    const result = drive.pump(display);
    const screen_result = drive.leaveScreen();
    try tty.restore(display, drive.paste.active or drive.local_start < drive.local_end);
    try screen_result;
    try result;
}
fn pump(self: *Drive, fd: linux.fd_t) !void {
    while ((self.socket_open or self.output != null) and !(self.detaching and self.control_until == null))
        try self.step(fd);
    if (self.control_until != null) return error.ControlOutcomeUnknown;
}

fn step(self: *Drive, input_fd: linux.fd_t) !void {
    if (self.socket_open and !self.detaching and self.attachment != null and self.control_until == null and self.view_until == null) {
        if (self.desired_size) |size| {
            const previous = self.remote_size.?;
            if (previous.rows != size.rows or previous.cols != size.cols) {
                if (self.history_on) {
                    try self.selectHistory(0);
                } else {
                    self.control[@sizeOf(Protocol.RequestBytes)..][0..@sizeOf(Protocol.Size.Bytes)].* = size.encode();
                    try self.queueControl(.resize, @sizeOf(Protocol.Size.Bytes));
                    self.remote_size = size;
                }
            }
        }
        if (self.history_open and self.control_until == null) {
            self.history_open = false;
            try self.navigate(.older);
        }
    }
    if (self.canReadKeys()) {
        if (self.local_start < self.local_end) try self.consumeLocal();
        if (self.canReadKeys()) if (self.marker_until) |deadline| {
            if (try deadline.remaining() == 0) {
                self.marker_until = null;
                try self.sendKeys(self.paste.flushOpener());
            }
        };
        if (self.canReadKeys()) if (self.history_key_until) |deadline| {
            if (try deadline.remaining() == 0) {
                self.history_key_until = null;
                if (self.history_keys.expire()) |action| try self.navigate(action);
            }
        };
    }
    var timeout: i32 = -1;
    for ([_]?Socket.Deadline{ self.read_until, self.control_until, self.drain_until, self.view_until }, 0..) |limit, index| {
        if (limit) |deadline| {
            const remaining = try deadline.remaining();
            if (remaining == 0) return switch (index) {
                0 => error.AttachTimedOut,
                1 => error.ControlOutcomeUnknown,
                2 => error.DisplayStalled,
                else => error.HistoryTimedOut,
            };
            timeout = if (timeout < 0) remaining else @min(timeout, remaining);
        }
    }
    if (self.canReadKeys()) {
        for ([_]?Socket.Deadline{ self.marker_until, self.history_key_until }) |limit| {
            if (limit) |deadline| {
                const remaining = try deadline.remaining();
                timeout = if (timeout < 0) remaining else @min(timeout, remaining);
            }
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
        .{ .fd = if (self.canReadKeys() and self.local_start == self.local_end) input_fd else -1, .events = linux.POLL.IN },
        .{ .fd = if (self.output != null) self.display else -1, .events = linux.POLL.OUT },
        .{ .fd = self.tty.signal_fd, .events = linux.POLL.IN },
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

fn canReadKeys(self: *const Drive) bool {
    return self.stdin_open and self.screen_started and !self.detaching and self.socket_open and
        self.attachment != null and self.control_until == null and self.view_until == null and !self.history_open;
}

fn readInput(self: *Drive, fd: linux.fd_t) !void {
    if (!self.canReadKeys()) return;
    const read = linux.read(fd, &self.local_input, self.local_input.len);
    switch (linux.errno(read)) {
        .AGAIN, .INTR => return,
        .SUCCESS => {},
        else => return error.StdinFailed,
    }
    if (read == 0) {
        self.stdin_open = false;
        if (self.paste.active) return error.IncompletePaste;
        return self.sendKeys(self.paste.flushOpener());
    }
    self.local_start = 0;
    self.local_end = read;
    try self.consumeLocal();
}

fn consumeLocal(self: *Drive) !void {
    var keys: [input_chunk + Protocol.Paste.start.len]u8 = undefined;
    const scan = self.paste.scan(self.local_input[self.local_start..self.local_end], &keys);
    self.local_start += scan.consumed;
    self.marker_until = if (self.paste.pendingOpener()) try Socket.Deadline.start(30) else null;
    if (self.history_on and (scan.event == .paste or scan.event == .too_large)) return;
    switch (scan.event) {
        .none => {},
        .keys => |len| try self.sendKeys(keys[0..len]),
        .too_large => return error.PasteTooLarge,
        .paste => |len| {
            const data = self.control[@sizeOf(Protocol.RequestBytes)..][0..len];
            @memcpy(data, self.paste.text[0..len]);
            try self.queueControl(.paste, len);
        },
    }
}

fn sendKeys(self: *Drive, raw: []const u8) !void {
    if (self.history_on) {
        const action = self.history_keys.feed(raw);
        self.history_key_until = if (self.history_keys.pending()) try Socket.Deadline.start(30) else null;
        if (action) |intent| try self.navigate(intent);
        return;
    }
    const filtered = self.escape.filter(raw, self.control[@sizeOf(Protocol.RequestBytes)..]);
    self.detaching = filtered.action == .detach;
    self.history_open = filtered.action == .history;
    if (filtered.len != 0) {
        try self.queueControl(.input, filtered.len);
    } else if (self.history_open) {
        self.history_open = false;
        try self.navigate(.older);
    }
}

fn navigate(self: *Drive, action: HistoryKeys.Action) !void {
    const offset = self.snapshot_header.history_offset;
    const step_rows = @max(1, self.snapshot_header.rows -| 1);
    try self.selectHistory(switch (action) {
        .live => 0,
        .older => @min(Protocol.Scrollback.max_lines, offset +| step_rows),
        .newer => @max(1, offset -| step_rows),
    });
}

fn selectHistory(self: *Drive, offset: u16) !void {
    const header_len = @sizeOf(Protocol.RequestBytes);
    std.mem.writeInt(u16, self.control[header_len..][0..2], offset, .big);
    self.history_target = offset != 0;
    self.history_keys = .{};
    self.history_key_until = null;
    self.view_until = try Socket.Deadline.start(turn_ms);
    try self.queueControl(.view, @sizeOf(Protocol.ViewOffset.Bytes));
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
            self.history_on = self.snapshot_header.history_view;
            if (self.view_until != null and self.history_on == self.history_target) self.view_until = null;
            self.nextFrame();
        },
        .result => {
            const result = try Protocol.ControlResult.decode(self.header[0..@sizeOf(Protocol.ResultBytes)], self.attachment.?);
            switch (result) {
                .accepted => {},
                .busy => return error.TerminalBusy,
                .closed => return error.ChildClosed,
                .invalid_size => return error.InvalidTerminalSize,
                .paste_disabled => return error.PasteDisabled,
                .invalid_paste => return error.InvalidPaste,
                .history_unavailable => return error.HistoryUnavailable,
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
    if (self.screen_size == null) try storage.writer.writeAll(enter_screen);
    const old = self.screen_size;
    const clear = old == null or old.?.rows != header.rows or old.?.cols != header.cols;
    const cursor = try drawScreen(header, body, clear, self.screen_cursor, &storage.writer);
    self.output = try storage.toOwnedSlice();
    self.screen_size = .{ .rows = header.rows, .cols = header.cols };
    self.output_sent = 0;
    self.screen_cursor = cursor;
}

fn drawScreen(header: Protocol.Header, body: []const u8, clear: bool, previous_cursor: ?u8, out: *std.Io.Writer) !?u8 {
    try Protocol.validate(header, body);
    try out.writeAll(if (clear) "\x1b[0m\x1b[?25l\x1b[2J" else "\x1b[0m\x1b[?25l");
    var cells: Protocol.Cells = .{ .remaining = body };
    var style: Protocol.Style = .{};
    for (0..header.rows) |row| {
        // Absolute placement cancels deferred wrap at the right edge.
        try out.print("\x1b[{d};1H", .{row + 1});
        for (0..header.cols) |_| {
            const cell = try cells.next();
            if (!std.meta.eql(style, cells.style)) {
                try writeStyle(cells.style, out);
                style = cells.style;
            }
            switch (cell) {
                .blank => try out.writeByte(' '),
                .continuation => {},
                .text => |text| try out.writeAll(text),
            }
        }
    }
    try out.writeAll("\x1b[0m");
    if (header.history_view) {
        var status: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&status, "History | {d} rows back | PgUp/PgDn | Esc: live", .{header.history_offset});
        try out.print("\x1b[{d};1H\x1b[K\x1b[7m{s}\x1b[0m", .{ header.rows, text[0..@min(header.cols, text.len)] });
        return previous_cursor;
    }
    try out.print("\x1b[{d};{d}H", .{ header.cursor_row + 1, header.cursor_col + 1 });
    const steady: u8 = switch (header.cursor_shape) {
        .block => 2,
        .underline => 4,
        .bar => 6,
        .none => return previous_cursor,
    };
    const cursor = steady - @as(u8, @intFromBool(header.cursor_blink));
    if (previous_cursor != cursor) try out.print("\x1b[{d} q", .{cursor});
    if (header.cursor_visible) try out.writeAll("\x1b[?25h");
    return cursor;
}

fn writeStyle(style: Protocol.Style, out: *std.Io.Writer) !void {
    try out.writeAll("\x1b[0");
    for ([_]u8{ 1, 2, 3, 4, 7, 9 }, 0..) |sgr, bit| {
        if (style.flags & (@as(u6, 1) << @as(u3, @intCast(bit))) != 0)
            try out.print(";{d}", .{sgr});
    }
    for ([_]Protocol.Color{ style.fg, style.bg }, [_]u8{ 38, 48 }) |color, sgr| {
        const value = @backingInt(color);
        if (value == 0) continue;
        if (value <= 256) {
            try out.print(";{d};5;{d}", .{ sgr, value - 1 });
        } else {
            try out.print(";{d};2;{d};{d};{d}", .{ sgr, (value >> 16) & 255, (value >> 8) & 255, value & 255 });
        }
    }
    try out.writeByte('m');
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
    try std.testing.expectError(error.InvalidSnapshot, drawScreen(header, &.{ 1, 27, 0, 0, 0 }, true, null, &out));
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
    try std.testing.expectEqual(@as(?u8, 1), try drawScreen(header, &.{ 1, 'x', 0, 0, 0 }, true, 1, &out));
    try std.testing.expectEqualStrings("\x1b[0m\x1b[?25l\x1b[2J\x1b[1;1Hx \x1b[2;1H  \x1b[0m\x1b[2;1H", out.buffered());
}

test "styled blank cells paint and style resets before restoring the cursor" {
    const style: Protocol.Style = .{ .fg = .indexed(42), .bg = .rgb(0x123456), .flags = 16 };
    const body = style.encode() ++ "\x01a\x00".*;
    const header: Protocol.Header = .{
        .attachment = 1,
        .revision = 1,
        .rows = 1,
        .cols = 2,
        .cursor_row = 0,
        .cursor_col = 0,
        .cursor_visible = true,
        .length = body.len,
    };
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectEqual(@as(?u8, 1), try drawScreen(header, &body, false, 1, &out));
    try std.testing.expectEqualStrings("\x1b[0m\x1b[?25l\x1b[1;1H\x1b[0;7;38;5;42;48;2;18;52;86ma \x1b[0m\x1b[1;1H\x1b[?25h", out.buffered());
}

test "redraw changes cursor shape and blink only when needed, and respects hidden cursors" {
    var header: Protocol.Header = .{
        .attachment = 1,
        .revision = 1,
        .rows = 1,
        .cols = 1,
        .length = 1,
        .cursor_row = 0,
        .cursor_col = 0,
        .cursor_visible = true,
        .cursor_shape = .underline,
        .cursor_blink = false,
    };
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectEqual(@as(?u8, 4), try drawScreen(header, "\x00", false, 1, &out));
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "\x1b[4 q\x1b[?25h"));
    out = .fixed(&buffer);
    header.cursor_shape = .bar;
    header.cursor_blink = true;
    try std.testing.expectEqual(@as(?u8, 5), try drawScreen(header, "\x00", false, 4, &out));
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "\x1b[5 q\x1b[?25h"));
    out = .fixed(&buffer);
    try std.testing.expectEqual(@as(?u8, 5), try drawScreen(header, "\x00", false, 5, &out));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\x1b[5 q") == null);
    out = .fixed(&buffer);
    header.cursor_shape = .none;
    try std.testing.expectEqual(@as(?u8, 5), try drawScreen(header, "\x00", false, 5, &out));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\x1b[?25h") == null);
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
    self.screen_started = true;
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
