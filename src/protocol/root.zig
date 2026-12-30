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

/// Native-endian wire argument and message codec.
pub const wire = @import("wire.zig");
/// Bounded allocator-backed reservation helper.
pub const bounded = @import("bounded.zig");
/// Bootstrap Wayland core protocol interface metadata.
// zig-audit: acknowledge vague_name
// reason: Core is the public Wayland core protocol metadata namespace, distinct from extension interfaces.
pub const core = @import("core.zig");
/// Protocol interface and message signature metadata.
pub const Interface = @import("Interface.zig");
/// Client-side object slot inventory.
pub const ObjectMap = @import("ObjectMap.zig");
/// Socket-independent protocol session and object lifetime owner.
pub const Session = @import("Session.zig");
/// Request-only session borrow used by generated client bindings.
pub const Requests = Session.Requests;
/// Shared checked request admission used before transport publication.
pub const request = @import("request.zig");

/// Wire argument representation after object and descriptor admission.
pub const Arg = wire.Arg;
/// Operating-system descriptor number carried alongside wire bytes.
pub const Fd = wire.Fd;
/// Wayland signed 24.8 fixed-point value.
pub const Fixed = wire.Fixed;
/// Wire object identifier; zero represents a null object.
pub const ObjectId = wire.ObjectId;
/// Decoded session event with its exact object occurrence.
pub const Message = Session.Message;

/// Process-local exact occurrence. Only id crosses the Wayland wire.
/// A stamp is not a security credential; it prevents accidental reuse.
pub const Handle = @import("Handle.zig");
/// Outgoing descriptor preparation and move ownership contract.
pub const send_fd = @import("send_fd.zig");
/// Explicit duplicate, move or socketless fixture descriptor source.
pub const SendFd = send_fd.SendFd;
/// Outgoing descriptor admission failures.
pub const FdError = send_fd.Error;
/// Backend-specific descriptor operations for outgoing requests.
pub const FdOps = send_fd.Ops;

/// Convert a generated object or optional object to its exact occurrence handle.
// zig-audit: acknowledge anytype
// reason: Every generated interface exposes its exact id and stamp; optional and null values map to the null handle.
pub fn handle(object: anytype) Handle {
    return switch (@typeInfo(@TypeOf(object))) {
        .optional => if (object) |value| .{ .id = value.id, .stamp = value.stamp } else .{ .id = .null, .stamp = 0 },
        .null => .{ .id = .null, .stamp = 0 },
        else => .{ .id = object.id, .stamp = object.stamp },
    };
}

test {
    // zig-audit: acknowledge discard
    // reason: Collect the wire codec tests through this public protocol root.
    _ = wire;
    // zig-audit: acknowledge discard
    // reason: Collect object inventory tests through this public protocol root.
    _ = ObjectMap;
    // zig-audit: acknowledge discard
    // reason: Collect the session tests through this public protocol root.
    _ = Session;
}
