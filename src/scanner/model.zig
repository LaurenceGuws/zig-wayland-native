// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A Wayland protocol description, as `wayland.dtd` lays it out: a protocol
//! holds interfaces, and an interface holds requests, events and enums.
//!
//! Everything is read-only once parsed, and every string belongs to the arena
//! the protocol was parsed into.

/// One XML protocol and its interfaces, borrowing arena-owned strings.
pub const Protocol = struct {
    name: []const u8,
    copyright: ?[]const u8 = null,
    description: Description = .{},
    interfaces: []const Interface,
};

/// The `summary` attribute and the text of a `<description>` element, either
/// of which may be missing. The text is kept as written, indentation and all;
/// the renderer decides what to do with it.
pub const Description = struct {
    summary: ?[]const u8 = null,
    text: ?[]const u8 = null,
};

/// One wire interface with versioned requests, events and named enums.
pub const Interface = struct {
    name: []const u8,
    version: u32,
    description: Description = .{},
    requests: []const Message,
    events: []const Message,
    enums: []const Enum,

    /// Find a named enum in this interface without allocating.
    pub fn findEnum(i: Interface, name: []const u8) ?*const Enum {
        for (i.enums) |*e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }
};

/// A request or event signature in wire argument order.
pub const Message = struct {
    name: []const u8,
    /// `type="destructor"`.
    destructor: bool = false,
    since: u32 = 1,
    deprecated_since: ?u32 = null,
    description: Description = .{},
    args: []const Arg,
};

/// One wire argument with optional interface and enum constraints.
pub const Arg = struct {
    name: []const u8,
    type: Type,
    description: Description = .{},
    /// For `object` and `new_id`: the interface the object has, if fixed.
    interface: ?[]const u8 = null,
    allow_null: bool = false,
    /// `enum="name"` for an enum of the same interface, or
    /// `enum="interface.name"` for one of another's.
    @"enum": ?[]const u8 = null,

    /// The argument kinds defined by the Wayland protocol DTD.
    pub const Type = enum { int, uint, fixed, string, object, new_id, array, fd };
};

/// A named enumeration or bitfield defined by an interface.
pub const Enum = struct {
    name: []const u8,
    since: u32 = 1,
    bitfield: bool = false,
    description: Description = .{},
    entries: []const Entry,
};

/// One numeric enum entry and its version metadata.
pub const Entry = struct {
    name: []const u8,
    value: u32,
    since: u32 = 1,
    deprecated_since: ?u32 = null,
    description: Description = .{},
};

const std = @import("std");
