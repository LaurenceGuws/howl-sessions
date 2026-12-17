//! A foreground Sessions process owns exactly one child and its listener.
const std = @import("std");
const linux = std.os.linux;
const Terminal = @import("Terminal.zig");
const Server = @import("Server.zig");
const Config = @import("Config.zig");
const Named = @import("Named.zig");
const Socket = @import("Socket.zig");

/// Runs one explicit config or local name and argv, returning the child's shell exit status.
pub fn serve(init: std.process.Init, config_path: ?[]const u8, name: ?[]const u8, argv: []const []const u8, out: *std.Io.Writer) !u8 {
    if (argv.len == 0 or !std.fs.path.isAbsolute(argv[0])) return error.AbsoluteProgramRequired;
    if ((config_path == null) == (name == null)) return error.ExactEndpointSelectionRequired;
    const endpoint: Socket.Endpoint = if (name) |value| named: {
        const parsed = try Named.Name.parse(value);
        const directory = try Named.Directory.open(init.environ_map.get("XDG_RUNTIME_DIR"), true);
        defer directory.close();
        break :named .{ .unix = try directory.endpoint(parsed) };
    } else (try Config.read(init.io, config_path.?)).listen;
    // Only the Unix endpoint authenticates the account. TCP stays a loopback development transport.
    if (endpoint == .tcp and endpoint.tcp.bytes[0] != 127) return error.ExternalBindRequiresPeerAuthentication;

    var listener = try Server.openListener(endpoint);
    var transferred = false;
    defer if (!transferred) listener.deinit();
    var shutdown = try Shutdown.open();
    defer shutdown.deinit();
    var terminal: Terminal = undefined;
    try terminal.start(init.gpa, .{
        .executable = argv[0],
        .arguments = argv[1..],
        .environment = init.minimal.environ,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .rows = 24,
        .cols = 80,
    });
    defer terminal.deinit();

    var server = try Server.ownListener(init.gpa, &terminal, listener);
    transferred = true;
    defer server.deinit();
    server.named_management = name != null;
    switch (server.listener.endpoint) {
        .tcp => |address| try out.print("listening {f}\n", .{address}),
        .unix => |path| try out.print("listening unix:{s}\n", .{path.slice()}),
    }
    try out.flush();
    while (true) {
        if (terminal.output_closed) if (terminal.child_exit) |result| {
            if (!server.watchPending()) return switch (result) {
                .code => |code| code,
                .signal => |signal| 128 +| signal,
            };
        };
        switch (try server.step(-1, shutdown.read_fd)) {
            .more => {},
            .stop => return 128 +| try shutdown.readSignal(),
            .retire => return 0,
        }
    }
}

const Shutdown = struct {
    read_fd: linux.fd_t,
    write_fd: linux.fd_t,
    previous_int: linux.Sigaction,
    previous_term: linux.Sigaction,

    // One foreground process on one thread. The handler only writes a byte
    // to wake poll; child cleanup and all other work happen outside it.
    var signal_pipe: std.atomic.Value(linux.fd_t) = .init(-1);

    fn open() !Shutdown {
        var fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS)
            return error.ShutdownPipeFailed;
        errdefer close(fds[0]);
        errdefer close(fds[1]);
        std.debug.assert(signal_pipe.load(.monotonic) == -1);
        signal_pipe.store(fds[1], .monotonic);
        errdefer signal_pipe.store(-1, .monotonic);
        const action: linux.Sigaction = .{
            .handler = .{ .handler = wake },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        var previous_int: linux.Sigaction = undefined;
        var previous_term: linux.Sigaction = undefined;
        if (linux.errno(linux.sigaction(.INT, &action, &previous_int)) != .SUCCESS) return error.ShutdownSignalFailed;
        errdefer restore(.INT, &previous_int);
        if (linux.errno(linux.sigaction(.TERM, &action, &previous_term)) != .SUCCESS) return error.ShutdownSignalFailed;
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
            .previous_int = previous_int,
            .previous_term = previous_term,
        };
    }

    fn deinit(self: *Shutdown) void {
        restore(.TERM, &self.previous_term);
        restore(.INT, &self.previous_int);
        signal_pipe.store(-1, .monotonic);
        close(self.write_fd);
        close(self.read_fd);
    }

    fn readSignal(self: *const Shutdown) !u8 {
        var byte: [1]u8 = undefined;
        while (true) {
            const result = linux.read(self.read_fd, &byte, byte.len);
            switch (linux.errno(result)) {
                .SUCCESS => if (result == 1) return byte[0] else return error.ShutdownReadFailed,
                .INTR => continue,
                else => return error.ShutdownReadFailed,
            }
        }
    }

    fn wake(signal: linux.SIG) callconv(.c) void {
        const fd = signal_pipe.load(.monotonic);
        if (fd < 0) return;
        const byte: [1]u8 = .{@intCast(@backingInt(signal))};
        while (linux.errno(linux.write(fd, &byte, byte.len)) == .INTR) {}
    }

    fn restore(signal: linux.SIG, previous: *const linux.Sigaction) void {
        const result = linux.sigaction(signal, previous, null);
        std.debug.assert(linux.errno(result) == .SUCCESS);
    }

    fn close(fd: linux.fd_t) void {
        const result = linux.close(fd);
        std.debug.assert(linux.errno(result) == .SUCCESS);
    }
};
