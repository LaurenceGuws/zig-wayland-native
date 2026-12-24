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
pub const Connection = connection.Connection;
pub const Domain = connection.Domain;
pub const Owner = connection.Owner;
pub const wait = @import("wait.zig");
pub const socket = @import("socket.zig");
pub const claims = @import("domain.zig");
pub const TestOwner = if (@import("builtin").is_test) @import("test_owner.zig") else struct {};

test {
    _ = Connection;
}
