//! Linux Unix-stream descriptor admission and transport. No sleep, retries, or allocation.
const std = @import("std");
const linux = std.os.linux;
const Fd = linux.fd_t;

/// Linux Unix socket admission and pathname connection failure.
pub const Error = error{
    InvalidSocket,
    NotConnected,
    InvalidPath,
    NameTooLong,
    FileNotFound,
    ConnectionRefused,
    AccessDenied,
    ConnectWouldBlock,
    ConnectInterrupted,
    SystemResources,
    Unexpected,
};

fn option(fd: Fd, name: u32) Error!c_int {
    var value: c_int = undefined;
    var len: linux.socklen_t = @sizeOf(c_int);
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, name, std.mem.asBytes(&value).ptr, &len);
    switch (linux.errno(rc)) {
        .SUCCESS => if (len != @sizeOf(c_int)) return error.InvalidSocket,
        .BADF, .NOTSOCK => return error.InvalidSocket,
        else => return error.Unexpected,
    }
    return value;
}

/// Check an exclusively transferred descriptor before accepting ownership
/// into a connection. The caller retains cleanup responsibility until return.
pub fn validate(fd: Fd) Error!void {
    if (fd < 0) return error.InvalidSocket;
    if (try option(fd, linux.SO.DOMAIN) != linux.AF.UNIX or
        try option(fd, linux.SO.TYPE) != linux.SOCK.STREAM)
        return error.InvalidSocket;

    var peer: linux.sockaddr.storage = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
    // zig-audit: acknowledge ptr_cast
    // reason: Pass the sockaddr storage buffer to the generic Linux peer address ABI; inspect its returned length before using it.
    switch (linux.errno(linux.getpeername(fd, @ptrCast(&peer), &len))) {
        .SUCCESS => {},
        .NOTCONN => return error.NotConnected,
        .BADF, .NOTSOCK => return error.InvalidSocket,
        else => return error.Unexpected,
    }
    if (len < @sizeOf(linux.sa_family_t) or len > @sizeOf(linux.sockaddr.storage) or peer.family != linux.AF.UNIX)
        return error.InvalidSocket;
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS) return error.InvalidSocket;
    if (flags & linux.FD_CLOEXEC == 0) {
        if (linux.errno(linux.fcntl(fd, linux.F.SETFD, flags | linux.FD_CLOEXEC)) != .SUCCESS)
            return error.InvalidSocket;
    }
}

/// Linux peer credential record returned by the kernel socket option.
pub const Credentials = extern struct {
    pid: linux.pid_t,
    uid: linux.uid_t,
    gid: linux.gid_t,
};

/// Kernel credentials of the connected Unix peer; never supplied by wire
/// messages or pathname conventions.
pub fn peerCredentials(fd: Fd) Error!Credentials {
    var value: Credentials = undefined;
    var len: linux.socklen_t = @sizeOf(Credentials);
    switch (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&value).ptr, &len))) {
        .SUCCESS => if (len != @sizeOf(Credentials)) return error.InvalidSocket,
        .BADF, .NOTSOCK => return error.InvalidSocket,
        else => return error.Unexpected,
    }
    return value;
}

/// Linux socket occurrence, shared by dup aliases of one socket.
pub fn cookie(fd: Fd) Error!u64 {
    var value: u64 = undefined;
    var len: linux.socklen_t = @sizeOf(u64);
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.COOKIE, std.mem.asBytes(&value).ptr, &len);
    switch (linux.errno(rc)) {
        .SUCCESS => if (len != @sizeOf(u64) or value == 0) return error.InvalidSocket,
        .BADF, .NOTSOCK => return error.InvalidSocket,
        else => return error.Unexpected,
    }
    return value;
}

/// Construct the bounded concrete Linux pathname socket address.
pub fn unixAddress(path: []const u8) Error!linux.sockaddr.un {
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    if (path.len >= address.path.len) return error.NameTooLong;
    @memcpy(address.path[0..path.len], path);
    return address;
}

/// Attempt exactly one nonblocking Linux pathname connect. EAGAIN on a
/// saturated AF_UNIX listen queue is not completion readiness; abandon
/// this socket and let the caller choose whether and when to retry.
pub fn openPath(path: []const u8) Error!Fd {
    const address = try unixAddress(path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .MFILE, .NFILE, .NOMEM, .NOBUFS => return error.SystemResources,
        else => return error.Unexpected,
    }
    const fd: Fd = @intCast(rc);
    // zig-audit: acknowledge discard
    // reason: The newly created socket remains local until connect succeeds; failed admission retires it once.
    errdefer _ = linux.close(fd);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    switch (linux.errno(linux.connect(fd, &address, len))) {
        .SUCCESS => return fd,
        .AGAIN, .INPROGRESS, .ALREADY => return error.ConnectWouldBlock,
        .INTR => return error.ConnectInterrupted,
        .NOENT => return error.FileNotFound,
        .CONNREFUSED => return error.ConnectionRefused,
        .ACCES, .PERM => return error.AccessDenied,
        .MFILE, .NFILE, .NOMEM, .NOBUFS => return error.SystemResources,
        .NAMETOOLONG => return error.NameTooLong,
        else => return error.Unexpected,
    }
}

