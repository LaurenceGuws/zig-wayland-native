// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A Wayland client connection: the socket, the file descriptors that travel
//! over it, and the loop that hands events to listeners.
//!
//! Everything about the protocol itself -- the wire format, object ids,
//! protocol errors -- is the `protocol` module's, and a `Connection` holds a
//! `protocol.Session` to do it. What is here is only the I/O.
//!
//! ```zig
//! var domain = client.Domain.init(2);
//! defer domain.deinit() catch unreachable;
//! var owner: client.Owner = .{};
//! const conn = try owner.connect(&domain, gpa, environ_map, .{});
//! defer owner.close() catch unreachable;
//! const display: wl.Display = .{ .id = .display, .stamp = conn.requests().display().stamp };
//! const registry = try display.getRegistry(conn.requests());
//! try conn.setListener(registry, &state, onRegistryEvent);
//! ```

const connection = @import("Connection.zig");
/// Non-owning opaque connection borrow, valid only while its owner is live.
pub const Connection = connection.Connection;
/// Caller-owned bounded domain for stable descriptor and connection claims.
pub const Domain = connection.Domain;
/// Original stable slot owning at most one client connection.
pub const Owner = connection.Owner;
/// Caller-owned readiness helpers using absolute monotonic deadlines.
pub const wait = @import("wait.zig");
/// Low-level Linux Unix socket transport shared with the server.
pub const socket = @import("socket");
/// Stable claim and descriptor custody types shared by connection owners.
pub const claims = @import("domain.zig");
/// Heap-owned fixture convenience only available to test builds.
pub const TestOwner = if (@import("builtin").is_test) @import("test_owner.zig") else struct {};

test {
    // zig-audit: acknowledge discard
    // reason: Collect the client connection module and its tests through the public root.
    _ = Connection;
}
