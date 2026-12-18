//! Standalone server CLI. Its build never imports an attachment host.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");
const linux = std.os.linux;
const Server = @import("Server.zig");
const Config = @import("Config.zig");
const Socket = @import("Socket.zig");
const Protocol = @import("Protocol.zig");
const G = cli.Grammar(enum { serve });
const limits: cli.Limits = .{ .tokens = 64, .bytes = 16 * 1024 };
const root: G.Command = .{
    .name = "howl-session-server",
    .description = "Run a foreground Sessions server; defaults to the private local socket",
    .action = .serve,
    .forward = true,
    .help_standalone = true,
    .options = &.{
        .{ .name = "config", .kind = .text, .description = "Startup Lua config path" },
        .{ .name = "name", .kind = .text, .description = "Private local session name" },
        .{ .name = "terminals", .kind = .unsigned, .value_name = "COUNT", .description = "Start this many terminals (0 to 16) before accepting commands" },
        .{ .name = "label", .kind = .text, .description = "Shared tab caption for the initial terminal" },
    },
    .examples = &.{ "howl-session-server", "howl-session-server --terminals 0 -- /usr/bin/bash", "howl-session-server -- /usr/bin/bash", "howl-session-server --config server.lua -- /usr/bin/bash" },
};

/// Runs the standalone foreground server with the same config and child argv.
pub fn main(init: std.process.Init) !u8 {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    if (!args.skip()) return 2;
    var tokens: [limits.tokens + 1][]const u8 = undefined;
    var n: usize = 0;
    while (n < tokens.len) : (n += 1) tokens[n] = args.next() orelse break;
    var scratch: [limits.tokens]cli.Binding = undefined;
    var out_buf: [4096]u8 = undefined;
    const file = std.Io.File.stdout();
    var out = file.writer(init.io, &out_buf);
    const input = tokens[0..n];
    switch (G.parse(&root, input, &scratch, limits)) {
        .help => |scope| try G.writeHelp(scope, &out.interface, try cli.fileStyle(file, init.io, init.environ_map)),
        .version => try out.interface.print("{s} {s}\n", .{ root.name, build_options.version }),
        .invoke => |call| return serve(
            init,
            if (call.option("config")) |value| value.text else null,
            if (call.option("name")) |value| value.text else null,
            if (call.option("label")) |value| value.text else "",
            if (call.option("terminals")) |value| value.unsigned else if (call.forwarded.len == 0) 0 else 1,
            call.forwarded,
            &out.interface,
        ) catch |err| {
            var buf: [1024]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(init.io, &buf);
            const message = switch (err) {
                error.ExactEndpointSelectionRequired => "choose at most one of --name or --config",
                error.InvalidTerminalCount => "--terminals must be between 0 and 16",
                error.EmptyRequiresLocal => "empty startup requires the default local management socket",
                error.LabelRequiresTerminal => "--label requires a bootstrap terminal",
                error.InvalidCaption => "label must be printable UTF-8 up to 96 bytes",
                error.InvalidSessionName => "use a 1–32 character local name (letters, digits, hyphens or underscores)",
                error.RuntimeDirectoryRequired => "XDG_RUNTIME_DIR must name your private runtime directory",
                error.AbsoluteProgramRequired => "provide an absolute program path after --",
                error.ExternalBindRequiresPeerAuthentication => "non-loopback listening requires peer authentication",
                error.InvalidSocketPath => "use an absolute Unix socket pathname",
                error.SocketDirectoryNotPrivate => "the socket directory must be private and owned by this account",
                error.SocketPathOccupied => "socket pathname already exists; refusing to replace it",
                else => @errorName(err),
            };
            try stderr.interface.print("howl-session-server: {s}\n", .{message});
            try stderr.interface.flush();
            return switch (err) {
                error.AbsoluteProgramRequired, error.EmptyRequiresLocal, error.LabelRequiresTerminal, error.ExternalBindRequiresPeerAuthentication, error.InvalidSocketPath, error.InvalidSessionName, error.ExactEndpointSelectionRequired, error.InvalidCaption, error.InvalidTerminalCount => 2,
                else => 1,
            };
        },
        .failure => |failure| {
            var buf: [1024]u8 = undefined;
            const err_file = std.Io.File.stderr();
            var err = err_file.writer(init.io, &buf);
            try G.writeDiagnostic(failure, &err.interface, try cli.fileStyle(err_file, init.io, init.environ_map));
            try err.interface.flush();
            return 2;
        },
    }
    try out.interface.flush();
    return 0;
}

