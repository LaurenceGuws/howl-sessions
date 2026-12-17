const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const terminal = b.createModule(.{
        .root_source_file = b.path("server/Terminal.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    terminal.addImport("howl_pty", b.dependency("howl_pty", .{
        .target = target,
        .optimize = optimize,
    }).module("howl_pty"));
    terminal.addImport("howl_vt", b.dependency("howl_vt", .{
        .target = target,
        .optimize = optimize,
    }).module("howl_vt"));
    const integration = b.addTest(.{
        .name = "session-terminal",
        .root_module = terminal,
    });

    const lua = b.dependency("lua_mod", .{
        .target = target,
        .optimize = optimize,
    }).module("lua");
    const config = b.createModule(.{ .root_source_file = b.path("server/Config.zig"), .target = target, .optimize = optimize });
    config.addImport("lua_mod", lua);
    const config_tests = b.addTest(.{ .name = "session-config", .root_module = config });
    const socket = b.createModule(.{ .root_source_file = b.path("transport/Socket.zig"), .target = target, .optimize = optimize });
    config.addImport("session_socket", socket);
    const socket_tests = b.addTest(.{ .name = "session-socket", .root_module = socket });
    const wire = b.createModule(.{ .root_source_file = b.path("protocol/Wire.zig"), .target = target, .optimize = optimize });
    const wire_tests = b.addTest(.{ .name = "session-wire", .root_module = wire });
    const server = b.createModule(.{
        .root_source_file = b.path("server/Server.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    server.addImport("session_terminal", terminal);
    server.addImport("session_socket", socket);
    server.addImport("session_wire", wire);
    server.addImport("session_config", config);
    const server_tests = b.addTest(.{ .name = "session-server", .root_module = server });

    // The foreground server and the Linux host only meet in the CLI
    // composition root; the host has no imports for PTY/VT or server state.
    const foreground_server = b.createModule(.{
        .root_source_file = b.path("server/Foreground.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    foreground_server.addImport("session_terminal", terminal);
    foreground_server.addImport("session_server", server);
    foreground_server.addImport("session_config", config);

    const linux_host = b.createModule(.{
        .root_source_file = b.path("hosts/linux/Attach.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    linux_host.addImport("session_socket", socket);
    linux_host.addImport("session_wire", wire);
    linux_host.addImport("hopward", b.dependency("hopward", .{
        .target = target,
        .optimize = optimize,
    }).module("hopward"));

    const cli = b.addExecutable(.{
        .name = "howl-session",
        .root_module = b.createModule(.{
            .root_source_file = b.path("cmd/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
        }),
    });
    cli.root_module.addImport("cli", b.dependency("cli_mod", .{
        .target = target,
        .optimize = optimize,
    }).module("cli"));
    cli.root_module.addImport("session_foreground", foreground_server);
    cli.root_module.addImport("session_linux_host", linux_host);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = @embedFile("build.zig.zon"),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| {
        b.default_step.dependOn(&b.addFail(b.fmt("Cannot read the Sessions package version: {t}", .{err})).step);
        return;
    };
    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);
    cli.root_module.addOptions("build_options", options);
    b.installArtifact(cli);

    const audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit.setCwd(b.path("."));
    const check = b.step("check", "Compile the terminal tests and audit owned Zig");
    check.dependOn(&integration.step);
    check.dependOn(&server_tests.step);
    check.dependOn(&wire_tests.step);
    check.dependOn(&socket_tests.step);
    check.dependOn(&config_tests.step);
    check.dependOn(&audit.step);
    check.dependOn(&cli.step);
    const tests = b.step("test", "Run the terminal integration tests");
    tests.dependOn(&b.addRunArtifact(integration).step);
    tests.dependOn(&b.addRunArtifact(server_tests).step);
    tests.dependOn(&b.addRunArtifact(wire_tests).step);
    tests.dependOn(&b.addRunArtifact(socket_tests).step);
    tests.dependOn(&b.addRunArtifact(config_tests).step);
    const cli_cases = .{
        .{ &.{}, "completion" },
        .{ &.{"--help"}, "completion" },
        .{ &.{"--version"}, manifest.version },
        .{ &.{ "attach", "--help" }, "IPV4" },
        .{ &.{ "attach", "route", "--help" }, "ROUTE" },
        .{ &.{ "attach", "socket", "--help" }, "PATH" },
        .{ &.{"__cli_describe_v1"}, "cli-mod/grammar/v1" },
        .{ &.{ "completion", "bash" }, "howl-session" },
        .{ &.{ "completion", "fish" }, "howl-session" },
        .{ &.{ "completion", "zsh" }, "howl-session" },
        .{ &.{ "completion", "nu" }, "howl-session" },
        .{ &.{ "completion", "pwsh" }, "howl-session" },
        .{ &.{ "__cli_complete_v1", "completion", "f" }, "fish" },
    };
    inline for (cli_cases) |case| {
        const run = b.addRunArtifact(cli);
        run.addArgs(case[0]);
        run.expectStdOutMatch(case[1]);
        tests.dependOn(&run.step);
    }
    const rejected = b.addRunArtifact(cli);
    rejected.addArgs(&.{ "completion", "not-a-shell" });
    rejected.expectExitCode(2);
    rejected.expectStdErrMatch("invalid value for SHELL");
    tests.dependOn(&rejected.step);
    const configs = b.addWriteFiles();
    const local_config = configs.add("local.lua", "return {listen={host='127.0.0.1',port=0}}");
    const external_config = configs.add("external.lua", "return {listen={host='0.0.0.0',port=0}}");
    const foreground = b.addRunArtifact(cli);
    foreground.addArgs(&.{ "serve", "--config" });
    foreground.addFileArg(local_config);
    foreground.addArgs(&.{ "--", "/usr/bin/bash", "--noprofile", "--norc", "-c", "test \"$1\" = --version && test -z \"$2\" && exit 7; exit 91", "_", "--version", "" });
    foreground.expectStdOutMatch("listening 127.0.0.1:");
    foreground.expectExitCode(7);
    tests.dependOn(&foreground.step);
    const external = b.addRunArtifact(cli);
    external.addArgs(&.{ "serve", "--config" });
    external.addFileArg(external_config);
    external.addArgs(&.{ "--", "/path/that/must/not/be/launched" });
    external.expectStdErrMatch("non-loopback listening requires peer authentication");
    external.expectExitCode(2);
    tests.dependOn(&external.step);
    const conflicts = b.addRunArtifact(cli);
    conflicts.addArgs(&.{ "attach", "127.0.0.1", "4712", "--input", "not sent", "--resize", "5x40" });
    conflicts.expectStdErrMatch("conflict");
    conflicts.expectExitCode(2);
    tests.dependOn(&conflicts.step);
    b.default_step = check;
}
