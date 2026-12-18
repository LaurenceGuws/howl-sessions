//! Owns one child PTY and its canonical VT, independently of any client.
const Terminal = @This();
const std = @import("std");
const pty = @import("howl_pty");
const vt = @import("howl_vt");
const Protocol = @import("Protocol.zig");
const linux = std.os.linux;

/// Options copied or consumed synchronously when starting a terminal.
pub const StartOptions = struct {
    executable: []const u8,
    arguments: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    environment: std.process.Environ,
    terminal_environment: pty.ChildEnvironment,
    rows: u16,
    cols: u16,
    history_rows: u16 = 0,
};

/// Maximum raw input admitted in one local service slot.
pub const max_input_bytes = 4096;

/// Errors from admitting a whole input slice (no partial admission).
pub const InputError = error{ InputTooLarge, InputPending, ChildClosed };

/// A failed PTY resize must not change canonical geometry.
pub const ResizeError = vt.Terminal.ResizeError || pty.ResizeError;

/// Exit status as reported by the PTY's child owner.
pub const ChildExit = pty.ChildExit;

process: pty.Owned,
emulator: vt.Terminal,
child_exit: ?ChildExit,
output_closed: bool,
write_closed: bool,
// Counts bytes still in VT when the master can no longer accept replies.
undelivered_reply_bytes: usize,
input: [max_input_bytes]u8,
input_start: usize,
input_end: usize,
// The reply prefix that was already queued when input was admitted.
replies_before_input: usize,
undelivered_input_bytes: usize,

/// Initializes this terminal in place and launches its child.
/// Keep it at this address until deinit; observation borrows its storage.
pub fn start(self: *Terminal, allocator: std.mem.Allocator, options: StartOptions) !void {
    try vt.Terminal.initWithHistoryInto(&self.emulator, allocator, options.rows, options.cols, options.history_rows);
    errdefer self.emulator.deinit();
    self.process = try pty.Owned.initProgram(
        allocator,
        options.environment,
        options.executable,
        options.arguments,
        options.cwd,
        options.terminal_environment,
    );
    errdefer self.process.deinit();
    try self.process.start(options.cols, options.rows);
    self.child_exit = null;
    self.output_closed = false;
    self.write_closed = false;
    self.undelivered_reply_bytes = 0;
    self.input_start = 0;
    self.input_end = 0;
    self.replies_before_input = 0;
    self.undelivered_input_bytes = 0;
}

/// Tears down the child and releases the terminal. Does not leave a live PTY.
pub fn deinit(self: *Terminal) void {
    self.process.deinit();
    self.emulator.deinit();
    self.* = undefined;
}

/// Borrows the canonical terminal state until its next mutation.
pub fn observation(self: *const Terminal) *const vt.Terminal.Observation {
    return self.emulator.observation();
}

/// Projects only rows already scrolled off the primary screen. With the
/// alternate bank active, the pinned VT does not expose primary history.
pub fn writeScrollback(self: *const Terminal, lines: u16, out: *std.Io.Writer) !void {
    const observed = self.observation();
    const current = observed.semanticView(0);
    if (current.is_alternate_screen) return error.ScrollbackAlternateScreen;
    var remaining: u32 = @min(lines, current.history_count);
    while (remaining != 0) {
        const view = observed.semanticView(remaining);
        const rows = @min(@as(u32, view.rows), remaining);
        for (0..rows) |y| {
            const row: u16 = @intCast(y);
            var blanks: usize = 0;
            for (0..view.cols) |x| {
                const col: u16 = @intCast(x);
                const cell = view.cellInfoAt(row, col);
                if (cell.x != 0 or cell.y != 0) continue;
                if (cell.codepoint == 0 or cell.attrs.invisible) {
                    blanks += @max(cell.width, 1);
                    continue;
                }
                try out.splatByteAll(' ', blanks);
                blanks = 0;
                var points: [24]u21 = undefined;
                for (view.cellScalarsAt(row, col, &points)) |point| {
                    var encoded: [4]u8 = undefined;
                    const scalar = if (Protocol.safeScalar(point)) point else 0xfffd;
                    const count = std.unicode.utf8Encode(scalar, &encoded) catch
                        try std.unicode.utf8Encode(0xfffd, &encoded);
                    try out.writeAll(encoded[0..count]);
                }
            }
            try out.writeByte('\n');
        }
        remaining -= rows;
    }
}

