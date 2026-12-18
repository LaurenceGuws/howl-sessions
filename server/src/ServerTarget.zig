//! Client-side server catalog and caller-owned connections.
const std = @import("std");
const Lua = @import("lua_mod");
const Hopward = @import("hopward");
const Route = Hopward.route_config;
const Client = @import("session_client");
const Socket = Client.Socket;

const source_limit = 64 * 1024;
const max_servers = 32;

/// Typed local and SSH endpoints; no values borrow the Lua stack.
pub const Address = union(enum) {
    local: Socket.Endpoint,
    remote: struct { alias: Route.Name, host: Route.Host, port: u16 },
    remote_unix: struct { alias: Route.Name, path: Socket.Path },
};

/// A configured label copied out of Lua with its typed address.
pub const Entry = struct {
    name_storage: [64]u8 = undefined,
    name_len: usize,
    address: Address,

    /// Returns the display label, not a session or terminal selector.
    pub fn name(self: *const Entry) []const u8 {
        return self.name_storage[0..self.name_len];
    }
};

/// A bounded, sorted catalog owned by one caller.
pub const Catalog = struct {
    items: [max_servers]Entry = undefined,
    len: usize = 0,

    /// Lists entries in label order, independent of Lua table iteration.
    pub fn entries(self: *const Catalog) []const Entry {
        return self.items[0..self.len];
    }

    fn lessThan(_: void, left: Entry, right: Entry) bool {
        return std.mem.lessThan(u8, left.name(), right.name());
    }
};

/// Resolve the default private Unix listener only when the caller selects it.
pub fn localAddress(init: std.process.Init) !Address {
    const path = Socket.localServerPath(init.environ_map.get("XDG_RUNTIME_DIR"), false) catch |err| switch (err) {
        error.FileNotFound => return error.LocalServerUnavailable,
        else => return err,
    };
    return .{ .local = .{ .unix = path } };
}

/// No name selects the default listener. An explicit name must exist in Lua.
pub fn select(init: std.process.Init, name: ?[]const u8, override: ?[]const u8) !Address {
    const server = name orelse {
        if (override != null) return error.ServerNameRequired;
        return localAddress(init);
    };
    const catalog = try load(init, override);
    return lookup(&catalog, server) orelse error.UnknownServer;
}

fn lookup(catalog: *const Catalog, name: []const u8) ?Address {
    for (catalog.entries()) |*entry| {
        if (std.mem.eql(u8, entry.name(), name)) return entry.address;
    }
    return null;
}

/// Loads the shared Lua catalog without opening any server connection.
pub fn load(init: std.process.Init, override: ?[]const u8) !Catalog {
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
    return parse(source[0..size]) catch return error.InvalidServerConfig;
}

