//! Client server selection. Lua contains endpoints, not terminal state.
const std = @import("std");
const Lua = @import("lua_mod");
const Hopward = @import("hopward");
const Route = Hopward.route_config;
const Socket = @import("session_client").Socket;

const source_limit = 64 * 1024;
const max_servers = 32;

/// Typed local and SSH endpoints; no values borrow the Lua stack.
pub const Address = union(enum) {
    local: Socket.Endpoint,
    remote: struct { alias: Route.Name, host: Route.Host, port: u16 },
    remote_unix: struct { alias: Route.Name, path: Socket.Path },
};

/// No name selects the default private Unix socket. A name must exist in Lua.
pub fn select(init: std.process.Init, name: ?[]const u8, override: ?[]const u8) !Address {
    const server = name orelse {
        if (override != null) return error.ServerNameRequired;
        const path = Socket.localServerPath(init.environ_map.get("XDG_RUNTIME_DIR"), false) catch |err| switch (err) {
            error.FileNotFound => return error.LocalServerUnavailable,
            else => return err,
        };
        return .{ .local = .{ .unix = path } };
    };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = override orelse blk: {
        const xdg = init.environ_map.get("XDG_CONFIG_HOME") orelse "";
        if (xdg.len != 0) break :blk try std.fmt.bufPrint(&path_buf, "{s}/howl-sessions/config.lua", .{xdg});
        const home = init.environ_map.get("HOME") orelse return error.ServerConfigRequired;
        break :blk try std.fmt.bufPrint(&path_buf, "{s}/.config/howl-sessions/config.lua", .{home});
    };
    const fd = std.posix.openat(std.Io.Dir.cwd().handle, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NONBLOCK = true,
        .NOCTTY = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return error.ServerConfigMissing,
        else => return err,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(init.io);
    const stat = try file.stat(init.io);
    if (stat.kind != .file or stat.size > source_limit) return error.InvalidServerConfig;
    var source: [source_limit + 1]u8 = undefined;
    const size = try file.readPositionalAll(init.io, &source, 0);
    if (size != stat.size) return error.InvalidServerConfig;
    return (parse(source[0..size], server) catch return error.InvalidServerConfig) orelse return error.UnknownServer;
}

fn parse(source: []const u8, name: []const u8) !?Address {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const root = try vm.run(source);
    var sections = try root.table();
    defer sections.deinit();
    var selected: ?Address = null;
    var have_servers = false;
    while (sections.next()) |section| {
        const key = section.key.string() orelse return error.InvalidServerConfig;
        if (!std.mem.eql(u8, key, "servers")) return error.InvalidServerConfig;
        have_servers = true;
        var servers = try section.value.table();
        defer servers.deinit();
        var count: usize = 0;
        while (servers.next()) |entry| {
            count += 1;
            if (count > max_servers) return error.InvalidServerConfig;
            const key_name = entry.key.string() orelse return error.InvalidServerConfig;
            if (key_name.len == 0 or key_name.len > 64) return error.InvalidServerConfig;
            const address = try endpoint(entry.value.string() orelse return error.InvalidServerConfig);
            if (std.mem.eql(u8, key_name, name)) selected = address;
        }
    }
    if (!have_servers) return error.InvalidServerConfig;
    return selected;
}

fn endpoint(uri: []const u8) !Address {
    if (std.mem.startsWith(u8, uri, "unix://"))
        return .{ .local = .{ .unix = try Socket.Path.parse(uri["unix://".len..]) } };
    if (std.mem.startsWith(u8, uri, "tcp://")) {
        const target = try splitHostPort(uri["tcp://".len..]);
        const ip = try std.Io.net.Ip4Address.parse(target.host, target.port);
        if (ip.bytes[0] != 127) return error.InvalidServerUri;
        return .{ .local = .{ .tcp = ip } };
    }
    if (std.mem.startsWith(u8, uri, "ssh+unix://")) {
        const body = uri["ssh+unix://".len..];
        const slash = std.mem.indexOfScalar(u8, body, '/') orelse return error.InvalidServerUri;
        const alias = body[0..slash];
        const path = body[slash..];
        if (!Route.ssh_alias_valid(alias) or !Hopward.Connection.unixPathValid(path)) return error.InvalidServerUri;
        var address: Address = .{ .remote_unix = .{ .alias = .{}, .path = try Socket.Path.parse(path) } };
        try address.remote_unix.alias.set(alias);
        return address;
    }
    if (std.mem.startsWith(u8, uri, "ssh+tcp://")) {
        const body = uri["ssh+tcp://".len..];
        const slash = std.mem.indexOfScalar(u8, body, '/') orelse return error.InvalidServerUri;
        const alias = body[0..slash];
        const target = try splitHostPort(body[slash + 1 ..]);
        if (!Route.ssh_alias_valid(alias) or !Route.host_valid(target.host)) return error.InvalidServerUri;
        var address: Address = .{ .remote = .{ .alias = .{}, .host = .{}, .port = target.port } };
        try address.remote.alias.set(alias);
        try address.remote.host.set(target.host);
        return address;
    }
    return error.InvalidServerUri;
}

fn splitHostPort(target: []const u8) !struct { host: []const u8, port: u16 } {
    const colon = std.mem.indexOfScalar(u8, target, ':') orelse return error.InvalidServerUri;
    const port = std.fmt.parseUnsigned(u16, target[colon + 1 ..], 10) catch return error.InvalidServerUri;
    if (port == 0 or colon == 0) return error.InvalidServerUri;
    return .{ .host = target[0..colon], .port = port };
}

test "server URI selection owns its data and distinguishes a missing name" {
    const source = "return {servers={office='unix:///run/owner/office.sock', lab='ssh+tcp://brommer/127.0.0.1:4712'}}";
    const office = (try parse(source, "office")).?;
    try std.testing.expectEqualStrings("/run/owner/office.sock", office.local.unix.slice());
    const lab = (try parse(source, "lab")).?;
    try std.testing.expectEqualStrings("brommer", lab.remote.alias.slice());
    try std.testing.expectEqualStrings("127.0.0.1", lab.remote.host.slice());
    try std.testing.expectEqual(@as(u16, 4712), lab.remote.port);
    try std.testing.expect((try parse(source, "absent")) == null);
    try std.testing.expect((try parse("return {servers={}}", "absent")) == null);
    try std.testing.expectError(error.InvalidServerConfig, parse("return {routes={}}", "lab"));
    try std.testing.expectError(error.ScriptRejected, parse("return os.getenv('HOME')", "lab"));
    const remote = (try parse("return {servers={lab='ssh+unix://fixture/run/owner/socket'}}", "lab")).?;
    try std.testing.expectEqualStrings("fixture", remote.remote_unix.alias.slice());
    try std.testing.expectEqualStrings("/run/owner/socket", remote.remote_unix.path.slice());
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://fixture"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://-F/run/owner/socket"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://fixture/run/../socket"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://fixture/run/socket:123"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("tcp://192.0.2.1:4712"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+tcp://-oProxy/127.0.0.1:4712"));
}
