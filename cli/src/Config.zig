//! Bounded startup-only Lua route catalog owned by the Sessions CLI.
const std = @import("std");
const Lua = @import("lua_mod");
const Config = @import("hopward").route_config;

const source_limit = 64 * 1024;

/// Reads a regular config file without a blocking FIFO open.
pub fn read(io: std.Io, path: []const u8) !Config.Plan {
    const fd = try std.posix.openat(std.Io.Dir.cwd().handle, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NONBLOCK = true,
        .NOCTTY = true,
    }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > source_limit) return error.InvalidRouteConfig;
    var source: [source_limit + 1]u8 = undefined;
    const size = try file.readPositionalAll(io, &source, 0);
    if (size != stat.size) return error.InvalidRouteConfig;
    return parse(source[0..size]) catch return error.InvalidRouteConfig;
}

fn parse(source: []const u8) !Config.Plan {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const root = try vm.run(source);
    var sections = try root.table();
    defer sections.deinit();
    var draft: Config.Draft = .{};
    while (sections.next()) |section| {
        const key = section.key.string() orelse return error.InvalidRouteConfig;
        var named = try section.value.table();
        defer named.deinit();
        if (eq(key, "transports")) {
            while (named.next()) |item| {
                const transport = try draft.add_transport(0);
                try transport.name.set(item.key.string() orelse return error.InvalidRouteConfig);
                transport.has_name = true;
                var fields = try item.value.table();
                defer fields.deinit();
                while (fields.next()) |field| {
                    const field_name = field.key.string() orelse return error.InvalidRouteConfig;
                    const value = field.value.string() orelse return error.InvalidRouteConfig;
                    if (eq(field_name, "kind")) {
                        transport.kind = std.meta.stringToEnum(Config.TransportKind, value) orelse return error.InvalidRouteConfig;
                        transport.has_kind = true;
                    } else if (eq(field_name, "ssh_alias")) {
                        try transport.ssh_alias.set(value);
                        transport.has_ssh_alias = true;
                    } else return error.InvalidRouteConfig;
                }
            }
        } else if (eq(key, "routes")) {
            while (named.next()) |item| {
                const route = try draft.add_route(0);
                try route.name.set(item.key.string() orelse return error.InvalidRouteConfig);
                route.has_name = true;
                var fields = try item.value.table();
                defer fields.deinit();
                while (fields.next()) |field| {
                    const field_name = field.key.string() orelse return error.InvalidRouteConfig;
                    if (eq(field_name, "transport")) {
                        try route.transport.set(field.value.string() orelse return error.InvalidRouteConfig);
                        route.has_transport = true;
                    } else if (eq(field_name, "destination_host")) {
                        try route.destination_host.set(field.value.string() orelse return error.InvalidRouteConfig);
                        route.has_destination_host = true;
                    } else if (eq(field_name, "destination_port")) {
                        route.destination_port = std.math.cast(u16, field.value.integer() orelse return error.InvalidRouteConfig) orelse return error.InvalidRouteConfig;
                        route.has_destination_port = true;
                    } else return error.InvalidRouteConfig;
                }
            }
        } else return error.InvalidRouteConfig;
    }
    var diagnostic: Config.Diagnostic = .{};
    return draft.resolve(&diagnostic);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "Lua route drafts are copied and validated before any connect" {
    const plan = try parse(
        \\return {
        \\  transports = { local_tcp = { kind = "direct" } },
        \\  routes = { ["lab/session"] = {
        \\    transport = "local_tcp", destination_host = "127.0.0.1", destination_port = 4712,
        \\  } },
        \\}
    );
    const route = plan.find("lab/session").?;
    try std.testing.expectEqual(@as(u16, 4712), route.destination_port);
    try std.testing.expectEqualStrings("127.0.0.1", route.destination_host.slice());
    try std.testing.expectError(error.InvalidRouteConfig, parse("return { unrecognized = {} }"));
    try std.testing.expectError(error.ScriptRejected, parse("return os.getenv('HOME')"));
}
