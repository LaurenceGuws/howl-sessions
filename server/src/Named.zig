//! Same-account local names are the private Unix socket names, not process IDs.
const std = @import("std");
const linux = std.os.linux;
const Socket = @import("Socket.zig");
const subdir = "howl-sessions";
const suffix = ".sock";

/// A bounded pathname component. It never contains a separator.
pub const Name = struct {
    bytes: [32]u8 = undefined,
    len: u8,

    /// Accepts an alphanumeric first byte and then ASCII alphanumerics, hyphens or underscores.
    pub fn parse(value: []const u8) !Name {
        if (value.len == 0 or value.len > 32 or !std.ascii.isAlphanumeric(value[0])) return error.InvalidSessionName;
        for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidSessionName;
        var result: Name = .{ .len = @intCast(value.len) };
        @memcpy(result.bytes[0..value.len], value);
        return result;
    }

    /// Gets a valid session name from a Unix directory entry.
    pub fn fromSocket(value: []const u8) !Name {
        if (!std.mem.endsWith(u8, value, suffix)) return error.InvalidSessionName;
        return parse(value[0 .. value.len - suffix.len]);
    }

    /// Returns the validated name.
    pub fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// An owner-private directory beneath the local OS runtime directory.
pub const Directory = struct {
    dir: std.Io.Dir,
    path: Socket.Path,

    /// Opens or creates the private named-session directory without following its final component.
    pub fn open(runtime: ?[]const u8, create: bool) !Directory {
        const root = try Socket.Path.parse(runtime orelse return error.RuntimeDirectoryRequired);
        const parent = try Socket.openPrivateDirectory(linux.AT.FDCWD, root.slice());
        defer Socket.close(parent);
        if (create) {
            switch (linux.errno(linux.mkdirat(parent, subdir, 0o700))) {
                .SUCCESS, .EXIST => {},
                else => return error.SessionDirectoryCreateFailed,
            }
        }
        var bytes: [107]u8 = undefined;
        const path = try Socket.Path.parse(std.fmt.bufPrint(&bytes, "{s}/{s}", .{ root.slice(), subdir }) catch return error.InvalidSocketPath);
        return .{ .dir = .{ .handle = try Socket.openPrivateDirectory(parent, subdir) }, .path = path };
    }

    /// Releases the directory descriptor.
    pub fn close(self: Directory) void {
        Socket.close(self.dir.handle);
    }

    /// Resolves the name to a single private Unix endpoint.
    pub fn endpoint(self: *const Directory, name: Name) !Socket.Path {
        var bytes: [107]u8 = undefined;
        return Socket.Path.parse(std.fmt.bufPrint(&bytes, "{s}/{s}{s}", .{ self.path.slice(), name.slice(), suffix }) catch return error.InvalidSocketPath);
    }
};

test "local names cannot escape or alias their socket namespace" {
    for ([_][]const u8{ "", ".", "..", "../peer", "x/y", "_start", "x.sock", "x\n", "abcdefghijklmnopqrstuvwxyz0123456" }) |value|
        try std.testing.expectError(error.InvalidSessionName, Name.parse(value));
    const name = try Name.fromSocket("Test-2_ok.sock");
    try std.testing.expectEqualStrings("Test-2_ok", name.slice());
}
