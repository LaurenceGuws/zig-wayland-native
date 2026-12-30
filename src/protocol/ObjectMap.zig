// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Which object each id names, from the client's side of the connection.
//!
//! The two ends allocate ids from separate ranges: the client from 1 up, the
//! server from `ObjectId.server_start` up. Both are dense, so each range is a
//! plain array indexed by id.
//!
//! An object the client destroys does not give its id back straight away. The
//! server may already have sent events to it, and they are still on their way,
//! so the id stays a *zombie* -- known, so those events can be recognized and
//! skipped, but dead -- until the server says with `wl_display.delete_id` that
//! it has finished with it too. Only then is it free to reuse. Server-allocated
//! ids have no delete_id handshake; retain their tombstone until server reuse.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Interface = @import("Interface.zig");
const ObjectId = @import("wire.zig").ObjectId;

const ObjectMap = @This();
const bounded = @import("bounded.zig");

/// The largest id the client may allocate.
pub const client_max: u32 = ObjectId.server_start - 1;

/// One tracked object slot, including exact interface, lifecycle and consumer listener borrow.
pub const Entry = struct {
    interface: *const Interface,
    info: Info,
    serial: u32 = 0,
    /// Two words that belong to whoever is using the session, carried with
    /// the object and dropped with it. The `client` module keeps an object's
    /// listener here, which means a listener can never outlive its object and
    /// be called for whatever reuses the id.
    // zig-audit: acknowledge anyopaque
    // reason: The protocol map does not know the consumer context type; the corresponding object listener reconstructs it.
    user_data: ?*anyopaque = null,
    // zig-audit: acknowledge anyopaque
    // reason: The consumer supplies its erased callback paired with user_data; the protocol inventory does not call it.
    user_fn: ?*const anyopaque = null,

    /// Client-side reservation, publication, retirement and reusable slot states.
    pub const State = enum(u2) { reserved, live, zombie, vacant };
    /// Packed object version and lifecycle state.
    pub const Info = packed struct(u32) {
        version: u30,
        state: State = .live,
    };

    fn vacant(next: u32) Entry {
        return .{ .interface = &vacant_interface, .info = .{ .version = 0, .state = .vacant }, .serial = next };
    }
};

// Vacant entries retain no interface or listener identity. The local
// serial carries the next free client id only while the slot is vacant.
const vacant_interface: Interface = .{ .name = "", .version = 0, .requests = &.{}, .events = &.{} };

client: std.ArrayList(Entry) = .empty,
server: std.ArrayList(Entry) = .empty,
free_head: u32 = 0,
client_limit: usize = 4096,
server_limit: usize = 1024,

/// Release both owned slot arrays; no consumer callback ownership is transferred.
pub fn deinit(map: *ObjectMap, gpa: Allocator) void {
    map.client.deinit(gpa);
    map.server.deinit(gpa);
    map.* = undefined;
}

/// Slot reservation failure or client ID range exhaustion.
pub const AllocError = bounded.Error || error{OutOfIds};

/// Admit a client-range slot, reusing the existing free list before growing the table.
pub fn allocate(map: *ObjectMap, gpa: Allocator, entry: Entry) AllocError!ObjectId {
    std.debug.assert(entry.info.state != .vacant);
    if (map.free_head != 0) {
        const id = map.free_head;
        const e = &map.client.items[id];
        std.debug.assert(e.info.state == .vacant);
        map.free_head = e.serial;
        e.* = entry;
        return @fromBackingInt(id);
    }
    if (map.client.items.len == 0) {
        try bounded.reserve(&map.client, gpa, 2, map.client_limit);
        map.client.appendAssumeCapacity(Entry.vacant(0));
    }
    const id = map.client.items.len;
    if (id > client_max) return error.OutOfIds;
    try bounded.reserve(&map.client, gpa, 1, map.client_limit);
    map.client.appendAssumeCapacity(entry);
    return @fromBackingInt(@as(u32, @intCast(id)));
}

/// Install the initial display slot before any client request creates another object.
pub fn insertClient(map: *ObjectMap, gpa: Allocator, id: ObjectId, entry: Entry) bounded.Error!void {
    // wl_display is the only client id installed without a request.
    std.debug.assert(id == .display and map.client.items.len == 0);
    try bounded.reserve(&map.client, gpa, 2, map.client_limit);
    map.client.appendSliceAssumeCapacity(&.{ Entry.vacant(0), entry });
}

/// Server ID admission refuses gaps, non-server IDs and occupied live slots.
pub const InsertServerError = bounded.Error || error{InvalidNewId};

/// Register a server-range object using ordered admission or reusable retired storage.
pub fn insertServer(map: *ObjectMap, gpa: Allocator, id: ObjectId, entry: Entry) InsertServerError!void {
    if (!id.isServer()) return error.InvalidNewId;
    std.debug.assert(entry.info.state != .vacant);
    const index = @backingInt(id) - ObjectId.server_start;
    if (index < map.server.items.len) {
        if (map.server.items[index].info.state != .vacant and map.server.items[index].info.state != .zombie) return error.InvalidNewId;
        map.server.items[index] = entry;
    } else if (index == map.server.items.len) {
        try bounded.reserve(&map.server, gpa, 1, map.server_limit);
        map.server.appendAssumeCapacity(entry);
    } else return error.InvalidNewId;
}

/// Borrow a tracked nonvacant slot, including reserved and retired occurrences.
pub fn get(map: *const ObjectMap, id: ObjectId) ?*Entry {
    const e = map.slot(id) orelse return null;
    return if (e.info.state == .vacant) null else e;
}