/// Copies literal PTY input for the next writable turn. Older VT replies
/// stay ahead of it; replies generated after admission stay behind it.
pub fn queueInput(self: *Terminal, bytes: []const u8) InputError!void {
    if (bytes.len == 0) return;
    if (self.write_closed or self.child_exit != null) return error.ChildClosed;
    if (bytes.len > self.input.len) return error.InputTooLarge;
    if (self.input_end != 0) return error.InputPending;
    @memcpy(self.input[0..bytes.len], bytes);
    self.input_end = bytes.len;
    self.replies_before_input = self.emulator.replyBytes().len;
}

/// Captures one whole paste under the child application's current VT mode.
pub fn queuePaste(self: *Terminal, text: []const u8) (InputError || error{ PasteDisabled, InvalidPaste })!void {
    if (!Protocol.Paste.valid(text)) return error.InvalidPaste;
    if (!self.emulator.interactionState().bracketed_paste) return error.PasteDisabled;
    const prefix = Protocol.Paste.start;
    const end = Protocol.Paste.end;
    var bytes: [max_input_bytes]u8 = undefined;
    @memcpy(bytes[0..prefix.len], prefix);
    @memcpy(bytes[prefix.len..][0..text.len], text);
    @memcpy(bytes[prefix.len + text.len ..][0..end.len], end);
    try self.queueInput(bytes[0 .. prefix.len + text.len + end.len]);
}

/// Sends one semantic input edge using the live VT's negotiated modes.
pub fn queueEvent(self: *Terminal, allocator: std.mem.Allocator, event: vt.Terminal.InputEvent) !bool {
    if (self.write_closed or self.child_exit != null) return error.ChildClosed;
    if (self.input_end != 0) return error.InputPending;
    var scratch: vt.Terminal.InputScratch = undefined;
    var encoded = try self.emulator.encodeInput(allocator, &scratch, event);
    defer encoded.deinit();
    try self.queueInput(encoded.bytes);
    return encoded.bytes.len != 0;
}

/// True while an admitted input chunk still has bytes to write.
pub fn inputPending(self: *const Terminal) bool {
    return self.input_end != 0;
}

/// Stops sending the remainder of the single owned input chunk.
pub fn discardInput(self: *Terminal) void {
    self.undelivered_input_bytes +|= self.input_end - self.input_start;
    self.input_start = 0;
    self.input_end = 0;
    self.replies_before_input = 0;
}

/// Prepares canonical rows and columns, updates the PTY, then commits the VT.
pub fn resize(self: *Terminal, rows: u16, cols: u16) ResizeError!void {
    var prepared = try self.emulator.prepareResize(rows, cols);
    defer prepared.deinit();
    try self.process.resize(cols, rows);
    prepared.commit();
}

