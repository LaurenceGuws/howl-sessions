//! Builds the command-line frontend against the Sessions client module.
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
    // Compile the server-owned client source without resolving the server package.
    const client = b.createModule(.{
        .root_source_file = b.path("../server/src/Client.zig"),
        .target = target,
        .optimize = optimize,
    });
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    module.addImport("session_client", client);
    module.addImport("hopward", b.dependency("hopward", args).module("hopward"));
    module.addImport("lua_mod", b.dependency("lua_mod", args).module("lua"));
    module.addImport("cli", b.dependency("cli_mod", args).module("cli"));
    const cli = b.addExecutable(.{ .name = "howl-session", .root_module = module });
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    cli.root_module.addOptions("build_options", options);
    b.installArtifact(cli);
    const check = b.step("check", "Compile the standalone CLI");
    check.dependOn(&cli.step);
    const tests = b.step("test", "Run the standalone CLI smoke checks");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    const version_check = b.addRunArtifact(cli);
    version_check.addArg("--version");
    version_check.expectStdOutEqual(b.fmt("howl-session {s}\n", .{version}));
    tests.dependOn(&version_check.step);
    const cli_cases = .{
        .{ &.{}, "completion" },
        .{ &.{"--help"}, "completion" },
        .{ &.{ "attach", "--help" }, "--remote" },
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
    const missing_route_config = b.addRunArtifact(cli);
    missing_route_config.addArgs(&.{ "attach", "lab/session", "--remote" });
    missing_route_config.expectExitCode(2);
    missing_route_config.expectStdErrMatch("--config");
    tests.dependOn(&missing_route_config.step);
    const remote_required = b.addRunArtifact(cli);
    remote_required.addArgs(&.{ "attach", "work", "--config", "unused.lua" });
    remote_required.expectExitCode(2);
    remote_required.expectStdErrMatch("--remote");
    tests.dependOn(&remote_required.step);
    const conflicting_transport = b.addRunArtifact(cli);
    conflicting_transport.addArgs(&.{ "attach", "work", "--remote", "--config", "unused.lua", "--socket" });
    conflicting_transport.expectExitCode(2);
    conflicting_transport.expectStdErrMatch("--socket");
    tests.dependOn(&conflicting_transport.step);
    const rejected_serve = b.addRunArtifact(cli);
    rejected_serve.addArg("serve");
    rejected_serve.expectExitCode(2);
    rejected_serve.expectStdErrMatch("unknown command");
    tests.dependOn(&rejected_serve.step);
}
