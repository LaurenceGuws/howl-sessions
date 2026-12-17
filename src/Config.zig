//! Evaluates bounded startup Lua and returns native values, never a live VM.
const Config = @This();
const std = @import("std");

listen: std.Io.net.Ip4Address,

extern fn sessions_config_load(
    source: [*]const u8,
    length: usize,
    host: *[15]u8,
    host_length: *u8,
    port: *u16,
) c_int;

/// Validates one config before any listener exists. Port zero is permitted.
pub fn parse(source: []const u8) !Config {
    if (source.len == 0 or source.len > 64 * 1024) return error.InvalidConfigSize;
    var host: [15]u8 = undefined;
    var host_length: u8 = undefined;
    var port: u16 = undefined;
    if (sessions_config_load(source.ptr, source.len, &host, &host_length, &port) == 0)
        return error.ConfigRejected;
    return .{ .listen = try std.Io.net.Ip4Address.parse(host[0..host_length], port) };
}

test "Lua config admits a non-loopback bind as typed data without binding it" {
    const config = try parse(
        \\local port = 4700 + 12
        \\return { listen = { host = "0.0.0.0", port = port } }
    );
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, config.listen.bytes);
    try std.testing.expectEqual(@as(u16, 4712), config.listen.port);
}

test "Lua config refuses malformed endpoints, unknown fields, and access to host libraries" {
    try std.testing.expectError(error.InvalidCharacter, parse("return {listen={host='localhost',port=0}}"));
    for ([_][]const u8{
        "return {listen={host='0.0.0.0',port=65536}}",
        "return {listen={host='0.0.0.0',port='0'}}",
        "return {listen={host='0.0.0.0',port=0,extra=true}}",
        "return {listen={host='0.0.0.0',port=0},extra=true}",
        "return os.getenv('USER')",
        "\x1bLua",
    }) |source| try std.testing.expectError(error.ConfigRejected, parse(source));
}

test "Lua config bounds input, instructions, and heap" {
    const oversized: [64 * 1024 + 1]u8 = @splat(' ');
    try std.testing.expectError(error.InvalidConfigSize, parse(&oversized));
    try std.testing.expectError(error.ConfigRejected, parse("while true do end"));
    try std.testing.expectError(error.ConfigRejected, parse("local s='x'; for i=1,21 do s=s..s end; return s"));
}
