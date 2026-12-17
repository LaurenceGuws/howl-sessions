//! Stages the server and host artifacts and runs the repository gates.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const args = .{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    };
    const client = b.dependency("client", args);
    const server = b.dependency("server", args);
    const host = b.dependency("host", args);
    const server_bin = server.artifact("howl-session-server");
    const host_bin = host.artifact("howl-session");
    b.installArtifact(server_bin);
    b.installArtifact(host_bin);

    const check = b.step("check", "Compile the packages and audit the repository");
    const tests = b.step("test", "Run the package suites and local attach smoke");
    for ([_]*std.Build.Dependency{ client, server, host }) |package| {
        check.dependOn(&package.builder.top_level_steps.get("check").?.step);
        tests.dependOn(&package.builder.top_level_steps.get("test").?.step);
    }
    const audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit.setCwd(b.path("."));
    check.dependOn(&audit.step);

    const config = b.addWriteFiles().add("smoke.lua", "return {listen={host='127.0.0.1',port=0}}");
    const smoke = b.addSystemCommand(&.{"/usr/bin/bash"});
    smoke.addFileArg(b.path("smoke.sh"));
    smoke.addArtifactArg(server_bin);
    smoke.addArtifactArg(host_bin);
    smoke.addFileArg(config);
    smoke.expectExitCode(0);
    tests.dependOn(&smoke.step);
    b.default_step = check;
}
