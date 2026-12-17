//! Nonblocking Linux stream sockets and monotonic deadlines.
const std = @import("std");
const linux = std.os.linux;

/// One direct stream destination; Unix mode never falls back to TCP.
pub const Endpoint = union(enum) {
    tcp: std.Io.net.Ip4Address,
    unix: Path,
};

/// A copy-owned pathname, never an abstract socket or a relative path.
pub const Path = struct {
    text: [107:0]u8 = @splat(0),
    len: u8,

    /// Copies and validates a pathname before config storage goes away.
    pub fn parse(text: []const u8) !Path {
        if (text.len < 2 or text.len > 107 or text[0] != '/') return error.InvalidSocketPath;
        var parts = std.mem.splitScalar(u8, text[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidSocketPath;
            for (part) |byte| if (byte < 32 or byte >= 127 or byte == ':') return error.InvalidSocketPath;
        }
        var result: Path = .{ .len = @intCast(text.len) };
        @memcpy(result.text[0..text.len], text);
        return result;
    }

    /// Returns the pathname exactly as supplied and validated.
    pub fn slice(self: *const Path) []const u8 {
        return self.text[0..self.len];
    }

    fn name(self: *const Path) [:0]const u8 {
        const basename = std.fs.path.basename(self.slice());
        return self.text[(self.len - basename.len)..self.len :0];
    }

    fn openParent(self: *const Path) !linux.fd_t {
        const parent = std.fs.path.dirname(self.slice()) orelse return error.InvalidSocketPath;
        return openPrivateDirectory(linux.AT.FDCWD, parent);
    }
};

/// Opens an owner-private directory without following its final component.
fn openPrivateDirectory(parent: linux.fd_t, name: []const u8) !linux.fd_t {
    const fd = try std.posix.openat(parent, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    errdefer close(fd);
    const info = try stat(fd, "", linux.AT.EMPTY_PATH);
    if (info.uid != linux.geteuid() or info.mode & 0o077 != 0) return error.SocketDirectoryNotPrivate;
    return fd;
}

fn stat(dir: linux.fd_t, name: [:0]const u8, flags: u32) !linux.Statx {
    var info: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir, name, flags, .{ .TYPE = true, .MODE = true, .UID = true, .INO = true }, &info)) != .SUCCESS)
        return error.SocketStatFailed;
    if (!info.mask.TYPE or !info.mask.MODE or !info.mask.UID or !info.mask.INO) return error.SocketStatIncomplete;
    return info;
}

fn unixAddress(dir: linux.fd_t, path: *const Path) !linux.sockaddr.un {
    // Keep resolution anchored to the exact parent we checked above.
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    const name = std.fmt.bufPrint(address.path[0..107], "/proc/self/fd/{d}/{s}", .{ dir, path.name() }) catch
        return error.InvalidSocketPath;
    address.path[name.len] = 0;
    return address;
}

fn newStream(family: u32) !linux.fd_t {
    const opened = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.SocketFailed;
    return @intCast(opened);
}

fn ipAddress(endpoint: std.Io.net.Ip4Address) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, endpoint.port), .addr = @bitCast(endpoint.bytes) };
}

/// Starts a connection without blocking. Poll before attempting I/O.
pub fn connect(endpoint: Endpoint) !linux.fd_t {
    const fd = try newStream(switch (endpoint) {
        .tcp => linux.AF.INET,
        .unix => linux.AF.UNIX,
    });
    errdefer close(fd);
    const result = switch (endpoint) {
        .tcp => |ip| ip_connect: {
            const address = ipAddress(ip);
            break :ip_connect linux.connect(fd, &address, @sizeOf(linux.sockaddr.in));
        },
        .unix => |path| unix_connect: {
            const dir = try path.openParent();
            defer close(dir);
            const address = try unixAddress(dir, &path);
            break :unix_connect linux.connect(fd, &address, @sizeOf(linux.sockaddr.un));
        },
    };
    switch (linux.errno(result)) {
        .SUCCESS, .INPROGRESS, .INTR => {},
        else => return error.ConnectFailed,
    }
    return fd;
}

/// Checks the kernel-reported effective UID on a connected Unix stream.
pub fn sameAccount(fd: linux.fd_t) bool {
    const Cred = extern struct { pid: linux.pid_t, uid: linux.uid_t, gid: linux.gid_t };
    var cred: Cred = undefined;
    var length: linux.socklen_t = @sizeOf(Cred);
    return linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&cred), &length)) == .SUCCESS and
        length == @sizeOf(Cred) and cred.uid == linux.geteuid();
}