test {
    std.testing.refAllDecls(@import("Terminal.zig"));
    std.testing.refAllDecls(@import("Config.zig"));
    std.testing.refAllDecls(@import("Server.zig"));
    std.testing.refAllDecls(@import("Socket.zig"));
    std.testing.refAllDecls(@import("Protocol.zig"));
}

/// Runs the selected listener and returns the last retired child's status.
fn serve(init: std.process.Init, config_path: ?[]const u8, name: ?[]const u8, caption: []const u8, count: u64, argv: []const []const u8, out: *std.Io.Writer) !u8 {
    if (count > Protocol.Inventory.max_terminals) return error.InvalidTerminalCount;
    if (argv.len != 0 and !std.fs.path.isAbsolute(argv[0])) return error.AbsoluteProgramRequired;
    if (count == 0 and (name != null or config_path != null)) return error.EmptyRequiresLocal;
    if (count == 0 and caption.len != 0) return error.LabelRequiresTerminal;
    if (config_path != null and name != null) return error.ExactEndpointSelectionRequired;
    const label = try Protocol.Inventory.Caption.parse(caption);
    const session_name = try Socket.SessionName.parse(name orelse "default");
    const endpoint: Socket.Endpoint = if (name != null) named: {
        const directory = try Socket.SessionDirectory.open(init.environ_map.get("XDG_RUNTIME_DIR"), true);
        defer directory.deinit();
        break :named .{ .unix = try directory.endpoint(session_name) };
    } else if (config_path) |path|
        (try Config.read(init.io, path)).listen
    else
        .{ .unix = try Socket.localServerPath(init.environ_map.get("XDG_RUNTIME_DIR"), true) };
    // Only the Unix endpoint authenticates the account. TCP stays a loopback development transport.
    if (endpoint == .tcp and endpoint.tcp.bytes[0] != 127) return error.ExternalBindRequiresPeerAuthentication;

    // Catch foreground hangup before creating a pathname we have to unlink.
    var shutdown = try Shutdown.open();
    defer shutdown.deinit();
    var listener = try Server.openListener(endpoint);
    var transferred = false;
    defer if (!transferred) listener.deinit();
    var server = try Server.ownListener(init.gpa, listener, session_name, .{
        .executable = if (argv.len == 0) "/bin/sh" else argv[0],
        .arguments = if (argv.len == 0) &.{"-i"} else argv[1..],
        .environment = init.minimal.environ,
        .terminal_environment = .{ .term = "xterm-256color", .colorterm = null },
        .rows = 24,
        .cols = 80,
        .history_rows = Protocol.Scrollback.max_lines,
    }, label, @intCast(count));
    transferred = true;
    defer server.deinit();
    server.named_management = config_path == null;
    switch (server.listener.endpoint) {
        .tcp => |address| try out.print("listening {f}\n", .{address}),
        .unix => |path| try out.print("listening unix:{s}\n", .{path.slice()}),
    }
    try out.flush();
    while (true) {
        switch (try server.step(-1, shutdown.read_fd)) {
            .more => {},
            .stop => return 128 +| try shutdown.readSignal(),
            .retire => return 0,
            .finished => |result| return switch (result) {
                .code => |code| code,
                .signal => |signal| 128 +| signal,
            },
        }
    }
}

const Shutdown = struct {
    read_fd: linux.fd_t,
    write_fd: linux.fd_t,
    previous_int: linux.Sigaction,
    previous_term: linux.Sigaction,
    previous_hup: linux.Sigaction,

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
        // A controlling-TTY hangup must reach normal child and socket cleanup.
        var previous_hup: linux.Sigaction = undefined;
        if (linux.errno(linux.sigaction(.INT, &action, &previous_int)) != .SUCCESS) return error.ShutdownSignalFailed;
        errdefer restore(.INT, &previous_int);
        if (linux.errno(linux.sigaction(.TERM, &action, &previous_term)) != .SUCCESS) return error.ShutdownSignalFailed;
        errdefer restore(.TERM, &previous_term);
        if (linux.errno(linux.sigaction(.HUP, &action, &previous_hup)) != .SUCCESS) return error.ShutdownSignalFailed;
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
            .previous_int = previous_int,
            .previous_term = previous_term,
            .previous_hup = previous_hup,
        };
    }

    fn deinit(self: *Shutdown) void {
        restore(.HUP, &self.previous_hup);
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