/// Services the terminal on the process's sole Linux thread until both child
/// exit and output EOF. A timeout leaves the terminal owned and resumable.
/// SIGCHLD wakes the loop; only the PTY observes and reaps its child.
pub fn runUntilExit(self: *Terminal, timeout_ms: u32) !ChildExit {
    if (self.output_closed) if (self.child_exit) |status| return status;
    const deadline = try monotonicTime() + @as(u64, timeout_ms) * std.time.ns_per_ms;
    var wake = try ChildWake.open();
    defer wake.deinit();
    try self.observeChildExit();
    while (true) {
        if (self.output_closed) if (self.child_exit) |status| return status;
        const now = try monotonicTime();
        if (now >= deadline) return error.TimedOut;
        var fds = [_]linux.pollfd{
            try self.pollMaster(),
            .{ .fd = wake.fd, .events = linux.POLL.IN },
        };
        const remaining_ms = (deadline - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        const wait_ms: i32 = @intCast(@min(std.math.maxInt(i32), remaining_ms));
        switch (linux.errno(linux.poll(&fds, fds.len, wait_ms))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        if (try wake.consume(fds[1].revents)) try self.observeChildExit();
        try self.serviceMaster(fds[0].revents);
    }
}

/// Poll interest for one terminal. Stop watching the master after output EOF.
pub fn pollMaster(self: *const Terminal) !linux.pollfd {
    const wants_write = !self.write_closed and (self.input_end != 0 or self.emulator.replyBytes().len != 0);
    return .{
        .fd = if (self.output_closed) -1 else try self.process.masterFd(),
        .events = linux.POLL.IN | (if (wants_write) @as(i16, linux.POLL.OUT) else 0),
    };
}

/// Services at most one PTY write and one read for the supplied readiness.
pub fn serviceMaster(self: *Terminal, ready: i16) !void {
    if (ready & linux.POLL.NVAL != 0) return error.InvalidMasterFd;
    const hangup = ready & linux.POLL.HUP != 0;
    // HUP can close writes while the final bytes remain readable.
    if (hangup) try self.closeWrite();
    const wants_write = self.input_end != 0 or self.emulator.replyBytes().len != 0;
    if (wants_write and !self.write_closed and ready & linux.POLL.OUT != 0)
        try self.writePending();
    if (ready & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0)
        try self.readOutput(ready & (linux.POLL.HUP | linux.POLL.ERR) != 0);
}

/// Process signal wakeup shared by the PTYs on the sole Linux thread.
/// The PTY, not the signal payload, is the authority for child status.
pub const ChildWake = struct {
    fd: linux.fd_t,
    previous_mask: linux.sigset_t,

    /// Opens after bootstrapping, so those children inherit the original mask.
    pub fn open() !ChildWake {
        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, .CHLD);
        var previous_mask: linux.sigset_t = undefined;
        if (linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &mask, &previous_mask)) != .SUCCESS)
            return error.SignalMaskFailed;
        errdefer restoreMask(&previous_mask);
        const opened = linux.signalfd(-1, &mask, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
        if (linux.errno(opened) != .SUCCESS) return error.SignalFdFailed;
        const fd: linux.fd_t = @intCast(opened);
        return .{ .fd = fd, .previous_mask = previous_mask };
    }

    /// Lets a new child inherit the original mask, not the reactor's block.
    pub fn restoreBeforeSpawn(self: *const ChildWake) void {
        restoreMask(&self.previous_mask);
    }

    /// Restores the reactor block; the caller must then reobserve every child.
    pub fn blockAfterSpawn(self: *const ChildWake) void {
        var mask = self.previous_mask;
        linux.sigaddset(&mask, .CHLD);
        const result = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
        std.debug.assert(linux.errno(result) == .SUCCESS);
    }

    /// Closes the wake descriptor and restores the calling thread's mask.
    pub fn deinit(self: *ChildWake) void {
        closeFd(self.fd);
        restoreMask(&self.previous_mask);
        self.* = undefined;
    }

    /// Consumes one wake. The caller then asks every owned PTY about its child.
    pub fn consume(self: *const ChildWake, ready: i16) !bool {
        if (ready & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0)
            return error.SignalFdFailed;
        if (ready & linux.POLL.IN == 0) return false;
        var info: linux.signalfd_siginfo = undefined;
        const bytes = std.mem.asBytes(&info);
        const read = linux.read(self.fd, bytes.ptr, bytes.len);
        switch (linux.errno(read)) {
            .SUCCESS => if (read == bytes.len) return true else return error.SignalFdFailed,
            .INTR, .AGAIN => return false,
            else => return error.SignalFdFailed,
        }
    }

    fn restoreMask(mask: *const linux.sigset_t) void {
        const restored = linux.sigprocmask(linux.SIG.SETMASK, mask, null);
        std.debug.assert(linux.errno(restored) == .SUCCESS);
    }

    fn closeFd(fd: linux.fd_t) void {
        const closed = linux.close(fd);
        std.debug.assert(linux.errno(closed) == .SUCCESS);
    }
};

