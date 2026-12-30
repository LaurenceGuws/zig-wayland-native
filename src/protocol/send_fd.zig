//! Outgoing descriptor authority at checked message admission.
const Fd = @import("wire.zig").Fd;

/// Outgoing descriptor validation, ownership and duplication failures.
pub const Error = error{
    InvalidDescriptor,
    DescriptorNotCloexec,
    DescriptorResources,
    DescriptorInterrupted,
    DescriptorAliased,
    DescriptorPolicy,
};

/// duplicate borrows the original only during request admission.
/// move transfers an exclusively owned descriptor on successful admission
/// and clears the supplied owning slot to -1. On error it stays unchanged.
/// fixture is only admitted by a socketless protocol test session.
pub const SendFd = union(enum) {
    duplicate: Fd,
    move: *Fd,
    fixture: Fd,

    /// Read the current source descriptor number without taking ownership.
    pub fn number(source: SendFd) Fd {
        return switch (source) {
            .duplicate, .fixture => |fd| fd,
            .move => |slot| slot.*,
        };
    }
};

/// The protocol encoder owns queued references through this narrow policy.
/// The Linux connection supplies real descriptor operations. A socketless
/// wire fixture has no OS descriptor authority.
pub const Ops = struct {
    duplicate: *const fn (Fd) Error!Fd,
    validate: *const fn (Fd, bool) Error!void,
    protected_fd: Fd = -1,
    // zig-audit: acknowledge anyopaque
    // reason: The caller supplies its own stable descriptor custody context paired with the claimed predicate.
    claim_context: ?*anyopaque = null,
    // zig-audit: acknowledge anyopaque
    // reason: This predicate receives the caller-supplied context; the protocol does not access its layout.
    claimed: ?*const fn (*anyopaque, Fd) bool = null,
    close: *const fn (Fd) void,
};

/// Prepare all descriptors as one transaction. Borrowed originals are
/// duplicated, moves remain caller-owned until commitMoves; any failed
/// duplicate closes only the copies already prepared.
pub fn prepare(ops: Ops, sources: []const SendFd, prepared: []Fd) Error!void {
    @import("std").debug.assert(prepared.len == sources.len);
    for (sources, 0..) |source, i| {
        if (source == .fixture) return error.DescriptorPolicy;
        const fd = source.number();
        if (fd < 0) return error.InvalidDescriptor;
        if (fd == ops.protected_fd or (if (ops.claimed) |check| check(ops.claim_context.?, fd) else false))
            return error.DescriptorAliased;
        // Validate every move and multi-source batch before any dup can
        // reuse a descriptor number that was invalid at admission.
        if (source == .move or sources.len > 1) try ops.validate(fd, source == .move);
        if (source == .move) {
            for (sources, 0..) |other, j| {
                if (j != i and fd == other.number()) return error.DescriptorAliased;
            }
        }
    }
    var count: usize = 0;
    errdefer for (sources[0..count], prepared[0..count]) |source, fd| {
        if (source == .duplicate) ops.close(fd);
    };
    for (sources) |source| {
        prepared[count] = switch (source) {
            .duplicate => |fd| try ops.duplicate(fd),
            .move => |slot| slot.*,
            // zig-audit: acknowledge unreachable
            // reason: The complete source validation pass rejects socketless fixture descriptors before preparing real descriptors.
            .fixture => unreachable,
        };
        count += 1;
    }
}

/// Clear the original move slots after the transport accepts the prepared descriptor batch.
pub fn commitMoves(sources: []const SendFd) void {
    for (sources) |source| if (source == .move) {
        source.move.* = -1;
    };
}