/// Borrow only an admitted live slot.
pub fn getLive(map: *const ObjectMap, id: ObjectId) ?*Entry {
    const entry = map.get(id) orelse return null;
    return if (entry.info.state == .live) entry else null;
}

/// Retire the listener and mark the object zombie while retaining its event signature.
pub fn destroy(map: *ObjectMap, id: ObjectId) void {
    const entry = map.get(id) orelse return;
    // Retain the exact event signature until ordered server reuse. A
    // late event may still own descriptors even after local destruction.
    entry.info.state = .zombie;
    entry.user_data = null;
    entry.user_fn = null;
}

/// Release an unannounced client id or a validated server delete_id.
/// No allocation, even when recovering from a failed constructor.
pub fn release(map: *ObjectMap, id: ObjectId) void {
    if (id == .null or id == .display or id.isServer()) return;
    const entry = map.get(id) orelse return;
    entry.* = Entry.vacant(map.free_head);
    map.free_head = @backingInt(id);
}

fn slot(map: *const ObjectMap, id: ObjectId) ?*Entry {
    const raw = @backingInt(id);
    const list, const index = if (id.isServer())
        .{ &map.server, raw - ObjectId.server_start }
    else
        .{ &map.client, raw };
    if (index >= list.items.len) return null;
    return &list.items[index];
}

const testing = std.testing;
const dummy: Interface = .{ .name = "dummy", .version = 1, .requests = &.{}, .events = &.{} };

test "client ids count up from 1 and come back only after delete_id" {
    var map: ObjectMap = .{};
    defer map.deinit(testing.allocator);
    try map.insertClient(testing.allocator, .display, .{ .interface = &dummy, .info = .{ .version = 1 } });

    const a = try map.allocate(testing.allocator, .{ .interface = &dummy, .info = .{ .version = 1 } });
    const b = try map.allocate(testing.allocator, .{ .interface = &dummy, .info = .{ .version = 1 } });
    try testing.expectEqual(@as(u32, 2), @backingInt(a));
    try testing.expectEqual(@as(u32, 3), @backingInt(b));

    map.destroy(a);
    try testing.expect(map.get(a) != null);
    try testing.expect(map.getLive(a) == null);
    try testing.expectEqual(@as(u32, 4), @backingInt(try map.allocate(testing.allocator, .{ .interface = &dummy, .info = .{ .version = 1 } })));

    map.release(a);
    map.release(a);
    try testing.expect(map.get(a) == null);
    try testing.expectEqual(a, try map.allocate(testing.allocator, .{ .interface = &dummy, .info = .{ .version = 1 } }));
    try testing.expectEqual(@as(u32, 5), @backingInt(try map.allocate(testing.allocator, .{ .interface = &dummy, .info = .{ .version = 1 } })));
}

test "server ids must be dense" {
    var map: ObjectMap = .{};
    defer map.deinit(testing.allocator);
    const first: ObjectId = @fromBackingInt(ObjectId.server_start);
    const second: ObjectId = @fromBackingInt(ObjectId.server_start + 1);
    const far: ObjectId = @fromBackingInt(0xffff_ffff);

    try testing.expectError(error.InvalidNewId, map.insertServer(testing.allocator, second, .{ .interface = &dummy, .info = .{ .version = 1 } }));
    try testing.expectError(error.InvalidNewId, map.insertServer(testing.allocator, far, .{ .interface = &dummy, .info = .{ .version = 1 } }));
    try testing.expectError(error.InvalidNewId, map.insertServer(testing.allocator, @fromBackingInt(5), .{ .interface = &dummy, .info = .{ .version = 1 } }));
    try map.insertServer(testing.allocator, first, .{ .interface = &dummy, .info = .{ .version = 1 } });
    try testing.expectError(error.InvalidNewId, map.insertServer(testing.allocator, first, .{ .interface = &dummy, .info = .{ .version = 1 } }));
    try map.insertServer(testing.allocator, second, .{ .interface = &dummy, .info = .{ .version = 1 } });

    map.destroy(first);
    try testing.expect(map.getLive(first) == null);
    try testing.expectEqual(Entry.State.zombie, map.get(first).?.info.state);
    try map.insertServer(testing.allocator, first, .{ .interface = &dummy, .info = .{ .version = 1 } });
}

test "unknown ids are simply absent" {
    var map: ObjectMap = .{};
    defer map.deinit(testing.allocator);
    try testing.expect(map.get(.null) == null);
    try testing.expect(map.get(@fromBackingInt(1234)) == null);
    try testing.expect(map.get(@fromBackingInt(0xffff_fff0)) == null);
    map.destroy(@fromBackingInt(1234));
    map.release(@fromBackingInt(1234));
}

test "R4 compact map reuses retired ids without allocation" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = failing.allocator();
    var map: ObjectMap = .{};
    defer map.deinit(gpa);
    try map.insertClient(gpa, .display, .{ .interface = &dummy, .info = .{ .version = 1 } });
    var ids: [128]ObjectId = undefined;
    for (&ids) |*id| id.* = try map.allocate(gpa, .{ .interface = &dummy, .info = .{ .version = 1 } });
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    for (ids) |id| {
        map.destroy(id);
        map.release(id);
    }
    for (0..ids.len) |i| {
        const id = try map.allocate(gpa, .{ .interface = &dummy, .info = .{ .version = 1 } });
        try testing.expectEqual(ids[ids.len - 1 - i], id);
    }
    try testing.expectEqual(@as(u32, 0), map.free_head);
}

test "R4 compact occurrence entry occupies 32 bytes on x86_64" {
    if (@import("builtin").cpu.arch == .x86_64)
        try testing.expectEqual(@as(usize, 32), @sizeOf(Entry));
}
