//! Owns the terminal lifecycle, bind configuration, and foreground server.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const args = .{ .target = target, .optimize = optimize };
    const client = b.dependency("client", args);
    const terminal = b.createModule(.{ .root_source_file = b.path("src/Terminal.zig"), .target = target, .optimize = optimize, .single_threaded = true });
    terminal.addImport("howl_pty", b.dependency("howl_pty", args).module("howl_pty"));
    terminal.addImport("howl_vt", b.dependency("howl_vt", args).module("howl_vt"));
    const config = b.createModule(.{ .root_source_file = b.path("src/Config.zig"), .target = target, .optimize = optimize });
    config.addImport("lua_mod", b.dependency("lua_mod", args).module("lua"));
    config.addImport("session_socket", client.module("socket"));
    const server = b.createModule(.{ .root_source_file = b.path("src/Server.zig"), .target = target, .optimize = optimize, .single_threaded = true });
    server.addImport("session_terminal", terminal);
    server.addImport("session_config", config);
    server.addImport("session_socket", client.module("socket"));
    server.addImport("session_wire", client.module("wire"));
    const foreground = b.addModule("foreground", .{ .root_source_file = b.path("src/Foreground.zig"), .target = target, .optimize = optimize, .single_threaded = true });
    foreground.addImport("session_terminal", terminal);
    foreground.addImport("session_config", config);
    foreground.addImport("session_server", server);
    const cli = b.addExecutable(.{ .name = "howl-session-server", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    }) });
    cli.root_module.addImport("session_foreground", foreground);
    cli.root_module.addImport("cli", b.dependency("cli_mod", args).module("cli"));
    b.installArtifact(cli);
    const check = b.step("check", "Compile the server executable and tests");
    const tests = b.step("test", "Run the server, PTY and config tests");
    for ([_]*std.Build.Module{ terminal, config, server }) |module| {
        const suite = b.addTest(.{ .root_module = module });
        check.dependOn(&suite.step);
        tests.dependOn(&b.addRunArtifact(suite).step);
    }
    check.dependOn(&cli.step);
    const help = b.addRunArtifact(cli);
    help.addArg("--help");
    help.expectStdOutMatch("howl-session-server");
    tests.dependOn(&help.step);
    const configs = b.addWriteFiles();
    const local_config = configs.add("local.lua", "return {listen={host='127.0.0.1',port=0}}");
    const external_config = configs.add("external.lua", "return {listen={host='0.0.0.0',port=0}}");
    const launch = b.addRunArtifact(cli);
    launch.addArgs(&.{"--config"});
    launch.addFileArg(local_config);
    launch.addArgs(&.{ "--", "/usr/bin/bash", "--noprofile", "--norc", "-c", "test \"$1\" = --version && test -z \"$2\" && exit 7; exit 91", "_", "--version", "" });
    launch.expectStdOutMatch("listening 127.0.0.1:");
    launch.expectExitCode(7);
    tests.dependOn(&launch.step);
    const external = b.addRunArtifact(cli);
    external.addArgs(&.{"--config"});
    external.addFileArg(external_config);
    external.addArgs(&.{ "--", "/path/that/must/not/be/launched" });
    external.expectStdErrMatch("non-loopback listening requires peer authentication");
    external.expectExitCode(2);
    tests.dependOn(&external.step);
}
