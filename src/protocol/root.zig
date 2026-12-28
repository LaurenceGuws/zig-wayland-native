// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The Wayland protocol with the I/O taken out.
//!
//! This module encodes requests and decodes events, keeps track of which
//! object each id names, and handles the parts of the protocol that belong to
//! the connection rather than to the application -- `wl_display.error` and
//! `wl_display.delete_id`. It never opens, reads, writes or closes anything:
//! bytes and file descriptors go in and come out, and moving them is the job
//! of the `client` module, or of a test.
//!
//! The bindings the scanner generates are written against this module, so a
//! program can speak a protocol through `Session` with no socket at all.

pub const wire = @import("wire.zig");
pub const bounded = @import("bounded.zig");
pub const core = @import("core.zig");
pub const Interface = @import("Interface.zig");
pub const ObjectMap = @import("ObjectMap.zig");
pub const Session = @import("Session.zig");
pub const Requests = Session.Requests;
pub const request = @import("request.zig");

pub const Arg = wire.Arg;
pub const Fd = wire.Fd;
pub const Fixed = wire.Fixed;
pub const ObjectId = wire.ObjectId;
pub const Message = Session.Message;

/// Process-local exact occurrence. Only id crosses the Wayland wire.
/// A stamp is not a security credential; it prevents accidental reuse.
pub const Handle = @import("Handle.zig");
pub const send_fd = @import("send_fd.zig");
pub const SendFd = send_fd.SendFd;
pub const FdError = send_fd.Error;
pub const FdOps = send_fd.Ops;

pub fn handle(object: anytype) Handle {
    return switch (@typeInfo(@TypeOf(object))) {
        .optional => if (object) |value| .{ .id = value.id, .stamp = value.stamp } else .{ .id = .null, .stamp = 0 },
        .null => .{ .id = .null, .stamp = 0 },
        else => .{ .id = object.id, .stamp = object.stamp },
    };
}

test {
    _ = wire;
    _ = ObjectMap;
    _ = Session;
}
