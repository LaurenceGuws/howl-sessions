//! Converts a startup Lua value into Sessions-owned native configuration.
const Config = @This();
const std = @import("std");
const Lua = @import("lua_mod");
const Socket = @import("session_socket");

listen: Socket.Endpoint,

/// Reads one bounded regular config file; never waits for a FIFO writer.
pub fn read(io: std.Io, path: []const u8) !Config {
    const cwd = std.Io.Dir.cwd();
    const fd = try std.posix.openat(cwd.handle, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NONBLOCK = true,
        .NOCTTY = true,
    }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.ConfigNotRegularFile;
    var source: [64 * 1024 + 1]u8 = undefined;
    if (stat.size >= source.len) return error.InvalidConfigSize;
    const length = try file.readPositionalAll(io, &source, 0);
    if (length != stat.size) return error.ConfigChanged;
    return parse(source[0..length]);
}

/// Validates one config before any listener exists. Port zero is permitted.
pub fn parse(source: []const u8) !Config {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const root = try vm.run(source);
    var entries = try root.table();
    defer entries.deinit();

    var listen: ?Socket.Endpoint = null;
    while (entries.next()) |entry| {
        const key = entry.key.string() orelse return error.ConfigRejected;
        if (!std.mem.eql(u8, key, "listen")) return error.ConfigRejected;
        listen = try parseListen(entry.value);
    }
    return .{ .listen = listen orelse return error.ConfigRejected };
}

fn parseListen(value: Lua.Value) !Socket.Endpoint {
    var entries = try value.table();
    defer entries.deinit();
    var host: ?[]const u8 = null;
    var port: ?u16 = null;
    var socket: ?Socket.Path = null;
    while (entries.next()) |entry| {
        const key = entry.key.string() orelse return error.ConfigRejected;
        if (std.mem.eql(u8, key, "host")) {
            const text = entry.value.string() orelse return error.ConfigRejected;
            if (text.len == 0 or text.len > 15) return error.ConfigRejected;
            host = text;
        } else if (std.mem.eql(u8, key, "port")) {
            const number = entry.value.integer() orelse return error.ConfigRejected;
            port = std.math.cast(u16, number) orelse return error.ConfigRejected;
        } else if (std.mem.eql(u8, key, "socket")) {
            socket = try Socket.Path.parse(entry.value.string() orelse return error.ConfigRejected);
        } else return error.ConfigRejected;
    }
    if (socket) |path| {
        if (host != null or port != null) return error.ConfigRejected;
        return .{ .unix = path };
    }
    return .{ .tcp = try std.Io.net.Ip4Address.parse(host orelse return error.ConfigRejected, port orelse return error.ConfigRejected) };
}

test "Lua config admits a non-loopback bind as typed data without binding it" {
    const config = try parse(
        \\local port = 4700 + 12
        \\return { listen = { host = "0.0.0.0", port = port } }
    );
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, config.listen.tcp.bytes);
    try std.testing.expectEqual(@as(u16, 4712), config.listen.tcp.port);
}

test "Lua config refuses malformed endpoints, unknown fields, and access to host libraries" {
    try std.testing.expectError(error.InvalidCharacter, parse("return {listen={host='localhost',port=0}}"));
    for ([_][]const u8{
        "return {listen={host='0.0.0.0',port=65536}}",
        "return {listen={host='0.0.0.0',port='0'}}",
        "return {listen={host='0.0.0.0',port=0,extra=true}}",
        "return {listen={host='0.0.0.0',port=0},extra=true}",
        "return {listen={host='0.0.0.0',port=0},[1]=true}",
    }) |source| try std.testing.expectError(error.ConfigRejected, parse(source));
    for ([_][]const u8{
        "return os.getenv('USER')",
        "return debug.sethook()",
        "\x1bLua",
    }) |source| try std.testing.expectError(error.ScriptRejected, parse(source));
}

test "Lua Unix listener owns its pathname and cannot also declare TCP" {
    const config = try parse("return {listen={socket='/run/user/1000/private/example.sock'}}");
    try std.testing.expectEqualStrings("/run/user/1000/private/example.sock", config.listen.unix.slice());
    try std.testing.expectError(error.ConfigRejected, parse("return {listen={socket='/run/user/1000/private/example.sock',host='127.0.0.1',port=0}}"));
    try std.testing.expectError(error.InvalidSocketPath, parse("return {listen={socket='relative.sock'}}"));
}
