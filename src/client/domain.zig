//! One bounded, caller-owned claim domain for a single reactor.
//! Embedded claim nodes are stable until the owning backend retires them.
//! No global table, locking, allocation or private-library FD introspection.
const std = @import("std");
const linux = std.os.linux;
const socket = @import("socket");
const Fd = linux.fd_t;

/// Ownership, admission and readiness failures common to stable client slots.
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
/// Domain admission and Linux endpoint failures.
pub const AdmitError = OwnerError || socket.Error || error{ NoRuntimeDir, InvalidWaylandSocket };

/// One readiness observation identifies its exact connection occurrence.
pub const Interest = struct {
    occurrence: u64,
    lease: u64 = 0,
    poll: linux.pollfd,
};

/// Embedded descriptor custody record, stable from link until unlink.
pub const Claim = struct {
    fd: Fd,
    cookie: u64,
    next: ?*Claim = null,
    // zig-audit: acknowledge anyopaque
    // reason: A claim borrows its backend-specific descriptor owner; the paired callback determines its concrete type.
    context: ?*anyopaque = null,
    // zig-audit: acknowledge anyopaque
    // reason: The backend-specific predicate consumes the exact context stored with the claim.
    owns_descriptor: ?*const fn (*anyopaque, Fd) bool = null,
};

/// Bind the owning slot before following any copied state pointer.
// zig-audit: acknowledge anytype
// reason: The native and alternate stable owner slots share only the self-anchor contract; no state copy is required.
pub fn checkOwner(owner: anytype) OwnerError!void {
    if (owner.anchor == null) owner.anchor = owner;
    if (owner.anchor != owner) return error.InvalidOwner;
}

/// Caller-owned bounded inventory of live connection claims.
pub const Domain = struct {
    anchor: ?*Domain = null,
    head: ?*Claim = null,
    count: usize = 0,
    limit: usize,
    closed: bool = false,

    /// Construct an empty domain with the caller-selected connection limit.
    pub fn init(limit: usize) Domain {
        return .{ .limit = limit };
    }

    /// Bind the domain to its first stable address and reject copied or closed owners.
    pub fn check(d: *Domain) OwnerError!void {
        if (d.anchor == null) d.anchor = d;
        if (d.anchor != d) return error.InvalidDomain;
        if (d.closed) return error.DomainClosed;
    }
    /// Close the empty original domain; live claims forbid retirement.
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
    /// Observe whether the original domain already owns this descriptor number.
    pub fn ownsNumber(d: *const Domain, fd: Fd) bool {
        return d.claimOf(fd) != null;
    }
    /// Descriptor custody callback for the exact domain installed in protocol FD operations.
    // zig-audit: acknowledge anyopaque
    // reason: The protocol descriptor callback receives the original live domain address without taking ownership.
    pub fn claimed(context: *anyopaque, fd: Fd) bool {
        // zig-audit: acknowledge align_cast
        // reason: The installation supplies the naturally aligned address of the stable Domain.
        // zig-audit: acknowledge ptr_cast
        // reason: Only the paired Domain.claimed callback reconstructs this context type.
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
        // zig-audit: acknowledge discard
        // reason: The admitted candidate descriptor is locally owned until claim publication; failure retires it exactly once.
        errdefer _ = linux.close(fd);
        const cookie = try socket.cookie(fd);
        if (d.ownsCookie(cookie)) return error.DuplicateSocket;
        if (d.count >= d.limit) return error.ConnectionLimit;
        return .{ .fd = fd, .cookie = cookie };
    }
    /// Consume a descriptor from the caller after validating the original domain.
    pub fn adopt(d: *Domain, source: *Fd) AdmitError!Claim {
        try d.check();
        const fd = source.*;
        source.* = -1;
        if (d.claimOf(fd)) |kind| return switch (kind) {
            .socket => error.DuplicateSocket,
            .descriptor => error.DescriptorOwned,
        };
        socket.validate(fd) catch |err| {
            // zig-audit: acknowledge discard
            // reason: A rejected descriptor that was not owned by another claim must be closed once after source invalidation.
            if (fd >= 0) _ = linux.close(fd);
            return err;
        };
        return d.admit(fd);
    }
    /// Admit a new connected socket at the explicitly selected path.
    pub fn openPath(d: *Domain, path: []const u8) AdmitError!Claim {
        try d.check();
        if (d.count >= d.limit) return error.ConnectionLimit;
        return d.admit(try socket.openPath(path));
    }
    /// Resolve the supplied client environment and admit its chosen endpoint.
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
    /// Retire the exact linked claim before its backend frees stable storage.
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
        // zig-audit: acknowledge unreachable
        // reason: Only the owner of an already linked stable claim calls unlink, once before destroying that claim; missing membership is an internal lifecycle violation.
        unreachable;
    }
};