fn parse(source: []const u8) !Catalog {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const root = try vm.run(source);
    var sections = try root.table();
    defer sections.deinit();
    var catalog: Catalog = .{};
    var have_servers = false;
    while (sections.next()) |section| {
        const key = section.key.string() orelse return error.InvalidServerConfig;
        if (!std.mem.eql(u8, key, "servers")) return error.InvalidServerConfig;
        have_servers = true;
        var servers = try section.value.table();
        defer servers.deinit();
        while (servers.next()) |entry| {
            if (catalog.len == max_servers) return error.InvalidServerConfig;
            const key_name = entry.key.string() orelse return error.InvalidServerConfig;
            if (key_name.len == 0 or key_name.len > 64) return error.InvalidServerConfig;
            const item = &catalog.items[catalog.len];
            item.name_len = key_name.len;
            @memcpy(item.name_storage[0..key_name.len], key_name);
            item.address = try endpoint(entry.value.string() orelse return error.InvalidServerConfig);
            catalog.len += 1;
        }
    }
    if (!have_servers) return error.InvalidServerConfig;
    std.mem.sort(Entry, catalog.items[0..catalog.len], {}, Catalog.lessThan);
    return catalog;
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

/// Owns either a local socket or one Hopward stream; callers borrow its fd.
pub const Connection = union(enum) {
    local: std.os.linux.fd_t,
    ssh: Hopward.Connection,

    /// Opens one endpoint without a resident, relay or automatic retry.
    pub fn open(init: std.process.Init, address: Address, ssh_config: ?[]const u8, deadline: Socket.Deadline) !Connection {
        switch (address) {
            .local => |target| {
                if (ssh_config != null) return error.SshServerRequired;
                return .{ .local = try Client.connect(target, deadline) };
            },
            .remote_unix => |remote| return .{ .ssh = try Hopward.Connection.openUnix(init.io, remote.alias.slice(), remote.path.slice(), ssh_config) },
            .remote => |remote| {
                var draft: Route.Draft = .{};
                const transport = try draft.add_transport(0);
                try transport.name.set("ssh");
                transport.has_name = true;
                transport.kind = .ssh;
                transport.has_kind = true;
                transport.ssh_alias = remote.alias;
                transport.has_ssh_alias = true;
                const route = try draft.add_route(0);
                try route.name.set("server");
                route.has_name = true;
                try route.transport.set("ssh");
                route.has_transport = true;
                route.destination_host = remote.host;
                route.has_destination_host = true;
                route.destination_port = remote.port;
                route.has_destination_port = true;
                var diagnostic: Route.Diagnostic = .{};
                const plan = try draft.resolve(&diagnostic);
                return .{ .ssh = try Hopward.Connection.open(init.io, &plan, "server", ssh_config) };
            },
        }
    }

    /// The caller may use this descriptor only until close.
    pub fn fd(self: *const Connection) std.os.linux.fd_t {
        return switch (self.*) {
            .local => |value| value,
            .ssh => |*connection| connection.descriptor(),
        };
    }

    /// Close the stream and any SSH child this caller started.
    pub fn close(self: *Connection, io: std.Io) void {
        switch (self.*) {
            .local => |value| Socket.close(value),
            .ssh => |*connection| connection.close(io),
        }
    }
};

test "server URI selection owns its data and distinguishes a missing name" {
    const source = "return {servers={office='unix:///run/owner/office.sock', lab='ssh+tcp://brommer/127.0.0.1:4712'}}";
    const catalog = try parse(source);
    try std.testing.expectEqualStrings("lab", catalog.entries()[0].name());
    try std.testing.expectEqualStrings("office", catalog.entries()[1].name());
    const office = lookup(&catalog, "office").?;
    try std.testing.expectEqualStrings("/run/owner/office.sock", office.local.unix.slice());
    const lab = lookup(&catalog, "lab").?;
    try std.testing.expectEqualStrings("brommer", lab.remote.alias.slice());
    try std.testing.expectEqualStrings("127.0.0.1", lab.remote.host.slice());
    try std.testing.expectEqual(@as(u16, 4712), lab.remote.port);
    try std.testing.expect(lookup(&catalog, "absent") == null);
    try std.testing.expectEqual(@as(usize, 0), (try parse("return {servers={}}")).len);
    try std.testing.expectError(error.InvalidServerConfig, parse("return {routes={}}"));
    try std.testing.expectError(error.ScriptRejected, parse("return os.getenv('HOME')"));
    const other = try parse("return {servers={lab='ssh+unix://fixture/run/owner/socket'}}");
    const remote = lookup(&other, "lab").?;
    try std.testing.expectEqualStrings("fixture", remote.remote_unix.alias.slice());
    try std.testing.expectEqualStrings("/run/owner/socket", remote.remote_unix.path.slice());
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://fixture"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://-F/run/owner/socket"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://fixture/run/../socket"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+unix://fixture/run/socket:123"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("tcp://192.0.2.1:4712"));
    try std.testing.expectError(error.InvalidServerUri, endpoint("ssh+tcp://-oProxy/127.0.0.1:4712"));
}
