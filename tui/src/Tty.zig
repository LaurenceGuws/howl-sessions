//! The foreground TTY's descriptor, signal mask, and cooked/raw mode boundary.
const Tty = @This();
const std = @import("std");
const linux = std.os.linux;
const Client = @import("session_client");
const Socket = Client.Socket;
const Protocol = Client.Protocol;
const screen_ms = 250;

fd: linux.fd_t,
saved: linux.termios,
signal_fd: linux.fd_t,
previous_mask: linux.sigset_t,

/// Captures the foreground terminal without changing its input mode.
pub fn open() !Tty {
    const fd = std.posix.openat(std.Io.Dir.cwd().handle, "/dev/tty", .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0) catch return error.TtyRequired;
    errdefer Socket.close(fd);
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
    return .{ .fd = fd, .saved = saved, .signal_fd = signal_fd, .previous_mask = previous_mask };
}

/// Releases the descriptor and signal scope after the screen and mode are restored.
pub fn deinit(self: *const Tty) void {
    Socket.close(self.signal_fd);
    Socket.close(self.fd);
    restoreMask(&self.previous_mask);
}

/// An attached terminal receives keys literally, including control keys.
pub fn enterRaw(self: *const Tty) !void {
    var raw = self.saved;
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
    try setMode(self.fd, &raw, .NOW);
}

/// Restores local line editing before returning to the picker or calling shell.
pub fn restoreMode(self: *const Tty, discard_input: bool) !void {
    try setMode(self.fd, &self.saved, if (discard_input) .FLUSH else .NOW);
}

/// Returns validated geometry for an attached terminal.
pub fn size(self: *const Tty) !?Protocol.Size {
    var geometry: std.posix.winsize = undefined;
    while (true) switch (linux.errno(linux.ioctl(self.fd, linux.T.IOCGWINSZ, @intFromPtr(&geometry)))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.TtySizeReadFailed,
    };
    if (geometry.row == 0 or geometry.col == 0) return null;
    if (Protocol.gridCellCount(geometry.row, geometry.col)) |_| {} else |_| return error.LocalViewportTooLarge;
    return .{ .rows = geometry.row, .cols = geometry.col };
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

fn requireForeground(fd: linux.fd_t) !void {
    var group: linux.pid_t = undefined;
    if (linux.errno(linux.tcgetpgrp(fd, &group)) != .SUCCESS or group <= 0 or
        linux.getpgid(0) != @as(usize, @intCast(group))) return error.TtyNotForeground;
}

/// Handles window-change notifications; other signals request a clean exit.
pub fn readSignal(self: *const Tty) !void {
    var info: linux.signalfd_siginfo = undefined;
    const bytes = std.mem.asBytes(&info);
    const count = linux.read(self.signal_fd, bytes.ptr, bytes.len);
    if (count != bytes.len) return error.TtySignalFailed;
    if (info.signo != @backingInt(linux.SIG.WINCH)) return error.DriveInterrupted;
}

/// Reads one chunk of cooked input with priority for terminal shutdown.
pub fn readCooked(self: *const Tty, bytes: []u8) !usize {
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = self.signal_fd, .events = linux.POLL.IN },
            .{ .fd = self.fd, .events = linux.POLL.IN },
        };
        switch (linux.errno(linux.poll(&fds, fds.len, -1))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        if (fds[0].revents != 0) try self.readSignal();
        if (fds[1].revents & linux.POLL.IN == 0) {
            if (fds[1].revents != 0) return 0;
            continue;
        }
        const count = linux.read(self.fd, bytes.ptr, bytes.len);
        switch (linux.errno(count)) {
            .SUCCESS => return count,
            .AGAIN, .INTR => continue,
            else => return error.StdinFailed,
        }
    }
}

/// Writes a small local screen buffer or cleanup once, with a bounded deadline.
pub fn writeScreen(self: *const Tty, bytes: []const u8) !void {
    const deadline = try Socket.Deadline.start(screen_ms);
    var remaining = bytes;
    while (remaining.len != 0) {
        const timeout = try deadline.remaining();
        if (timeout == 0) return error.DisplayStalled;
        var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.OUT }};
        switch (linux.errno(linux.poll(&fds, fds.len, timeout))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.DisplayClosed,
        }
        if (fds[0].revents & linux.POLL.OUT == 0)
            return if (fds[0].revents == 0) error.DisplayStalled else error.DisplayClosed;
        const count = linux.write(self.fd, remaining.ptr, remaining.len);
        switch (linux.errno(count)) {
            .AGAIN, .INTR => continue,
            .SUCCESS => if (count == 0) return error.DisplayClosed,
            else => return error.DisplayClosed,
        }
        remaining = remaining[count..];
    }
}
