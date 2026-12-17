//! Standalone server CLI. Its build never imports an attachment host.
const std = @import("std");
const cli = @import("cli");
const build_options = @import("build_options");
const Foreground = @import("Foreground.zig");
const G = cli.Grammar(enum { serve });
const limits: cli.Limits = .{ .tokens = 64, .bytes = 16 * 1024 };
const root: G.Command = .{
    .name = "howl-session-server",
    .description = "Run one named local terminal or a configured terminal in the foreground",
    .action = .serve,
    .forward = true,
    .help_standalone = true,
    .options = &.{
        .{ .name = "config", .kind = .text, .description = "Startup Lua config path" },
        .{ .name = "name", .kind = .text, .description = "Private local terminal name" },
    },
    .examples = &.{ "howl-session-server --name work -- /usr/bin/bash", "howl-session-server --config server.lua -- /usr/bin/bash" },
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
    const input: []const []const u8 = if (n == 0) &.{"--help"} else tokens[0..n];
    switch (G.parse(&root, input, &scratch, limits)) {
        .help => |scope| try G.writeHelp(scope, &out.interface, try cli.fileStyle(file, init.io, init.environ_map)),
        .version => try out.interface.print("{s} {s}\n", .{ root.name, build_options.version }),
        .invoke => |call| return Foreground.serve(
            init,
            if (call.option("config")) |value| value.text else null,
            if (call.option("name")) |value| value.text else null,
            call.forwarded,
            &out.interface,
        ) catch |err| {
            var buf: [1024]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(init.io, &buf);
            const message = switch (err) {
                error.ExactEndpointSelectionRequired => "choose exactly one of --name or --config",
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
                error.AbsoluteProgramRequired, error.ExternalBindRequiresPeerAuthentication, error.InvalidSocketPath, error.InvalidSessionName, error.ExactEndpointSelectionRequired => 2,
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
    std.testing.refAllDecls(@import("Wire.zig"));
    std.testing.refAllDecls(@import("Named.zig"));
}