const UnixOwner = struct {
    dir: linux.fd_t,
    inode: u64,
    path: Path,

    fn deinit(self: *const UnixOwner) void {
        defer close(self.dir);
        self.unlink();
    }

    fn unlink(self: *const UnixOwner) void {
        const current = stat(self.dir, self.path.name(), linux.AT.SYMLINK_NOFOLLOW) catch return;
        if (current.ino != self.inode or current.uid != linux.geteuid() or !linux.S.ISSOCK(current.mode)) return;
        if (linux.errno(linux.unlinkat(self.dir, self.path.name(), 0)) != .SUCCESS) std.log.warn("could not unlink Sessions socket", .{});
    }
};

/// Owns one listening stream and, for Unix, its exact filesystem node.
pub const Listener = struct {
    fd: linux.fd_t,
    endpoint: Endpoint,
    owner: ?UnixOwner = null,

    /// Opens one listener without adopting an existing Unix pathname.
    pub fn open(endpoint: Endpoint, backlog: u32) !Listener {
        const fd = try newStream(switch (endpoint) {
            .tcp => linux.AF.INET,
            .unix => linux.AF.UNIX,
        });
        errdefer close(fd);
        var listener: Listener = .{ .fd = fd, .endpoint = endpoint };
        switch (endpoint) {
            .tcp => |ip| {
                var address = ipAddress(ip);
                // zig-audit: acknowledge ptr_cast
                // reason: the generic sockaddr pointer carries an exact Linux IPv4 address and its length.
                const generic: *linux.sockaddr = @ptrCast(&address);
                if (linux.errno(linux.bind(fd, generic, @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.BindFailed;
                var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
                if (linux.errno(linux.getsockname(fd, generic, &len)) != .SUCCESS or len != @sizeOf(linux.sockaddr.in))
                    return error.AddressFailed;
                listener.endpoint = .{ .tcp = .{ .bytes = @bitCast(address.addr), .port = std.mem.bigToNative(u16, address.port) } };
            },
            .unix => |path| {
                const dir = try path.openParent();
                errdefer close(dir);
                const address = try unixAddress(dir, &path);
                // zig-audit: acknowledge ptr_cast
                // reason: Linux bind takes a generic sockaddr; this address has the exact Unix layout and size.
                const generic: *const linux.sockaddr = @ptrCast(&address);
                switch (linux.errno(linux.bind(fd, generic, @sizeOf(linux.sockaddr.un)))) {
                    .SUCCESS => {},
                    .ADDRINUSE => return error.SocketPathOccupied,
                    else => return error.BindFailed,
                }
                const bound = try stat(dir, path.name(), linux.AT.SYMLINK_NOFOLLOW);
                if (bound.uid != linux.geteuid() or !linux.S.ISSOCK(bound.mode)) return error.InvalidBoundSocket;
                const owner: UnixOwner = .{ .dir = dir, .inode = bound.ino, .path = path };
                errdefer owner.unlink();
                if (linux.errno(linux.fchmodat2(dir, path.name(), 0o600, linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS)
                    return error.SocketModeFailed;
                listener.owner = owner;
            },
        }
        errdefer if (listener.owner) |*owner| owner.deinit();
        if (linux.errno(linux.listen(fd, backlog)) != .SUCCESS) return error.ListenFailed;
        return listener;
    }

    /// Closes the listener and unlinks only its own Unix node.
    pub fn deinit(self: *Listener) void {
        close(self.fd);
        if (self.owner) |*owner| owner.deinit();
        self.* = undefined;
    }
};

const session_subdir = "howl-sessions";
const session_suffix = ".sock";

/// A bounded pathname component. It never contains a separator.
pub const SessionName = struct {
    bytes: [32]u8 = undefined,
    len: u8,

    /// Accepts an alphanumeric first byte and then ASCII alphanumerics, hyphens or underscores.
    pub fn parse(value: []const u8) !SessionName {
        if (value.len == 0 or value.len > 32 or !std.ascii.isAlphanumeric(value[0])) return error.InvalidSessionName;
        for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidSessionName;
        var result: SessionName = .{ .len = @intCast(value.len) };
        @memcpy(result.bytes[0..value.len], value);
        return result;
    }

    /// Returns the validated name.
    pub fn slice(self: *const SessionName) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// An owner-private directory beneath the local OS runtime directory.
pub const SessionDirectory = struct {
    dir: std.Io.Dir,
    path: Path,

    /// Opens or creates the private named-session directory without following its final component.
    pub fn open(runtime: ?[]const u8, create: bool) !SessionDirectory {
        const root = try Path.parse(runtime orelse return error.RuntimeDirectoryRequired);
        const parent = try openPrivateDirectory(linux.AT.FDCWD, root.slice());
        defer close(parent);
        if (create) {
            switch (linux.errno(linux.mkdirat(parent, session_subdir, 0o700))) {
                .SUCCESS, .EXIST => {},
                else => return error.SessionDirectoryCreateFailed,
            }
        }
        var bytes: [107]u8 = undefined;
        const path = try Path.parse(std.fmt.bufPrint(&bytes, "{s}/{s}", .{ root.slice(), session_subdir }) catch return error.InvalidSocketPath);
        return .{ .dir = .{ .handle = try openPrivateDirectory(parent, session_subdir) }, .path = path };
    }

    /// Releases the directory descriptor.
    pub fn deinit(self: SessionDirectory) void {
        close(self.dir.handle);
    }

    /// Resolves the name to a single private Unix endpoint.
    pub fn endpoint(self: *const SessionDirectory, name: SessionName) !Path {
        var bytes: [107]u8 = undefined;
        return Path.parse(std.fmt.bufPrint(&bytes, "{s}/{s}{s}", .{ self.path.slice(), name.slice(), session_suffix }) catch return error.InvalidSocketPath);
    }
};

/// Resolves a local session without creating its directory.
pub fn localSessionPath(runtime: ?[]const u8, value: []const u8) !Path {
    const name = try SessionName.parse(value);
    const directory = try SessionDirectory.open(runtime, false);
    defer directory.deinit();
    return directory.endpoint(name);
}

/// The default server socket is distinct from all named development sockets.
pub fn localServerPath(runtime: ?[]const u8, create: bool) !Path {
    const directory = try SessionDirectory.open(runtime, create);
    defer directory.deinit();
    var bytes: [107]u8 = undefined;
    return Path.parse(std.fmt.bufPrint(&bytes, "{s}/.server.sock", .{directory.path.slice()}) catch return error.InvalidSocketPath);
}

/// Releases a socket descriptor.
pub fn close(fd: linux.fd_t) void {
    const result = linux.close(fd);
    std.debug.assert(linux.errno(result) == .SUCCESS);
}

/// Absolute monotonic deadline. Interrupted syscalls never extend it.
pub const Deadline = struct {
    ns: u64,

    /// Starts a deadline relative to the current monotonic clock.
    pub fn start(timeout_ms: u32) !Deadline {
        return .{ .ns = try now() + @as(u64, timeout_ms) * std.time.ns_per_ms };
    }

    /// Milliseconds suitable for poll, rounding up positive fractions.
    pub fn remaining(self: Deadline) !i32 {
        const ns = self.ns -| try now();
        const rounded = (ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(std.math.maxInt(i32), rounded));
    }

    fn now() !u64 {
        var time: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.MONOTONIC, &time)) != .SUCCESS) return error.ClockFailed;
        return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
    }
};

test "private socket checks its parent, refuses collisions, and keeps replacements" {
    const io = std.testing.io;
    var box = std.testing.tmpDir(.{});
    defer box.cleanup();
    try box.dir.createDir(io, "private", .fromMode(0o700));
    try box.dir.createDir(io, "public", .fromMode(0o755));
    const private = try box.dir.openDir(io, "private", .{});
    defer private.close(io);
    const public = try box.dir.openDir(io, "public", .{ .iterate = true });
    defer public.close(io);
    try public.setPermissions(io, .fromMode(0o755));
    var buffer: [100]u8 = undefined;
    const public_path = try Path.parse(try std.fmt.bufPrint(&buffer, "/proc/self/fd/{d}/public/example.sock", .{box.dir.handle}));
    try std.testing.expectError(error.SocketDirectoryNotPrivate, Listener.open(.{ .unix = public_path }, 1));
    const path = try Path.parse(try std.fmt.bufPrint(&buffer, "/proc/self/fd/{d}/private/example.sock", .{box.dir.handle}));
    const endpoint: Endpoint = .{ .unix = path };

    {
        var listener = try Listener.open(endpoint, 1);
        defer listener.deinit();
        const info = try stat(private.handle, "example.sock", linux.AT.SYMLINK_NOFOLLOW);
        try std.testing.expectEqual(@as(u16, 0o600), info.mode & 0o777);
        try std.testing.expectError(error.SocketPathOccupied, Listener.open(endpoint, 1));
        const fd = try connect(endpoint);
        defer close(fd);
        try std.testing.expect(sameAccount(fd));
    }
    try std.testing.expectError(error.FileNotFound, private.statFile(io, "example.sock", .{}));

    {
        var listener = try Listener.open(endpoint, 1);
        defer listener.deinit();
        try private.deleteFile(io, "example.sock");
        const replacement = try private.createFile(io, "example.sock", .{ .exclusive = true });
        replacement.close(io);
    }
    try std.testing.expectEqual(std.Io.File.Kind.file, (try private.statFile(io, "example.sock", .{})).kind);
    try std.testing.expectError(error.SocketPathOccupied, Listener.open(endpoint, 1));
}

test "local names cannot escape or alias their socket namespace" {
    for ([_][]const u8{ "", ".", "..", "../peer", "x/y", "_start", "x.sock", "x\n", "abcdefghijklmnopqrstuvwxyz0123456" }) |value|
        try std.testing.expectError(error.InvalidSessionName, SessionName.parse(value));
    const name = try SessionName.parse("Test-2_ok");
    try std.testing.expectEqualStrings("Test-2_ok", name.slice());
}