// Kernel operations used by a live protocol descriptor queue.
const protocol = @import("protocol");
/// Live Linux descriptor operations installed by the transport into the protocol owner.
pub const fd_ops: protocol.FdOps = .{
    .duplicate = duplicateFd,
    .validate = validateFd,
    .close = closeFd,
};

fn duplicateFd(fd: Fd) protocol.FdError!Fd {
    const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .INTR => error.DescriptorInterrupted,
        .MFILE, .NFILE, .NOMEM => error.DescriptorResources,
        else => error.InvalidDescriptor,
    };
}

fn validateFd(fd: Fd, require_cloexec: bool) protocol.FdError!void {
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS) return error.InvalidDescriptor;
    if (require_cloexec and flags & linux.FD_CLOEXEC == 0) return error.DescriptorNotCloexec;
}

fn closeFd(fd: Fd) void {
    // Linux consumes the descriptor on close, including EINTR. No retry.
    // zig-audit: acknowledge discard
    // reason: The descriptor is retired by the original queue owner; Linux close must not be retried.
    _ = linux.close(fd);
}

/// One nonblocking transfer. Positive bytes carry the entire descriptor
/// prefix supplied to this syscall. The caller owns all descriptors until
/// then, including on a readiness race or interruption.
pub const Progress = union(enum) {
    idle,
    blocked,
    interrupted,
    transferred: struct { bytes: usize, fds: usize },
};

/// Byte capacity for a Linux SCM_RIGHTS header and aligned descriptor payload.
pub fn cmsgSpace(fds: usize) usize {
    return @sizeOf(linux.cmsghdr) + std.mem.alignForward(usize, fds * @sizeOf(Fd), @alignOf(linux.cmsghdr));
}

/// Attempt one nonblocking send of already-bounded bytes and descriptors.
pub fn send(fd: Fd, bytes: []const u8, fds: []const Fd) error{ ConnectionClosed, OutOfMemory, Unexpected }!Progress {
    var control: [cmsgSpace(protocol.wire.max_fds_out)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var controllen: usize = 0;
    if (fds.len > 0) {
        std.debug.assert(fds.len <= protocol.wire.max_fds_out);
        // zig-audit: acknowledge ptr_cast
        // reason: Construct the kernel ancillary record in the explicitly aligned local control buffer.
        const header: *linux.cmsghdr = @ptrCast(&control);
        header.* = .{
            .len = @sizeOf(linux.cmsghdr) + fds.len * @sizeOf(Fd),
            .level = linux.SOL.SOCKET,
            .type = linux.SCM.RIGHTS,
        };
        @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. fds.len * @sizeOf(Fd)], std.mem.sliceAsBytes(fds));
        controllen = cmsgSpace(fds.len);
    }
    const iov: [1]std.posix.iovec_const = .{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = if (controllen == 0) null else &control,
        .controllen = controllen,
        .flags = 0,
    };
    const rc = linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
    return switch (linux.errno(rc)) {
        .SUCCESS => if (rc == 0) error.ConnectionClosed else .{ .transferred = .{ .bytes = rc, .fds = fds.len } },
        .INTR => .interrupted,
        .AGAIN => .blocked,
        .PIPE, .CONNRESET => error.ConnectionClosed,
        .NOMEM, .NOBUFS => error.OutOfMemory,
        else => error.Unexpected,
    };
}

/// Resolved inherited descriptor or bounded explicit socket pathname.
pub const Endpoint = union(enum) {
    inherited: Fd,
    path: struct { bytes: [108]u8 = undefined, len: usize = 0 },
};

/// Consume inherited authority from the caller's map exactly once, or
/// resolve a bounded pathname. No open, retry or fallback here.
pub fn resolve(environ: *std.process.Environ.Map) (Error || error{ NoRuntimeDir, InvalidWaylandSocket })!Endpoint {
    if (environ.get("WAYLAND_SOCKET")) |text| {
        const fd: ?Fd = blk: {
            if (text.len == 0) break :blk null;
            for (text) |ch| if (ch < '0' or ch > '9') break :blk null;
            break :blk std.fmt.parseInt(Fd, text, 10) catch null;
        };
        // zig-audit: acknowledge discard
        // reason: Consume the inherited endpoint selector once; its previous presence was already observed and parsed.
        _ = environ.swapRemove("WAYLAND_SOCKET");
        return .{ .inherited = fd orelse return error.InvalidWaylandSocket };
    }
    const display_name = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";
    if (display_name.len == 0) return error.InvalidPath;
    var result: Endpoint = .{ .path = .{} };
    if (std.fs.path.isAbsolute(display_name)) {
        if (display_name.len >= result.path.bytes.len) return error.NameTooLong;
        @memcpy(result.path.bytes[0..display_name.len], display_name);
        result.path.len = display_name.len;
    } else {
        const runtime_dir = environ.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
        if (runtime_dir.len == 0) return error.NoRuntimeDir;
        const bytes = std.fmt.bufPrint(&result.path.bytes, "{s}/{s}", .{ runtime_dir, display_name }) catch return error.NameTooLong;
        result.path.len = bytes.len;
    }
    return result;
}
