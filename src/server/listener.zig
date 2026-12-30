//! Own an explicitly named local Unix listener, never a compositor or reactor.
const std = @import("std");
const linux = std.os.linux;
const socket = @import("socket");

const Identity = struct { ino: u64, major: u32, minor: u32, ctime: linux.statx_timestamp };
const Error = socket.Error || error{ AddressInUse, InvalidBacklog, PathReplaced };

fn statIdentity(path: [:0]const u8) Error!?Identity {
    var stat: linux.Statx = undefined;
    switch (linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .INO = true, .UID = true, .CTIME = true }, &stat))) {
        .SUCCESS => {},
        .NOENT => return null,
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.Unexpected,
    }
    if (!stat.mask.TYPE or !stat.mask.INO or !stat.mask.UID or !stat.mask.CTIME or
        stat.mode & linux.S.IFMT != linux.S.IFSOCK or stat.uid != linux.geteuid()) return error.PathReplaced;
    return .{ .ino = stat.ino, .major = stat.dev_major, .minor = stat.dev_minor, .ctime = stat.ctime };
}

fn unlinkOwned(path: [:0]const u8, identity: Identity) Error!void {
    const current = try statIdentity(path) orelse return;
    if (!std.meta.eql(identity, current)) return error.PathReplaced;
    switch (linux.errno(linux.unlinkat(linux.AT.FDCWD, path, 0))) {
        .SUCCESS, .NOENT => {},
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.Unexpected,
    }
}

/// Own a listening descriptor and its exact bound socket identity until close.
pub const Listener = struct {
    fd: linux.fd_t = -1,
    path: [108]u8 = @splat(0),
    path_len: usize = 0,
    identity: Identity = undefined,

    /// Bind exclusively in the caller's trusted runtime directory (whose
    /// path and permissions must remain stable). No stale-path deletion or
    /// fallback. The pathname is owned only after a successful bind.
    pub fn open(path: []const u8, backlog: u32) Error!Listener {
        if (backlog == 0 or backlog > std.math.maxInt(i32)) return error.InvalidBacklog;
        const address = try socket.unixAddress(path);
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .MFILE, .NFILE, .NOMEM, .NOBUFS => return error.SystemResources,
            else => return error.Unexpected,
        }
        const fd: linux.fd_t = @intCast(rc);
        // zig-audit: acknowledge discard
        // reason: If open fails, this fresh descriptor has not transferred to a Listener; retire it once.
        errdefer _ = linux.close(fd);
        const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
        // zig-audit: acknowledge ptr_cast
        // reason: Pass the bounded concrete Unix address to the Linux generic bind ABI.
        switch (linux.errno(linux.bind(fd, @ptrCast(&address), len))) {
            .SUCCESS => {},
            .ADDRINUSE => return error.AddressInUse,
            .ACCES, .PERM => return error.AccessDenied,
            .NOENT => return error.FileNotFound,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.Unexpected,
        }
        var listener: Listener = .{ .fd = fd, .path_len = path.len };
        @memcpy(listener.path[0..path.len], path);
        const zpath = listener.path[0..listener.path_len :0];
        listener.identity = try statIdentity(zpath) orelse return error.FileNotFound;
        // zig-audit: acknowledge empty_catch
        // reason: On listen failure attempt only identity-checked cleanup; preserve the original setup error and never remove a replaced pathname.
        errdefer unlinkOwned(zpath, listener.identity) catch {};
        switch (linux.errno(linux.listen(fd, backlog))) {
            .SUCCESS => return listener,
            .ADDRINUSE => return error.AddressInUse,
            .NOMEM, .NOBUFS => return error.SystemResources,
            else => return error.Unexpected,
        }
    }

    /// A readiness race or interrupted accept consumes nothing. Success
    /// returns one independently owned connected CLOEXEC/nonblocking FD.
    pub fn accept(listener: *const Listener) Error!?linux.fd_t {
        if (listener.fd < 0) return error.InvalidSocket;
        const rc = linux.accept4(listener.fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
        return switch (linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .AGAIN, .INTR, .CONNABORTED => null,
            .MFILE, .NFILE, .NOMEM, .NOBUFS => error.SystemResources,
            .BADF, .NOTSOCK => error.InvalidSocket,
            else => error.Unexpected,
        };
    }

    /// Observe read readiness for the borrowed listening descriptor.
    pub fn pollInterest(listener: *const Listener) Error!linux.pollfd {
        if (listener.fd < 0) return error.InvalidSocket;
        return .{ .fd = listener.fd, .events = linux.POLL.IN };
    }

    /// Always consumes the listener FD; remove only the exact bound socket
    /// inode. A missing or replaced pathname is never reclaimed as ours.
    pub fn close(listener: *Listener) Error!void {
        if (listener.fd < 0) return;
        // zig-audit: acknowledge discard
        // reason: Close consumes this exact listener descriptor before pathname retirement; never retry a Linux close.
        _ = linux.close(listener.fd);
        defer listener.* = .{};
        try unlinkOwned(listener.path[0..listener.path_len :0], listener.identity);
    }
};
