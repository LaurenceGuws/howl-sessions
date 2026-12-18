//! Builds the independent Linux terminal host against the Sessions client.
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
    const client = b.createModule(.{
        .root_source_file = b.path("../server/src/Client.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("session_client", client);
    const server_target = b.createModule(.{
        .root_source_file = b.path("../server/src/ServerTarget.zig"),
        .target = target,
        .optimize = optimize,
    });
    server_target.addImport("session_client", client);
    server_target.addImport("hopward", b.dependency("hopward", args).module("hopward"));
    server_target.addImport("lua_mod", b.dependency("lua_mod", args).module("lua"));
    module.addImport("server_target", server_target);
    module.addImport("cli", b.dependency("cli_mod", args).module("cli"));
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    module.addOptions("build_options", options);
    const executable = b.addExecutable(.{ .name = "hs-tui", .root_module = module });
    b.installArtifact(executable);
    b.step("check", "Compile the standalone terminal host").dependOn(&executable.step);
    const tests = b.step("test", "Run the terminal host unit and help tests");
    const unit = b.addTest(.{ .root_module = module });
    tests.dependOn(&b.addRunArtifact(unit).step);
    const help = b.addRunArtifact(executable);
    help.addArg("--help");
    help.expectStdOutMatch("Choose and drive");
    tests.dependOn(&help.step);
}
