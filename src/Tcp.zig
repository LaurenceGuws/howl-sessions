//! Nonblocking IPv4 connection and monotonic deadline mechanics.
const std = @import("std");
const linux = std.os.linux;

/// Starts a connection without blocking. Poll before attempting I/O.
pub fn connect(endpoint: std.Io.net.Ip4Address) !linux.fd_t {
    const opened = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(opened);
    errdefer close(fd);
    const address: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, endpoint.port),
        .addr = @bitCast(endpoint.bytes),
    };
    switch (linux.errno(linux.connect(fd, &address, @sizeOf(linux.sockaddr.in)))) {
        .SUCCESS, .INPROGRESS, .INTR => {},
        else => return error.ConnectFailed,
    }
    return fd;
}

/// Releases a socket descriptor.
pub fn close(fd: linux.fd_t) void {
    const result = linux.close(fd);
    std.debug.assert(linux.errno(result) == .SUCCESS);
}

/// Absolute monotonic deadline. Interrupted syscalls never extend it.
pub const Deadline = struct {
    ns: u64,

    /// Starts a deadline relative to the current monotonic clock.
    pub fn start(timeout_ms: u32) !Deadline {
        return .{ .ns = try now() + @as(u64, timeout_ms) * std.time.ns_per_ms };
    }

    /// Milliseconds suitable for poll, rounding up positive fractions.
    pub fn remaining(self: Deadline) !i32 {
        const ns = self.ns -| try now();
        const rounded = (ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(std.math.maxInt(i32), rounded));
    }

    fn now() !u64 {
        var time: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.MONOTONIC, &time)) != .SUCCESS) return error.ClockFailed;
        return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
    }
};
