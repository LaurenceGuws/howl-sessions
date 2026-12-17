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

    const server = b.addTest(.{
        .name = "session-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/Server.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
        }),
    });
    server.root_module.addImport("session_terminal", terminal);
    const lua_api = b.addTranslateC(.{
        .root_source_file = b.path("src/lua_api.h"),
        .target = target,
        .optimize = optimize,
    });
    lua_api.linkSystemLibrary("lua5.5", .{ .use_pkg_config = .force });
    const lua = b.createModule(.{
        .root_source_file = b.path("src/Lua.zig"),
        .target = target,
        .optimize = optimize,
    });
    lua.addImport("lua_api", lua_api.createModule());
    const lua_tests = b.addTest(.{ .name = "session-lua", .root_module = lua });
    server.root_module.addImport("lua_mod", lua);

    const cli = b.addExecutable(.{
        .name = "howl-session",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cli.root_module.addImport("cli", b.dependency("cli_mod", .{
        .target = target,
        .optimize = optimize,
    }).module("cli"));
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
    check.dependOn(&server.step);
    check.dependOn(&lua_tests.step);
    check.dependOn(&audit.step);
    check.dependOn(&cli.step);
    const tests = b.step("test", "Run the terminal integration tests");
    tests.dependOn(&b.addRunArtifact(integration).step);
    tests.dependOn(&b.addRunArtifact(server).step);
    tests.dependOn(&b.addRunArtifact(lua_tests).step);
    const cli_cases = .{
        .{ &.{}, "completion" },
        .{ &.{"--help"}, "completion" },
        .{ &.{"--version"}, manifest.version },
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
    b.default_step = check;
}
