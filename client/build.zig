//! Shared client transport, wire codec and attach operations.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const modules = .{
        b.addModule("wire", .{ .root_source_file = b.path("src/Wire.zig"), .target = target, .optimize = optimize }),
        b.addModule("socket", .{ .root_source_file = b.path("src/Socket.zig"), .target = target, .optimize = optimize }),
        b.addModule("client", .{ .root_source_file = b.path("src/Client.zig"), .target = target, .optimize = optimize }),
    };
    modules[2].addImport("session_wire", modules[0]);
    modules[2].addImport("session_socket", modules[1]);
    const check = b.step("check", "Compile the client modules and local tests");
    const tests = b.step("test", "Run the codec and socket tests");
    inline for (modules) |module| {
        const suite = b.addTest(.{ .root_module = module });
        check.dependOn(&suite.step);
        tests.dependOn(&b.addRunArtifact(suite).step);
    }
    b.default_step = check;
}