/// Refreshes cached status by asking only this terminal's PTY process.
pub fn observeChildExit(self: *Terminal) !void {
    if (self.child_exit != null) return;
    switch (try self.process.observeChild()) {
        .running => {},
        .exited => |status| self.child_exit = status,
    }
}

fn writePending(self: *Terminal) !void {
    const replies = self.emulator.replyBytes();
    const writing_input = self.input_end != 0 and self.replies_before_input == 0;
    const bytes = if (writing_input)
        self.input[self.input_start..self.input_end]
    else if (self.input_end != 0)
        replies[0..self.replies_before_input]
    else
        replies;
    const count = self.process.write(bytes[0..@min(bytes.len, max_input_bytes)]) catch |err| switch (err) {
        error.WouldBlock, error.Interrupted => return,
        error.ChildClosed => return self.closeWrite(),
        else => return err,
    };
    if (count == 0) return error.PtyWriteStalled;
    if (writing_input) {
        self.input_start += count;
        if (self.input_start == self.input_end) {
            self.input_start = 0;
            self.input_end = 0;
        }
    } else {
        try self.emulator.consumeReplyBytes(count);
        if (self.input_end != 0) self.replies_before_input -= count;
    }
}

fn closeWrite(self: *Terminal) !void {
    self.write_closed = true;
    self.undelivered_input_bytes +|= self.input_end - self.input_start;
    self.input_start = 0;
    self.input_end = 0;
    self.replies_before_input = 0;
    try self.retireUndeliverableReplies();
}

fn retireUndeliverableReplies(self: *Terminal) !void {
    const count = self.emulator.replyBytes().len;
    if (count == 0) return;
    try self.emulator.consumeReplyBytes(count);
    self.undelivered_reply_bytes +|= count;
}

fn readOutput(self: *Terminal, hangup: bool) !void {
    var buffer: [256]u8 = undefined;
    const count = self.process.read(&buffer) catch |err| switch (err) {
        error.WouldBlock => if (hangup) return error.PtyHangupWithoutEof else return,
        error.Interrupted => return,
        error.EndOfStream => 0,
        else => return err,
    };
    if (count == 0) {
        self.output_closed = true;
        return self.closeWrite();
    }
    const timestamp = try monotonicTime();
    var remaining = buffer[0..count];
    while (remaining.len != 0) {
        const progress = try self.emulator.feedAtServiceBoundary(remaining, timestamp);
        if (progress.input_blocked != null) return error.VtInputBlocked;
        if (progress.consumed == 0) return error.VtFeedStalled;
        while (self.emulator.consequenceHead()) |head| {
            switch (head) {
                .color_preference_query => |query| try self.emulator.replyColorPreference(query.id, self.colorPreference()),
                .container => |request| try self.handleContainer(request),
                .clipboard => |request| switch (request.protocol) {
                    // No host clipboard is attached. Drop writes and answer
                    // reads without exposing any local clipboard content.
                    .osc52 => {
                        if (request.kind == .query) {
                            if (!try self.emulator.replyClipboard(request.generation, ""))
                                return error.UnexpectedClipboardRequest;
                        } else {
                            try self.emulator.consumeConsequence(request.generation);
                        }
                    },
                    .kitty_5522 => try self.emulator.declineKittyClipboard(request.generation),
                },
                // No host UI or provider: consume notifications such as BEL
                // without closing the session. VT refuses if a reply is required.
                else => try self.emulator.consumeConsequence(head.id()),
            }
        }
        if (self.write_closed) try self.retireUndeliverableReplies();
        remaining = remaining[progress.consumed..];
    }
}

fn colorPreference(self: *const Terminal) vt.Terminal.ColorSchemePreference {
    // Use the virtual terminal background, not the attached program or UI theme.
    const background = self.emulator.presentation().background;
    const luma = @as(u32, background.r) * 299 + @as(u32, background.g) * 587 + @as(u32, background.b) * 114;
    return if (luma >= 128000) .light else .dark;
}

