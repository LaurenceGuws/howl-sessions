//! Linux host composition. No server, PTY, VT or Lua dependency.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const args = .{ .target = target, .optimize = optimize };
    const client = b.dependency("client", args);
    const host = b.addModule("host", .{ .root_source_file = b.path("src/Attach.zig"), .target = target, .optimize = optimize, .single_threaded = true });
    host.addImport("session_socket", client.module("socket"));
    host.addImport("session_wire", client.module("wire"));
    host.addImport("session_client", client.module("client"));
    host.addImport("hopward", b.dependency("hopward", args).module("hopward"));
    const cli = b.addExecutable(.{ .name = "howl-session", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    }) });
    cli.root_module.addImport("session_linux_host", host);
    cli.root_module.addImport("cli", b.dependency("cli_mod", args).module("cli"));
    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.0.0");
    cli.root_module.addOptions("build_options", options);
    b.installArtifact(cli);
    const check = b.step("check", "Compile the standalone Linux host");
    check.dependOn(&cli.step);
    const tests = b.step("test", "Run the standalone Linux host smoke");
    const cli_cases = .{
        .{ &.{}, "completion" },
        .{ &.{"--help"}, "completion" },
        .{ &.{"--version"}, "0.0.0" },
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
    const rejected_serve = b.addRunArtifact(cli);
    rejected_serve.addArg("serve");
    rejected_serve.expectExitCode(2);
    rejected_serve.expectStdErrMatch("unknown command");
    tests.dependOn(&rejected_serve.step);
}
