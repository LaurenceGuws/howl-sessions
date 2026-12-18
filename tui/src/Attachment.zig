//! Owns one live terminal attachment. A slow display delays frame credit,
//! not remote PTY output.
const std = @import("std");
const linux = std.os.linux;
const Client = @import("session_client");
const Socket = Client.Socket;
const Protocol = Client.Protocol;
const InputDecoder = @import("InputDecoder.zig");
const Tty = @import("Tty.zig");
const input_chunk = 1024;
const Attachment = @This();
const turn_ms = 3000;
const enter_screen = "\x1b[?1049h\x1b[?2004h";
const leave_screen = "\x18\x1b[?2004l\x1b[0m\x1b[?1049l\x1b[0 q\x1b[?25h";
const leave_pane = "\x18\x1b[?2004l\x1b[0m\x1b[0 q\x1b[?25h";
const Receive = enum { tag, snapshot_header, snapshot_body, result };
const Send = enum { idle, control, seen };

const Escape = struct {
    pending: bool = false,
    const prefix = 0x1d;
    const Action = enum { none, detach };

    fn filter(self: *Escape, bytes: []const u8, out: []u8) struct { len: usize, action: Action } {
        var n: usize = 0;
        for (bytes) |byte| {
            if (self.pending) {
                self.pending = false;
                if (byte == 'd') return .{ .len = n, .action = .detach };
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
}

allocator: std.mem.Allocator,
tty: *const Tty,
surface: Surface,
escape: Escape = .{},
input: InputDecoder = .{},
marker_until: ?Socket.Deadline = null,
history_offset: u16 = 0,
can_page_up: bool = false,
history_target: bool = false,
view_until: ?Socket.Deadline = null,
local_input: [input_chunk]u8 = undefined,
local_start: usize = 0,
local_end: usize = 0,
detaching: bool = false,
socket: linux.fd_t,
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

/// Explains attachment failures after the local TTY has been restored.
// zig-audit: acknowledge anyerror
// reason: The presentation boundary reports both transport and TTY errors without changing their sets.
pub fn failureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.LocalViewportTooLarge => std.fmt.comptimePrint("viewport exceeds {d} cells or {d} rows/columns; shrink the local terminal and reattach", .{ Protocol.max_cells, Protocol.max_axis }),
        error.TerminalMissing => "that terminal no longer exists; open the picker again",
        error.PasteDisabled => "paste not sent: the application has not enabled bracketed paste",
        error.PasteTooLarge => std.fmt.comptimePrint("paste not sent: text exceeds {d} bytes", .{Protocol.Paste.max_bytes}),
        error.InvalidPaste => "paste not sent: expected UTF-8 text without control keys",
        error.IncompletePaste => "paste not sent: incomplete bracketed paste",
        error.HistoryUnavailable => "history is only available on a private Unix attachment",
        error.HistoryTimedOut => "history view did not arrive in time; the terminal may still be running",
        error.ControlOutcomeUnknown => "input or resize receipt missing; inspect the terminal before retrying",
        else => @errorName(err),
    };
}

/// A direct attach owns its alternate screen; a pane borrows the workspace's.
pub const Surface = enum { direct, pane };

/// Drives one terminal without taking ownership of the caller's TTY or socket.
pub fn run(allocator: std.mem.Allocator, tty: *const Tty, fd: linux.fd_t, session: []const u8, terminal: u64, surface: Surface) !void {
    const size = try tty.size();
    const deadline = try Socket.Deadline.start(turn_ms);
    try Client.startDrive(fd, session, terminal, deadline);
    try tty.enterRaw();
    var attachment: Attachment = .{
        .allocator = allocator,
        .socket = fd,
        .read_until = deadline,
        .tty = tty,
        .desired_size = size,
        .surface = surface,
    };
    defer {
        if (attachment.body) |buffer| allocator.free(buffer);
        if (attachment.output) |buffer| allocator.free(buffer);
    }
    const result = attachment.pump();
    const screen_result = if (attachment.screen_started)
        tty.writeScreen(if (surface == .direct) leave_screen else leave_pane)
    else {};
    try tty.restoreMode(attachment.input.active or attachment.local_start < attachment.local_end);
    try screen_result;
    try result;
}

fn pump(self: *Attachment) !void {
    while ((self.socket_open or self.output != null) and !(self.detaching and self.control_until == null))
        try self.step();
    if (self.control_until != null) return error.ControlOutcomeUnknown;
}

fn step(self: *Attachment) !void {
    const input_fd = self.tty.fd;
    if (self.socket_open and !self.detaching and self.attachment != null and self.control_until == null and self.view_until == null) {
        if (self.desired_size) |size| {
            const previous = self.remote_size.?;
            if (previous.rows != size.rows or previous.cols != size.cols) {
                if (self.history_offset != 0) {
                    try self.selectHistory(0);
                } else {
                    self.control[@sizeOf(Protocol.RequestBytes)..][0..@sizeOf(Protocol.Size.Bytes)].* = size.encode();
                    try self.queueControl(.resize, @sizeOf(Protocol.Size.Bytes));
                    self.remote_size = size;
                }
            }
        }
    }
    if (self.canReadKeys()) {
        while (self.canReadKeys() and self.local_start < self.local_end) try self.consumeLocal();
        if (self.canReadKeys()) if (self.marker_until) |deadline| {
            if (try deadline.remaining() == 0) {
                self.marker_until = null;
                const keys = self.input.flushOpener();
                if (self.history_offset != 0 and keys.len == 1) {
                    try self.navigate(.live);
                } else {
                    try self.sendKeys(keys);
                }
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
        if (self.marker_until) |deadline| {
            const remaining = try deadline.remaining();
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
        .{ .fd = if (self.canReadKeys() and self.local_start == self.local_end) input_fd else -1, .events = linux.POLL.IN },
        .{ .fd = if (self.output != null) self.tty.fd else -1, .events = linux.POLL.OUT },
        .{ .fd = self.tty.signal_fd, .events = linux.POLL.IN },
    };
    switch (linux.errno(linux.poll(&fds, fds.len, timeout))) {
        .SUCCESS => {},
        .INTR => return,
        else => return error.PollFailed,
    }
    var resized = false;
    if (fds[3].revents & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) {
        self.tty.readSignal() catch |err| {
            if (err == error.DriveInterrupted and self.control_until != null) return error.ControlOutcomeUnknown;
            return err;
        };
        self.desired_size = try self.tty.size();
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

fn canReadKeys(self: *const Attachment) bool {
    return self.stdin_open and self.screen_started and !self.detaching and self.socket_open and
        self.attachment != null and self.control_until == null and self.view_until == null;
}

fn readInput(self: *Attachment, fd: linux.fd_t) !void {
    if (!self.canReadKeys()) return;
    const read = linux.read(fd, &self.local_input, self.local_input.len);
    switch (linux.errno(read)) {
        .AGAIN, .INTR => return,
        .SUCCESS => {},
        else => return error.StdinFailed,
    }
    if (read == 0) {
        self.stdin_open = false;
        if (self.input.active) return error.IncompletePaste;
        return self.sendKeys(self.input.flushOpener());
    }
    self.local_start = 0;
    self.local_end = read;
    try self.consumeLocal();
}

fn consumeLocal(self: *Attachment) !void {
    var keys: [input_chunk + Protocol.Paste.start.len]u8 = undefined;
    const scan = self.input.scan(self.local_input[self.local_start..self.local_end], &keys, self.can_page_up, self.history_offset != 0);
    self.local_start += scan.consumed;
    self.marker_until = if (self.input.pendingOpener()) try Socket.Deadline.start(30) else null;
    if (self.history_offset != 0 and (scan.event == .paste or scan.event == .too_large)) return;
    switch (scan.event) {
        .none => {},
        .keys => |len| try self.sendKeys(keys[0..len]),
        .page => |page| try self.navigate(page),
        .too_large => return error.PasteTooLarge,
        .paste => |len| {
            const data = self.control[@sizeOf(Protocol.RequestBytes)..][0..len];
            @memcpy(data, self.input.text[0..len]);
            try self.queueControl(.paste, len);
        },
    }
}

fn sendKeys(self: *Attachment, raw: []const u8) !void {
    if (self.history_offset != 0) return;
    const filtered = self.escape.filter(raw, self.control[@sizeOf(Protocol.RequestBytes)..]);
    self.detaching = filtered.action == .detach;
    if (filtered.len != 0) try self.queueControl(.input, filtered.len);
}

fn navigate(self: *Attachment, action: InputDecoder.Page) !void {
    const offset = self.history_offset;
    const step_rows = @max(1, self.snapshot_header.rows -| 1);
    try self.selectHistory(switch (action) {
        .live => 0,
        .older => @min(Protocol.Scrollback.max_lines, offset +| step_rows),
        .newer => offset -| step_rows,
    });
}

fn selectHistory(self: *Attachment, offset: u16) !void {
    const header_len = @sizeOf(Protocol.RequestBytes);
    std.mem.writeInt(u16, self.control[header_len..][0..2], offset, .big);
    self.history_target = offset != 0;
    self.escape.pending = false;
    self.view_until = try Socket.Deadline.start(turn_ms);
    try self.queueControl(.view, @sizeOf(Protocol.ViewOffset.Bytes));
}

fn queueControl(self: *Attachment, kind: Protocol.Request.Kind, length: usize) !void {
    const header_len = @sizeOf(Protocol.RequestBytes);
    const header: Protocol.Request = .{ .kind = kind, .attachment = self.attachment.?, .length = @intCast(length) };
    self.control[0..header_len].* = header.encode();
    self.control_len = header_len + length;
    self.control_until = try Socket.Deadline.start(turn_ms);
}

fn readSocket(self: *Attachment) !void {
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
            self.history_offset = self.snapshot_header.history_offset;
            self.can_page_up = !self.snapshot_header.alternate_screen and self.snapshot_header.history_available;
            if (self.view_until != null and self.control_until == null and
                ((self.history_offset != 0) == self.history_target or !self.can_page_up))
                self.view_until = null;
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
                .history_unavailable => if (self.view_until != null) {
                    self.view_until = null;
                } else return error.HistoryUnavailable,
                else => return error.ControlFailed,
            }
            self.control_until = null;
            self.nextFrame();
        },
    }
}

fn nextFrame(self: *Attachment) void {
    self.receive = .tag;
    self.received = 0;
    self.read_until = null;
}

fn render(self: *Attachment, body: []const u8) !void {
    var storage: std.Io.Writer.Allocating = .init(self.allocator);
    defer storage.deinit();
    const header = self.snapshot_header;
    if (self.screen_size == null) try storage.writer.writeAll(if (self.surface == .direct) enter_screen else "\x1b[?2004h");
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
    // Hide the cursor during repaint; only a live frame restores it below.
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
    if (header.history_offset != 0) {
        // Overlay the last row and leave the cursor hidden on a history page.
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

fn writeDisplay(self: *Attachment) !void {
    const output = self.output orelse return;
    const tail = output[self.output_sent..];
    const written = linux.write(self.tty.fd, tail.ptr, @min(4096, tail.len));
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

fn writeSocket(self: *Attachment) !void {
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
