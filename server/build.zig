//! Owns the terminal lifecycle, bind configuration, and foreground server.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const args = .{ .target = target, .optimize = optimize };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const version = (std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = @embedFile("build.zig.zon"),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| {
        b.default_step.dependOn(&b.addFail(b.fmt("Cannot read package version: {t}", .{err})).step);
        return;
    }).version;
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    module.addImport("howl_pty", b.dependency("howl_pty", args).module("howl_pty"));
    module.addImport("howl_vt", b.dependency("howl_vt", args).module("howl_vt"));
    module.addImport("lua_mod", b.dependency("lua_mod", args).module("lua"));
    module.addImport("cli", b.dependency("cli_mod", args).module("cli"));
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    module.addOptions("build_options", options);

    const cli = b.addExecutable(.{ .name = "howl-session-server", .root_module = module });
    b.installArtifact(cli);
    const suite = b.addTest(.{ .name = "howl-session-server-tests", .root_module = module });
    const check = b.step("check", "Compile the server executable and tests");
    check.dependOn(&cli.step);
    check.dependOn(&suite.step);
    const tests = b.step("test", "Run the server suite and CLI smoke tests");
    tests.dependOn(&b.addRunArtifact(suite).step);
    const help = b.addRunArtifact(cli);
    help.addArg("--help");
    help.expectStdOutMatch("howl-session-server");
    tests.dependOn(&help.step);
    const version_check = b.addRunArtifact(cli);
    version_check.addArg("--version");
    version_check.expectStdOutEqual(b.fmt("howl-session-server {s}\n", .{version}));
    tests.dependOn(&version_check.step);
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