fn handleContainer(self: *Terminal, occurrence: vt.Terminal.ContainerOccurrence) !void {
    const id = occurrence.generation;
    switch (occurrence.request) {
        .report_screen_cells => {
            // Sessions has one virtual screen per terminal, not a desktop window.
            const view = self.emulator.semanticView(0);
            self.emulator.replyContainer(id, .{ .screen_cells = .{ .rows = view.rows, .cols = view.cols } }) catch |err| switch (err) {
                // A child that will not read replies cannot grow the queue.
                error.ReplyLimit => try self.emulator.declineContainerQuery(id),
                else => return err,
            };
        },
        .report_state, .report_position, .report_icon_title => try self.emulator.declineContainerQuery(id),
        // Child output cannot resize a PTY or manipulate an attached window.
        .deiconify, .iconify, .move, .resize_pixels, .raise, .lower, .resize_rows, .resize_columns, .resize_cells => try self.emulator.consumeConsequence(id),
    }
}

fn monotonicTime() error{ClockFailed}!u64 {
    var time: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &time)) != .SUCCESS)
        return error.ClockFailed;
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

const test_timeout_ms = 3000;

test "a child gets its cursor reply without an attached client" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\set -eu
        \\/usr/bin/stty raw -echo
        \\printf '\033[6n'
        \\reply=$(/usr/bin/dd bs=1 count=6 status=none)
        \\[[ $reply == $'\033[1;1R' ]] || exit 91
        \\printf 'reply-ok\r\nlate-tail'
        \\exit 7
    );
    defer terminal.deinit();
    try std.testing.expectEqual(Terminal.ChildExit{ .code = 7 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(usize, 0), terminal.emulator.replyBytes().len);
    try expectRow(&terminal, 0, "reply-ok");
    try expectRow(&terminal, 1, "late-tail");
}

test "a burst of audible bells does not block later terminal output" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\for ((i = 0; i < 100; i++)); do printf '\a'; done
        \\printf 'after-bells'
    );
    defer terminal.deinit();
    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(u16, 0), terminal.emulator.consequenceCount());
    try std.testing.expectEqual(@as(usize, 0), terminal.emulator.replyBytes().len);
    try expectRow(&terminal, 0, "after-bells");
}

test "clipboard writes never reach a host and reads return no data" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\set -eu
        \\/usr/bin/stty raw -echo
        \\printf '\033]52;c;U0VDUkVU\a\033]52;c;?\a'
        \\reply=$(/usr/bin/dd bs=1 count=9 status=none)
        \\[[ $reply == $'\033]52;c;\033\\' ]] || exit 92
        \\printf 'after-clipboard'
    );
    defer terminal.deinit();
    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(u16, 0), terminal.emulator.consequenceCount());
    try expectRow(&terminal, 0, "after-clipboard");
}

test "window geometry reports the terminal grid and declines desktop requests" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\set -eu
        \\/usr/bin/stty raw -echo
        \\printf '\033[11t\033[13t\033[20t\033[8;9;40t\033[3;24;50t\033[19t\033[5n'
        \\reply=$(/usr/bin/dd bs=1 count=13 status=none)
        \\[[ $reply == $'\033[9;3;32t\033[0n' ]] || exit 93
        \\[[ $(/usr/bin/stty size) == '3 32' ]] || exit 94
        \\printf 'after-window-requests'
    );
    defer terminal.deinit();
    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(u16, 0), terminal.emulator.consequenceCount());
    try expectRow(&terminal, 0, "after-window-requests");
}

test "the color preference query follows the virtual background" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\set -eu
        \\/usr/bin/stty raw -echo
        \\printf '\033[?996n'
        \\dark=$(/usr/bin/dd bs=1 count=9 status=none)
        \\[[ $dark == $'\033[?997;1n' ]] || exit 95
        \\printf '\033]11;#f6f4ef\a\033[?996n\033[5n'
        \\light=$(/usr/bin/dd bs=1 count=13 status=none)
        \\[[ $light == $'\033[?997;2n\033[0n' ]] || exit 96
        \\printf 'after-color-query'
    );
    defer terminal.deinit();
    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(u16, 0), terminal.emulator.consequenceCount());
    try expectRow(&terminal, 0, "after-color-query");
}

