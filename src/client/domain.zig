//! One bounded, caller-owned claim domain for a single reactor.
//! Embedded claim nodes are stable until the owning backend retires them.
//! No global table, locking, allocation or private-library FD introspection.
const std = @import("std");
const linux = std.os.linux;
const socket = @import("socket.zig");
const Fd = linux.fd_t;

pub const OwnerError = error{
    InvalidOwner,
    InvalidDomain,
    OwnerBusy,
    DomainClosed,
    DomainBusy,
    ConnectionLimit,
    DuplicateSocket,
    DescriptorOwned,
    StaleInterest,
    NoConnection,
    Reentrant,
};
pub const AdmitError = OwnerError || socket.Error || error{ NoRuntimeDir, InvalidWaylandSocket };

pub const Interest = struct {
    occurrence: u64,
    lease: u64 = 0,
    poll: linux.pollfd,
};

pub const Claim = struct {
    fd: Fd,
    cookie: u64,
    next: ?*Claim = null,
    context: ?*anyopaque = null,
    owns_descriptor: ?*const fn (*anyopaque, Fd) bool = null,
};

/// Bind the owning slot before following any copied state pointer.
pub fn checkOwner(owner: anytype) OwnerError!void {
    if (owner.anchor == null) owner.anchor = owner;
    if (owner.anchor != owner) return error.InvalidOwner;
}

pub const Domain = struct {
    anchor: ?*Domain = null,
    head: ?*Claim = null,
    count: usize = 0,
    limit: usize,
    closed: bool = false,

    pub fn init(limit: usize) Domain {
        return .{ .limit = limit };
    }

    pub fn check(d: *Domain) OwnerError!void {
        if (d.anchor == null) d.anchor = d;
        if (d.anchor != d) return error.InvalidDomain;
        if (d.closed) return error.DomainClosed;
    }
    pub fn deinit(d: *Domain) OwnerError!void {
        if (d.anchor != null and d.anchor != d) return error.InvalidDomain;
        if (d.head != null or d.count != 0) return error.DomainBusy;
        d.anchor = d;
        d.closed = true;
    }

    const Kind = enum { socket, descriptor };
    fn claimOf(d: *const Domain, fd: Fd) ?Kind {
        var current = d.head;
        while (current) |claim| : (current = claim.next) {
            if (claim.fd == fd) return .socket;
            if (claim.owns_descriptor) |owns| {
                if (owns(claim.context.?, fd)) return .descriptor;
            }
        }
        return null;
    }
    pub fn ownsNumber(d: *const Domain, fd: Fd) bool {
        return d.claimOf(fd) != null;
    }
    pub fn claimed(context: *anyopaque, fd: Fd) bool {
        const d: *Domain = @ptrCast(@alignCast(context));
        return d.ownsNumber(fd);
    }
    fn ownsCookie(d: *const Domain, cookie: u64) bool {
        var current = d.head;
        while (current) |claim| : (current = claim.next)
            if (claim.cookie == cookie) return true;
        return false;
    }

    /// Returned claim owns the admitted descriptor. Backend construction
    /// must consume it, including on failure. No membership until link.
    fn admit(d: *Domain, fd: Fd) AdmitError!Claim {
        errdefer _ = linux.close(fd);
        const cookie = try socket.cookie(fd);
        if (d.ownsCookie(cookie)) return error.DuplicateSocket;
        if (d.count >= d.limit) return error.ConnectionLimit;
        return .{ .fd = fd, .cookie = cookie };
    }
    pub fn adopt(d: *Domain, source: *Fd) AdmitError!Claim {
        try d.check();
        const fd = source.*;
        source.* = -1;
        if (d.claimOf(fd)) |kind| return switch (kind) {
            .socket => error.DuplicateSocket,
            .descriptor => error.DescriptorOwned,
        };
        socket.validate(fd) catch |err| {
            if (fd >= 0) _ = linux.close(fd);
            return err;
        };
        return d.admit(fd);
    }
    pub fn openPath(d: *Domain, path: []const u8) AdmitError!Claim {
        try d.check();
        if (d.count >= d.limit) return error.ConnectionLimit;
        return d.admit(try socket.openPath(path));
    }
    pub fn connect(d: *Domain, environ: *std.process.Environ.Map) AdmitError!Claim {
        try d.check();
        switch (try socket.resolve(environ)) {
            .inherited => |fd| {
                var source = fd;
                return d.adopt(&source);
            },
            .path => |path| return d.openPath(path.bytes[0..path.len]),
        }
    }
    /// Single reactor: no other admission runs between admit and link.
    pub fn link(d: *Domain, claim: *Claim) void {
        std.debug.assert(d.count < d.limit and !d.ownsCookie(claim.cookie));
        claim.next = d.head;
        d.head = claim;
        d.count += 1;
    }
    pub fn unlink(d: *Domain, claim: *Claim) void {
        var link_ = &d.head;
        while (link_.*) |current| {
            if (current == claim) {
                link_.* = current.next;
                d.count -= 1;
                current.next = null;
                return;
            }
            link_ = &current.next;
        }
        unreachable;
    }
};
