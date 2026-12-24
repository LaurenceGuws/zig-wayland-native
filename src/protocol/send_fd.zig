//! Outgoing descriptor authority at the checked request boundary.
const Fd = @import("wire.zig").Fd;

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
    claim_context: ?*anyopaque = null,
    claimed: ?*const fn (*anyopaque, Fd) bool = null,
    close: *const fn (Fd) void,
};
