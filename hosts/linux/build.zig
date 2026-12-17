//! Linux host composition. No server, PTY, VT or Lua dependency.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const args = .{ .target = target, .optimize = optimize };
    const client = b.dependency("client", args);
    const host = b.addModule("host", .{ .root_source_file = b.path("Attach.zig"), .target = target, .optimize = optimize, .single_threaded = true });
    host.addImport("session_socket", client.module("socket"));
    host.addImport("session_wire", client.module("wire"));
    host.addImport("session_client", client.module("client"));
    host.addImport("hopward", b.dependency("hopward", args).module("hopward"));
    const cli = b.addExecutable(.{ .name = "howl-session", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    }) });
    cli.root_module.addImport("session_linux_host", host);
    cli.root_module.addImport("cli", b.dependency("cli_mod", args).module("cli"));
    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.0.0");
    options.addOption(bool, "with_server", false);
    cli.root_module.addOptions("build_options", options);
    b.installArtifact(cli);
    const check = b.step("check", "Compile the standalone Linux host");
    check.dependOn(&cli.step);
    const tests = b.step("test", "Run the standalone Linux host smoke");
    const help = b.addRunArtifact(cli);
    help.addArgs(&.{ "attach", "socket", "--help" });
    help.expectStdOutMatch("PATH");
    tests.dependOn(&help.step);
    const rejected = b.addRunArtifact(cli);
    rejected.addArg("serve");
    rejected.expectExitCode(2);
    rejected.expectStdErrMatch("unknown command");
    tests.dependOn(&rejected.step);
}