test "a real child receives older reply, local input and newer reply in order at its new size" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\set -eu
        \\/usr/bin/stty raw -echo
        \\printf '\033[6n'
        \\actual=$(/usr/bin/dd bs=1 count=16 status=none)
        \\[[ $actual == $'\033[1;1Rsample\033[0n' ]] || exit 91
        \\printf '%s\r\n' "$(/usr/bin/stty size)"
        \\printf '%s' "sample"
    );
    defer terminal.deinit();

    // Read the child's query without servicing writes, so the older reply
    // really is pending at the point of admission.
    var fds = [_]linux.pollfd{.{ .fd = try terminal.process.masterFd(), .events = linux.POLL.IN }};
    for (0..6) |_| {
        const ready = linux.poll(&fds, fds.len, test_timeout_ms);
        try std.testing.expectEqual(@as(usize, 1), ready);
        try std.testing.expect(fds[0].revents & linux.POLL.IN != 0);
        try terminal.readOutput(false);
        if (terminal.emulator.replyBytes().len != 0) break;
    }
    try std.testing.expectEqualStrings("\x1b[1;1R", terminal.emulator.replyBytes());
    try terminal.resize(5, 40);
    const view = terminal.observation().semanticView(0);
    try std.testing.expectEqual(@as(u16, 5), view.rows);
    try std.testing.expectEqual(@as(u16, 40), view.cols);
    const oversized: [max_input_bytes + 1]u8 = @splat(0);
    try std.testing.expectError(error.InputTooLarge, terminal.queueInput(&oversized));
    var input = "sample".*;
    try terminal.queueInput(&input);
    @memset(&input, '!');
    try std.testing.expectError(error.InputPending, terminal.queueInput("unaccepted"));
    // Stage a newer VT query before servicing writes to prove the boundary.
    const query = "\x1b[5n";
    const progress = try terminal.emulator.feedAtServiceBoundary(query, try monotonicTime());
    try std.testing.expectEqual(query.len, progress.consumed);
    try std.testing.expectEqualStrings("\x1b[1;1R\x1b[0n", terminal.emulator.replyBytes());

    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(usize, 0), terminal.undelivered_input_bytes);
    try expectRow(&terminal, 0, "5 40");
    try expectRow(&terminal, 1, "sample");
}

test "hangup accounts for accepted input that never reached the PTY" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal, "exit 0");
    defer terminal.deinit();
    try terminal.queueInput("unsent");
    // Witness HUP before running service so the pending write cannot win
    // a race with the test child closing its slave.
    var fds = [_]linux.pollfd{.{ .fd = try terminal.process.masterFd(), .events = 0 }};
    try std.testing.expectEqual(@as(usize, 1), linux.poll(&fds, fds.len, test_timeout_ms));
    try std.testing.expect(fds[0].revents & linux.POLL.HUP != 0);
    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(usize, "unsent".len), terminal.undelivered_input_bytes);
    try std.testing.expectError(error.ChildClosed, terminal.queueInput("not accepted"));
}

test "failed PTY resize preserves canonical size and revision" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal, "exec /usr/bin/sleep 30");
    defer terminal.deinit();
    const revision = terminal.observation().semanticSequence();
    terminal.process.stop();
    try std.testing.expectError(error.NotStarted, terminal.resize(5, 40));
    const snapshot = terminal.observation();
    try std.testing.expectEqual(revision, snapshot.semanticSequence());
    const view = snapshot.semanticView(0);
    try std.testing.expectEqual(@as(u16, 3), view.rows);
    try std.testing.expectEqual(@as(u16, 32), view.cols);
}

