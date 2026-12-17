//! Stages the server and host artifacts and runs the repository gates.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const args = .{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    };
    const server = b.dependency("server", args);
    const cli = b.dependency("cli", args);
    const tui = b.dependency("tui", args);
    const server_bin = server.artifact("howl-session-server");
    const cli_bin = cli.artifact("hs");
    const tui_bin = tui.artifact("hs-tui");
    b.installArtifact(server_bin);
    b.installArtifact(cli_bin);
    b.installArtifact(tui_bin);

    const check = b.step("check", "Compile the packages and audit the repository");
    const tests = b.step("test", "Run the package suites and local attach smoke");
    for ([_]*std.Build.Dependency{ server, cli, tui }) |package| {
        check.dependOn(&package.builder.top_level_steps.get("check").?.step);
        tests.dependOn(&package.builder.top_level_steps.get("test").?.step);
    }
    const audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit.setCwd(b.path("."));
    check.dependOn(&audit.step);

    const smoke = b.addSystemCommand(&.{"/usr/bin/bash"});
    smoke.addFileArg(b.path("smoke.sh"));
    smoke.addArtifactArg(server_bin);
    smoke.addArtifactArg(cli_bin);
    smoke.setCwd(b.path("."));
    smoke.expectExitCode(0);
    tests.dependOn(&smoke.step);
    const interactive = b.addSystemCommand(&.{"/usr/bin/python3"});
    interactive.addFileArg(b.path("tui/smoke.py"));
    interactive.addArtifactArg(server_bin);
    interactive.addArtifactArg(cli_bin);
    interactive.addArtifactArg(tui_bin);
    interactive.setCwd(b.path("."));
    interactive.expectExitCode(0);
    tests.dependOn(&interactive.step);
    b.default_step = check;
}
