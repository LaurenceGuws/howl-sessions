//! Private local session inventory and graceful shutdown. No shared daemon.
const std = @import("std");
const Client = @import("session_client");
const Named = Client.Named;

/// Resolves a local name under the owner-private runtime directory.
pub fn path(init: std.process.Init, value: []const u8) !Client.Socket.Path {
    const name = try Named.Name.parse(value);
    const directory = try Named.Directory.open(init.environ_map.get("XDG_RUNTIME_DIR"), false);
    defer directory.close();
    return directory.endpoint(name);
}

/// Lists bounded socket candidates in name order, probing without attaching.
pub fn list(init: std.process.Init, out: *std.Io.Writer) !void {
    const directory = Named.Directory.open(init.environ_map.get("XDG_RUNTIME_DIR"), false) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer directory.close();
    var names: [64]Named.Name = undefined;
    var count: usize = 0;
    var entries = directory.dir.iterate();
    var scanned: usize = 0;
    while (try entries.next(init.io)) |entry| {
        scanned += 1;
        if (scanned > 256) return error.SessionDirectoryLimit;
        if (entry.kind != .unix_domain_socket) continue;
        const name = Named.Name.fromSocket(entry.name) catch continue;
        if (count == names.len) return error.SessionDirectoryLimit;
        names[count] = name;
        count += 1;
    }
    std.mem.sortUnstable(Named.Name, names[0..count], {}, less);
    for (names[0..count]) |name| {
        const socket = try directory.endpoint(name);
        const running = if (Client.manage(socket, false, try Client.Socket.Deadline.start(80))) |_| true else |_| false;
        try out.print("{s}\t{s}\n", .{ name.slice(), if (running) "running" else "unavailable" });
    }
}

/// Requests and acknowledges shutdown without cancelling another attachment.
pub fn stop(init: std.process.Init, value: []const u8, out: *std.Io.Writer) !void {
    try Client.manage(try path(init, value), true, try Client.Socket.Deadline.start(3000));
    try out.print("{s}: stop accepted\n", .{value});
}

fn less(_: void, a: Named.Name, b: Named.Name) bool {
    return std.mem.lessThan(u8, a.slice(), b.slice());
}
