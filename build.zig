const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const terminal = b.createModule(.{
        .root_source_file = b.path("src/Terminal.zig"),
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

    const loopback = b.addTest(.{
        .name = "session-loopback",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/Loopback.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
        }),
    });
    loopback.root_module.addImport("session_terminal", terminal);

    const audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit.setCwd(b.path("."));
    const check = b.step("check", "Compile the terminal tests and audit owned Zig");
    check.dependOn(&integration.step);
    check.dependOn(&loopback.step);
    check.dependOn(&audit.step);
    const tests = b.step("test", "Run the terminal integration tests");
    tests.dependOn(&b.addRunArtifact(integration).step);
    tests.dependOn(&b.addRunArtifact(loopback).step);
    b.default_step = check;
}