test "output advances while replies are backpressured and every reply arrives in order" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\set -eu
        \\/usr/bin/stty raw -echo
        \\printf '\033[5n\033[6n%.0s' {1..4096}
        \\printf 'before-read\r\n'
        \\actual=$(/usr/bin/dd bs=1 count=40960 status=none)
        \\expected=$(printf '\033[0n\033[1;1R%.0s' {1..4096})
        \\[[ $actual == "$expected" ]] || exit 91
        \\printf 'reply-ok'
    );
    defer terminal.deinit();
    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expectEqual(@as(usize, 0), terminal.undelivered_reply_bytes);
    try expectRow(&terminal, 0, "before-read");
    try expectRow(&terminal, 1, "reply-ok");
}

test "hangup retires undeliverable replies without losing final output" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\set -eu
        \\/usr/bin/stty raw -echo
        \\printf '\033[5n%.0s' {1..8192}
        \\printf 'final-tail'
    );
    defer terminal.deinit();
    try std.testing.expectEqual(ChildExit{ .code = 0 }, try terminal.runUntilExit(test_timeout_ms));
    try std.testing.expect(terminal.undelivered_reply_bytes > 0);
    try std.testing.expectEqual(@as(usize, 0), terminal.emulator.replyBytes().len);
    try expectRow(&terminal, 0, "final-tail");
}

test "child exit leaves terminal output open until the descendant closes it" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\trap '' HUP
        \\( /usr/bin/sleep 0.65; printf 'descendant-tail' ) &
        \\exit 8
    );
    defer terminal.deinit();
    try std.testing.expectError(error.TimedOut, terminal.runUntilExit(200));
    try std.testing.expectEqual(@as(?Terminal.ChildExit, .{ .code = 8 }), terminal.child_exit);
    try std.testing.expect(!terminal.output_closed);
    try std.testing.expectEqual(Terminal.ChildExit{ .code = 8 }, try terminal.runUntilExit(test_timeout_ms));
    try expectRow(&terminal, 0, "descendant-tail");
}

test "output EOF does not complete a terminal while the child is still running" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal,
        \\printf 'before-close'
        \\exec 0<&- 1>&- 2>&-
        \\/usr/bin/sleep 0.65
        \\exit 9
    );
    defer terminal.deinit();
    try std.testing.expectError(error.TimedOut, terminal.runUntilExit(200));
    try std.testing.expect(terminal.output_closed);
    try std.testing.expect(terminal.child_exit == null);
    try std.testing.expectEqual(Terminal.ChildExit{ .code = 9 }, try terminal.runUntilExit(test_timeout_ms));
    try expectRow(&terminal, 0, "before-close");
}

test "deinit closes the descriptor and reaps a child after a silent deadline" {
    var terminal: Terminal = undefined;
    try startTestTerminal(&terminal, "exec /usr/bin/sleep 30");
    const fd = blk: {
        defer terminal.deinit();
        try std.testing.expectError(error.TimedOut, terminal.runUntilExit(150));
        break :blk try terminal.process.masterFd();
    };
    try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    try expectNoChild();
}

test "failed exec unwinds the child and both owners" {
    var terminal: Terminal = undefined;
    try std.testing.expectError(error.ChildExecFailed, terminal.start(std.testing.allocator, .{
        // A searchable directory passes X_OK but cannot be execve'd.
        .executable = "/usr/bin",
        .environment = .empty,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .cols = 32,
        .rows = 3,
    }));
    try expectNoChild();
}

fn expectNoChild() !void {
    // Inspect but never reap here. The sole direct child must already be gone.
    var info = std.mem.zeroes(linux.siginfo_t);
    try std.testing.expectEqual(linux.E.CHILD, linux.errno(
        linux.waitid(.ALL, 0, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null),
    ));
}

fn startTestTerminal(terminal: *Terminal, script: []const u8) !void {
    try terminal.start(std.testing.allocator, .{
        .executable = "/usr/bin/bash",
        .arguments = &.{ "--noprofile", "--norc", "-c", script },
        .environment = .empty,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .cols = 32,
        .rows = 3,
    });
}

fn expectRow(terminal: *const Terminal, row: u16, expected: []const u8) !void {
    const view = terminal.observation().semanticView(0);
    for (expected, 0..) |byte, col| {
        try std.testing.expectEqual(@as(u21, byte), view.cellAt(row, @intCast(col)));
    }
}
