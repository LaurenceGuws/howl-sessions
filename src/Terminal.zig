//! Owns one child PTY and its canonical VT, independently of any client.
const Terminal = @This();
const std = @import("std");
const pty = @import("howl_pty");
const vt = @import("howl_vt");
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

/// Exit status as reported by the PTY's child owner.
pub const ChildExit = pty.ChildExit;

process: pty.Owned,
emulator: vt.Terminal,
child_exit: ?ChildExit,
output_closed: bool,
write_closed: bool,
// Counts bytes still in VT when the master can no longer accept replies.
undelivered_reply_bytes: usize,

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

/// Services the terminal on the process's sole Linux thread until both child
/// exit and output EOF. A timeout leaves the terminal owned and resumable.
/// SIGCHLD wakes the loop; only the PTY observes and reaps its child.
pub fn runUntilExit(self: *Terminal, timeout_ms: u32) !ChildExit {
    if (self.output_closed) if (self.child_exit) |status| return status;
    const master = try self.process.masterFd();
    const deadline = try monotonicTime() + @as(u64, timeout_ms) * std.time.ns_per_ms;
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .CHLD);
    var previous_mask: linux.sigset_t = undefined;
    // Block after spawning so the child does not inherit our signal mask.
    if (linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &mask, &previous_mask)) != .SUCCESS)
        return error.SignalMaskFailed;
    defer {
        const restored = linux.sigprocmask(linux.SIG.SETMASK, &previous_mask, null);
        std.debug.assert(linux.errno(restored) == .SUCCESS);
    }
    const opened = linux.signalfd(-1, &mask, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
    if (linux.errno(opened) != .SUCCESS) return error.SignalFdFailed;
    const child_signal: linux.fd_t = @intCast(opened);
    defer {
        const closed = linux.close(child_signal);
        std.debug.assert(linux.errno(closed) == .SUCCESS);
    }

    // Account for an exit that raced registration, or happened between runs.
    try self.observeChildExit();
    while (true) {
        if (self.output_closed) if (self.child_exit) |status| return status;
        const now = try monotonicTime();
        if (now >= deadline) return error.TimedOut;
        const can_write = !self.write_closed and self.emulator.replyBytes().len != 0;
        var fds = [_]linux.pollfd{
            .{ .fd = if (self.output_closed) -1 else master, .events = linux.POLL.IN | (if (can_write) @as(i16, linux.POLL.OUT) else 0) },
            .{ .fd = child_signal, .events = linux.POLL.IN },
        };
        const remaining_ms = (deadline - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        const wait_ms: i32 = @intCast(@min(std.math.maxInt(i32), remaining_ms));
        switch (linux.errno(linux.poll(&fds, fds.len, wait_ms))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        const signal_events = fds[1].revents;
        if (signal_events & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0)
            return error.SignalFdFailed;
        if (signal_events & linux.POLL.IN != 0) {
            var info: linux.signalfd_siginfo = undefined;
            const bytes = std.mem.asBytes(&info);
            const read = linux.read(child_signal, bytes.ptr, bytes.len);
            switch (linux.errno(read)) {
                .SUCCESS => if (read != bytes.len) return error.SignalFdFailed,
                .INTR, .AGAIN => {},
                else => return error.SignalFdFailed,
            }
            try self.observeChildExit();
        }

        const ready = fds[0].revents;
        if (ready & linux.POLL.NVAL != 0) return error.InvalidMasterFd;
        const hangup = ready & linux.POLL.HUP != 0;
        // Like Howl App, retire the write side separately. Linux can report
        // HUP while the final bytes remain readable on the master.
        if (hangup) try self.closeWrite();
        if (can_write and !self.write_closed and ready & linux.POLL.OUT != 0)
            try self.writeReply();
        if (ready & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0)
            try self.readOutput(ready & (linux.POLL.HUP | linux.POLL.ERR) != 0);
    }
}

fn observeChildExit(self: *Terminal) !void {
    if (self.child_exit != null) return;
    switch (try self.process.observeChild()) {
        .running => {},
        .exited => |status| self.child_exit = status,
    }
}

fn writeReply(self: *Terminal) !void {
    const count = self.process.write(self.emulator.replyBytes()) catch |err| switch (err) {
        error.WouldBlock, error.Interrupted => return,
        error.ChildClosed => return self.closeWrite(),
        else => return err,
    };
    if (count == 0) return error.ReplyWriteStalled;
    try self.emulator.consumeReplyBytes(count);
}

fn closeWrite(self: *Terminal) !void {
    self.write_closed = true;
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
        // There is no host request policy here yet. Do not silently drop one.
        if (self.emulator.consequenceCount() != 0) return error.UnsupportedHostConsequence;
        if (self.write_closed) try self.retireUndeliverableReplies();
        remaining = remaining[progress.consumed..];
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
