// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The generated bindings for the core protocol and xdg-shell, driven
//! through a `protocol.Session` with no socket anywhere: requests are checked
//! as the bytes they become, and events are made from bytes a test writes.

const std = @import("std");
const testing = std.testing;
const protocol = @import("protocol");
const wl = @import("wayland-protocols").wl;
const xdg = @import("wayland-protocols").xdg;

const Session = protocol.Session;
const wire = protocol.wire;

/// The session's hand-written interfaces are the same as the ones generated
/// from `wayland.xml`.
fn expectSameInterface(want: *const protocol.Interface, got: *const protocol.Interface) !void {
    try testing.expectEqualStrings(want.name, got.name);
    try testing.expectEqual(want.version, got.version);
    for ([_][2][]const protocol.Interface.Signature{
        .{ want.requests, got.requests },
        .{ want.events, got.events },
    }) |pair| {
        try testing.expectEqual(pair[0].len, pair[1].len);
        for (pair[0], pair[1]) |a, b| {
            try testing.expectEqualStrings(a.name, b.name);
            try testing.expectEqual(a.since, b.since);
            try testing.expectEqual(a.destructor, b.destructor);
            try testing.expectEqual(a.args.len, b.args.len);
            for (a.args, b.args) |x, y| {
                try testing.expectEqual(x.kind, y.kind);
                try testing.expectEqual(x.nullable, y.nullable);
                try testing.expectEqual(x.interface == null, y.interface == null);
                if (x.interface) |i| try testing.expectEqualStrings(i.name, y.interface.?.name);
            }
        }
    }
}

test "the session's own interfaces match wayland.xml" {
    try expectSameInterface(&protocol.core.display, &wl.Display.interface);
    try expectSameInterface(&protocol.core.callback, &wl.Callback.interface);
    try expectSameInterface(&protocol.core.registry, &wl.Registry.interface);
}

fn words(bytes: []const u8) []align(1) const u32 {
    return std.mem.bytesAsSlice(u32, bytes);
}

fn expectWords(expected: []const u32, bytes: []const u8) !void {
    try testing.expectEqual(expected.len * 4, bytes.len);
    for (expected, words(bytes)) |want, got| try testing.expectEqual(want, got);
}

/// Encodes an event as a compositor would send it.
fn event(buf: []u8, object: protocol.ObjectId, interface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg) ![]u8 {
    const size = try wire.encodedSize(interface.events[opcode].args, args);
    wire.encode(buf[0..size], object, opcode, args);
    return buf[0..size];
}

test "binding a global" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();

    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    const registry = try display.getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 7, wl.Compositor, 5);
    try testing.expectEqual(@as(?u32, 5), s.versionOf(protocol.handle(compositor)));

    const sent = s.pending().bytes;
    // get_registry: object 1, opcode 1, new id 2.
    try expectWords(&.{ 1, 12 << 16 | 1, 2 }, sent[0..12]);
    // bind: object 2, opcode 0, name 7, "wl_compositor" (14 with its NUL,
    // padded to 16), version 5, new id 3.
    const bind = sent[12..];
    try testing.expectEqual(@as(usize, 40), bind.len);
    try expectWords(&.{ 2, 40 << 16 | 0, 7, 14 }, bind[0..16]);
    try testing.expectEqualStrings("wl_compositor\x00\x00\x00", bind[16..32]);
    try expectWords(&.{ 5, 3 }, bind[32..40]);
    const decoded = try wl.Registry.Request.decode(0, 1, bind[wire.header_size..], &.{});
    try testing.expectEqual(@as(u32, 7), decoded.bind.name);
    try testing.expectEqualStrings("wl_compositor", decoded.bind.id.interface);
    try testing.expectEqual(@as(u32, 5), decoded.bind.id.version);
    try testing.expectEqual(compositor.id, decoded.bind.id.id);

    // A version newer than these bindings know is refused.
    try testing.expectError(error.UnsupportedVersion, registry.bind(s.requests(), 8, wl.Compositor, 99));
}

test "delete_id can cancel an exact surface frame callback without done" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    const registry = try display.getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 6);
    const surface = try compositor.createSurface(s.requests());
    const callback = try surface.frame(s.requests());
    try testing.expectEqual(@as(?u32, 1), s.versionOf(protocol.handle(callback)));
    try surface.destroy(s.requests());
    var buf: [32]u8 = undefined;
    try s.feed(try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(callback.id) }}));
    try testing.expect((try s.nextFrame()) != null);
    try testing.expect(s.versionOf(protocol.handle(callback)) == null);
    const fresh = try display.sync(s.requests());
    try testing.expectEqual(callback.id, fresh.id);
    try testing.expect(callback.stamp != fresh.stamp);
}

test "wl_fixes destroy_registry retires only the argument after publication" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    const registry = try display.getRegistry(s.requests());
    const sibling = try display.getRegistry(s.requests());
    const fixes = try sibling.bind(s.requests(), 5, wl.Fixes, 1);
    const initial = s.pending();
    s.consumed(initial.bytes.len, initial.fds.len);
    // The 12-byte request cannot publish into this bounded queue.
    const old_limit = s.limits.outgoing_bytes;
    s.limits.outgoing_bytes = 8;
    try testing.expectError(error.CapacityExceeded, fixes.destroyRegistry(s.requests(), registry));
    try testing.expectEqual(@as(?u32, 1), s.versionOf(protocol.handle(registry)));
    s.limits.outgoing_bytes = old_limit;
    try fixes.destroyRegistry(s.requests(), registry);
    try testing.expect(s.versionOf(protocol.handle(registry)) == null);
    try testing.expectEqual(@as(?u32, 1), s.versionOf(protocol.handle(sibling)));
    try testing.expectEqual(@as(?u32, 1), s.versionOf(protocol.handle(fixes)));
    try testing.expectError(error.InvalidObject, registry.bind(s.requests(), 9, wl.Compositor, 1));
    try expectWords(&.{ @backingInt(fixes.id), 12 << 16 | 1, @backingInt(registry.id) }, s.pending().bytes);
    var buf: [32]u8 = undefined;
    try s.feed(try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(registry.id) }}));
    try testing.expect((try s.nextFrame()) != null);
    const fresh = try display.getRegistry(s.requests());
    try testing.expectEqual(registry.id, fresh.id);
    try testing.expect(registry.stamp != fresh.stamp);
}

test "a child takes its parent's version" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const surface = try compositor.createSurface(s.requests());
    try testing.expectEqual(@as(?u32, 4), s.versionOf(protocol.handle(surface)));

    // set_buffer_scale is version 3, offset is version 5.
    try surface.setBufferScale(s.requests(), 2);
    try testing.expectError(error.UnsupportedVersion, surface.offset(s.requests(), 1, 1));
}

test "events come out typed" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    var buf: [128]u8 = undefined;
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const shm = try registry.bind(s.requests(), 1, wl.Shm, 1);
    const seat = try registry.bind(s.requests(), 2, wl.Seat, 7);

    try s.feed(try event(&buf, registry.id, &wl.Registry.interface, 0, &.{
        .{ .uint = 9 }, .{ .string = "wl_output" }, .{ .uint = 4 },
    }));
    try s.feed(try event(&buf, shm.id, &wl.Shm.interface, 0, &.{.{ .uint = @backingInt(wl.Shm.Format.xrgb8888) }}));
    try s.feed(try event(&buf, shm.id, &wl.Shm.interface, 0, &.{.{ .uint = 0x3432_5258 }}));
    try s.feed(try event(&buf, seat.id, &wl.Seat.interface, 0, &.{.{ .uint = 0b101 }}));

    const global = try wl.Registry.Event.decode((try s.nextEvent()).?);
    try testing.expectEqual(@as(u32, 9), global.global.name);
    try testing.expectEqualStrings("wl_output", global.global.interface);
    try testing.expectEqual(@as(u32, 4), global.global.version);

    const format = try wl.Shm.Event.decode((try s.nextEvent()).?);
    try testing.expectEqual(wl.Shm.Format.xrgb8888, format.format.format);
    // The enums are open: a format these bindings have never heard of is
    // still a format, not a crash.
    const other = try wl.Shm.Event.decode((try s.nextEvent()).?);
    try testing.expectEqual(@as(u32, 0x3432_5258), @backingInt(other.format.format));

    const caps = (try wl.Seat.Event.decode((try s.nextEvent()).?)).capabilities.capabilities;
    try testing.expect(caps.pointer and !caps.keyboard and caps.touch);
}

test "requests with enums, bitfields, objects and file descriptors" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const shm = try registry.bind(s.requests(), 1, wl.Shm, 1);
    const wm_base = try registry.bind(s.requests(), 2, xdg.WmBase, 6);
    const compositor = try registry.bind(s.requests(), 3, wl.Compositor, 6);
    const seat = try registry.bind(s.requests(), 4, wl.Seat, 1);
    s.consumed(s.pending().bytes.len, 0);

    const pool = try shm.createPool(s.requests(), .{ .fixture = 42 }, 4096);
    var batch = s.pending();
    try testing.expectEqualSlices(protocol.Fd, &.{42}, batch.fds);
    // The descriptor is not in the bytes: new id, then size.
    try expectWords(&.{ @backingInt(shm.id), 16 << 16 | 0, @backingInt(pool.id), 4096 }, batch.bytes);
    s.consumed(batch.bytes.len, batch.fds.len);

    const buffer = try pool.createBuffer(s.requests(), 0, 16, 16, 64, .argb8888);
    const surface = try compositor.createSurface(s.requests());
    try surface.attach(s.requests(), buffer, 0, 0);
    try surface.attach(s.requests(), null, 0, 0);
    const xdg_surface = try wm_base.getXdgSurface(s.requests(), surface);
    const toplevel = try xdg_surface.getToplevel(s.requests());
    try toplevel.setTitle(s.requests(), "hello");
    try toplevel.resize(s.requests(), seat, 1, .bottom_right);
    batch = s.pending();

    var offset: usize = 0;
    const create_buffer = words(batch.bytes[offset..][0..32]);
    try testing.expectEqual(@backingInt(wl.Shm.Format.argb8888), create_buffer[7]);
    offset += 32 + 12;
    const attach = words(batch.bytes[offset..][0..20]);
    try testing.expectEqual(@backingInt(buffer.id), attach[2]);
    offset += 20;
    const detach = words(batch.bytes[offset..][0..20]);
    try testing.expectEqual(@as(u32, 0), detach[2]);
    offset += 20 + 16 + 12;
    const title = batch.bytes[offset..][0..20];
    try expectWords(&.{ @backingInt(toplevel.id), 20 << 16 | 2, 6 }, title[0..12]);
    try testing.expectEqualStrings("hello\x00\x00\x00", title[12..20]);
    offset += 20;
    try expectWords(&.{ @backingInt(seat.id), 1, @backingInt(xdg.Toplevel.ResizeEdge.bottom_right) }, batch.bytes[offset + 8 ..][0..12]);
    try testing.expectEqual(batch.bytes.len, offset + 20);
}

test "xdg-shell's handshake" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    var buf: [128]u8 = undefined;
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const wm_base = try registry.bind(s.requests(), 1, xdg.WmBase, 6);
    const compositor = try registry.bind(s.requests(), 2, wl.Compositor, 6);
    const xdg_surface = try wm_base.getXdgSurface(s.requests(), try compositor.createSurface(s.requests()));
    const toplevel = try xdg_surface.getToplevel(s.requests());
    s.consumed(s.pending().bytes.len, 0);

    try s.feed(try event(&buf, wm_base.id, &xdg.WmBase.interface, 0, &.{.{ .uint = 77 }}));
    var states: [2]u32 = .{ @backingInt(xdg.Toplevel.State.maximized), @backingInt(xdg.Toplevel.State.activated) };
    try s.feed(try event(&buf, toplevel.id, &xdg.Toplevel.interface, 0, &.{
        .{ .int = 800 }, .{ .int = 600 }, .{ .array = std.mem.sliceAsBytes(&states) },
    }));
    try s.feed(try event(&buf, xdg_surface.id, &xdg.Surface.interface, 0, &.{.{ .uint = 5 }}));

    const ping = try xdg.WmBase.Event.decode((try s.nextEvent()).?);
    try wm_base.pong(s.requests(), ping.ping.serial);

    const configure = (try xdg.Toplevel.Event.decode((try s.nextEvent()).?)).configure;
    try testing.expectEqual(@as(i32, 800), configure.width);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&states), configure.states);

    const surface_configure = try xdg.Surface.Event.decode((try s.nextEvent()).?);
    try xdg_surface.ackConfigure(s.requests(), surface_configure.configure.serial);

    try expectWords(&.{
        @backingInt(wm_base.id),     12 << 16 | 3, 77,
        @backingInt(xdg_surface.id), 12 << 16 | 4, 5,
    }, s.pending().bytes);
}

test "a destroyed object's id waits for delete_id" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    var buf: [64]u8 = undefined;
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 6);
    const region = try compositor.createRegion(s.requests());
    try region.destroy(s.requests());
    try testing.expectError(error.InvalidObject, region.add(s.requests(), 0, 0, 1, 1));

    const next = try compositor.createRegion(s.requests());
    try testing.expect(next.id != region.id);

    try s.feed(try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(region.id) }}));
    try testing.expectEqual(@as(?protocol.Message, null), try s.nextEvent());
    try testing.expectEqual(region.id, (try compositor.createRegion(s.requests())).id);
}

test "R4 known request rejects a mismatched receiver and rolls back a constructor" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const pending_before = try testing.allocator.dupe(u8, s.pending().bytes);
    defer testing.allocator.free(pending_before);
    try testing.expectError(error.InvalidObject, (wl.Region{ .id = registry.id, .stamp = registry.stamp }).add(s.requests(), 0, 0, 64, 32));
    try testing.expectError(error.InvalidObject, (wl.Compositor{ .id = registry.id, .stamp = registry.stamp }).createRegion(s.requests()));
    try testing.expectEqualSlices(u8, pending_before, s.pending().bytes);
    const compositor = try registry.bind(s.requests(), 7, wl.Compositor, 4);
    try testing.expectEqual(@as(u32, 3), @backingInt(compositor.id));
    try testing.expectEqual(@as(u32, 4), @backingInt((try compositor.createRegion(s.requests())).id));
}

test "R4 identity rejects old same-type region after numeric id reuse" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const old = try compositor.createRegion(s.requests());
    try old.destroy(s.requests());
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(old.id) }}));
    try testing.expectEqual(@as(?protocol.Message, null), try s.nextEvent());
    const fresh = try compositor.createRegion(s.requests());
    try testing.expectEqual(old.id, fresh.id);
    const before = s.queuedBytes();
    try testing.expectError(error.InvalidObject, old.add(s.requests(), 0, 0, 1, 1));
    try testing.expectEqual(before, s.queuedBytes());
    try fresh.add(s.requests(), 0, 0, 1, 1);
}

test "R4 identity rejects same numeric id from another connection" {
    var a: Session = try .init(testing.allocator);
    defer a.deinit();
    var b: Session = try .init(testing.allocator);
    defer b.deinit();
    const ra = try (wl.Display{ .id = .display, .stamp = (a.requests()).display().stamp }).getRegistry(a.requests());
    const rb = try (wl.Display{ .id = .display, .stamp = (b.requests()).display().stamp }).getRegistry(b.requests());
    const ca = try ra.bind(a.requests(), 1, wl.Compositor, 4);
    const cb = try rb.bind(b.requests(), 1, wl.Compositor, 4);
    const x = try ca.createRegion(a.requests());
    const y = try cb.createRegion(b.requests());
    try testing.expectEqual(x.id, y.id);
    const before = b.queuedBytes();
    try testing.expectError(error.InvalidObject, x.add(b.requests(), 0, 0, 1, 1));
    try testing.expectEqual(before, b.queuedBytes());
}

test "R4 identity rejects wrong connection object argument" {
    var a: Session = try .init(testing.allocator);
    defer a.deinit();
    var b: Session = try .init(testing.allocator);
    defer b.deinit();
    const ra = try (wl.Display{ .id = .display, .stamp = (a.requests()).display().stamp }).getRegistry(a.requests());
    const rb = try (wl.Display{ .id = .display, .stamp = (b.requests()).display().stamp }).getRegistry(b.requests());
    const ca = try ra.bind(a.requests(), 1, wl.Compositor, 4);
    const cb = try rb.bind(b.requests(), 1, wl.Compositor, 4);
    const x = try ca.createSurface(a.requests());
    const y = try cb.createSurface(b.requests());
    try testing.expectEqual(x.id, y.id);
    const wm = try rb.bind(b.requests(), 2, xdg.WmBase, 1);
    const before = b.queuedBytes();
    try testing.expectError(error.InvalidObject, wm.getXdgSurface(b.requests(), x));
    try testing.expectEqual(before, b.queuedBytes());
}

test "R4 unknown receiver cannot silently shift descriptor stream" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, @fromBackingInt(99), &wl.Registry.interface, 1, &.{.{ .uint = 7 }}));
    try s.receivedFd(42);
    try testing.expectError(error.InvalidMessage, s.nextEvent());
    try testing.expectEqualSlices(protocol.Fd, &.{42}, s.unreadFds());
}

test "R4 version of an incoming event is enforced" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = (s.requests()).display().stamp }).getRegistry(s.requests());
    const seat = try registry.bind(s.requests(), 1, wl.Seat, 1);
    var buf: [64]u8 = undefined;
    // wl_seat.name introduced at v2.
    try s.feed(try event(&buf, seat.id, &wl.Seat.interface, 1, &.{.{ .string = "unadmitted" }}));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
}

test "R4 exact reserved constructor rollback cannot release announced or replacement occurrence" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const first = try s.reserveChild(protocol.handle(compositor), &wl.Region.interface);
    try testing.expectEqual(@as(?u32, null), s.versionOf(first));
    try testing.expectError(error.InvalidObject, s.requestKnown(first, &wl.Region.interface, 0, &.{}));
    s.abortReservation(first);
    const second = try s.reserveChild(protocol.handle(compositor), &wl.Region.interface);
    try testing.expectEqual(first.id, second.id);
    try testing.expect(first.stamp != second.stamp);
    s.abortReservation(first);
    const before = s.queuedBytes();
    try testing.expectError(error.InvalidObject, s.requestKnown(protocol.handle(compositor), &wl.Compositor.interface, 1, &.{.{ .new_id = first }}));
    try testing.expectEqual(before, s.queuedBytes());
    try s.requestKnown(protocol.handle(compositor), &wl.Compositor.interface, 1, &.{.{ .new_id = second }});
    s.abortReservation(second);
    try testing.expectEqual(@as(?u32, @min(@as(u32, 4), wl.Region.interface.version)), s.versionOf(second));
    try testing.expectError(error.InvalidObject, s.requestKnown(protocol.handle(compositor), &wl.Compositor.interface, 1, &.{.{ .new_id = second }}));
}

test "R4 constructor rejects foreign reservation and wrong signature before publication" {
    var a: Session = try .init(testing.allocator);
    defer a.deinit();
    var b: Session = try .init(testing.allocator);
    defer b.deinit();
    const ra = try (wl.Display{ .id = .display, .stamp = a.display().stamp }).getRegistry(a.requests());
    const rb = try (wl.Display{ .id = .display, .stamp = b.display().stamp }).getRegistry(b.requests());
    const ca = try ra.bind(a.requests(), 1, wl.Compositor, 4);
    const cb = try rb.bind(b.requests(), 1, wl.Compositor, 4);
    const x = try a.reserveChild(protocol.handle(ca), &wl.Region.interface);
    const y = try b.reserveChild(protocol.handle(cb), &wl.Region.interface);
    try testing.expectEqual(x.id, y.id);
    const before = b.queuedBytes();
    b.abortReservation(x);
    try testing.expectError(error.InvalidObject, b.requestKnown(protocol.handle(cb), &wl.Compositor.interface, 1, &.{.{ .new_id = x }}));
    try testing.expectError(error.InvalidObject, b.requestKnown(protocol.handle(cb), &wl.Compositor.interface, 0, &.{.{ .new_id = y }}));
    try testing.expectError(error.InvalidArgument, b.requestKnown(protocol.handle(rb), &wl.Registry.interface, 0, &.{
        .{ .uint = 1 }, .{ .string = "wl_surface" }, .{ .uint = 1 }, .{ .new_id = y },
    }));
    try testing.expectEqual(before, b.queuedBytes());
    try b.requestKnown(protocol.handle(cb), &wl.Compositor.interface, 1, &.{.{ .new_id = y }});
    a.abortReservation(x);
}

test "R4 failed generated constructor under bounded queue retires only its reservation" {
    var s = try Session.initWithLimits(testing.allocator, .{ .outgoing_bytes = 63, .client_slots = 5 });
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const before = s.queuedBytes();
    // The admitted queue leaves insufficient space for the constructor.
    try testing.expectError(error.CapacityExceeded, compositor.createRegion(s.requests()));
    try testing.expectEqual(before, s.queuedBytes());
    s.consumed(s.queuedBytes(), 0);
    const region = try compositor.createRegion(s.requests());
    try testing.expectEqual(@as(u32, 3 + 1), @backingInt(region.id));
}

test "R4 stale and foreign object arguments are rejected even at direct checked request boundary" {
    var a: Session = try .init(testing.allocator);
    defer a.deinit();
    var b: Session = try .init(testing.allocator);
    defer b.deinit();
    const ra = try (wl.Display{ .id = .display, .stamp = a.display().stamp }).getRegistry(a.requests());
    const rb = try (wl.Display{ .id = .display, .stamp = b.display().stamp }).getRegistry(b.requests());
    const ca = try ra.bind(a.requests(), 1, wl.Compositor, 4);
    const cb = try rb.bind(b.requests(), 1, wl.Compositor, 4);
    const sa = try ca.createSurface(a.requests());
    const sb = try cb.createSurface(b.requests());
    const xa = try ra.bind(a.requests(), 2, xdg.WmBase, 1);
    const xb = try rb.bind(b.requests(), 2, xdg.WmBase, 1);
    try testing.expectEqual(xa.id, xb.id);
    try testing.expectEqual(sa.id, sb.id);
    const reserved = try b.reserveChild(protocol.handle(xb), &xdg.Surface.interface);
    defer b.abortReservation(reserved);
    const before = b.queuedBytes();
    try testing.expectError(error.InvalidObject, b.requestKnown(protocol.handle(xb), &xdg.WmBase.interface, 2, &.{ .{ .new_id = reserved }, .{ .object = protocol.handle(sa) } }));
    try testing.expectError(error.InvalidObject, b.requestKnown(protocol.handle(xb), &xdg.WmBase.interface, 2, &.{ .{ .new_id = reserved }, .{ .object = protocol.handle(cb) } }));
    try testing.expectEqual(before, b.queuedBytes());
    try sb.destroy(b.requests());
    var buf: [64]u8 = undefined;
    try b.feed(try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(sb.id) }}));
    try testing.expectEqual(@as(?protocol.Message, null), try b.nextEvent());
    const fresh = try cb.createSurface(b.requests());
    try testing.expectEqual(sb.id, fresh.id);
    try testing.expectError(error.InvalidObject, b.requestKnown(protocol.handle(xb), &xdg.WmBase.interface, 2, &.{ .{ .new_id = reserved }, .{ .object = protocol.handle(sb) } }));
    try b.requestKnown(protocol.handle(xb), &xdg.WmBase.interface, 2, &.{ .{ .new_id = reserved }, .{ .object = protocol.handle(fresh) } });
}

test "R4 decoded event argument retains exact occurrence after reuse and rejects wrong interface" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const surface = try compositor.createSurface(s.requests());
    const output = try registry.bind(s.requests(), 2, wl.Output, 3);
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, surface.id, &wl.Surface.interface, 0, &.{.{ .object = output.id }}));
    const message = (try s.nextEvent()).?;
    try testing.expectError(error.InvalidObject, wl.Keyboard.Event.decode(message));
    const enter = (try wl.Surface.Event.decode(message)).enter;
    try testing.expectEqual(output.stamp, enter.output.stamp);
    try output.release(s.requests());
    try s.feed(try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(output.id) }}));
    try testing.expectEqual(@as(?protocol.Message, null), try s.nextEvent());
    const replacement = try registry.bind(s.requests(), 3, wl.Output, 3);
    try testing.expectEqual(output.id, replacement.id);
    try testing.expectError(error.InvalidObject, enter.output.release(s.requests()));
    try s.feed(try event(&buf, surface.id, &wl.Surface.interface, 0, &.{.{ .object = compositor.id }}));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
}

test "R4 events for reserved occurrences are rejected before publication" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const pending = try s.reserve(&wl.Callback.interface, 1);
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, pending.id, &wl.Callback.interface, 0, &.{.{ .uint = 1 }}));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
    s.abortReservation(pending);
}

test "R4 generated constructor OOM releases only its own reservation" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var s = try Session.init(failing.allocator());
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const old = try s.reserveChild(protocol.handle(compositor), &wl.Region.interface);
    s.abortReservation(old);
    s.consumed(s.queuedBytes(), 0);
    // The next constructor reuses a free slot, but cannot reserve wire bytes.
    s.out.clearAndFree(failing.allocator());
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, compositor.createRegion(s.requests()));
    try testing.expectEqual(@as(usize, 0), s.queuedBytes());
    try testing.expect(s.objects.get(old.id) == null);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    const region = try compositor.createRegion(s.requests());
    try testing.expectEqual(old.id, region.id);
    try testing.expect(old.stamp != region.stamp);
    s.abortReservation(old);
    try region.add(s.requests(), 0, 0, 1, 1);
}

test "R4 zombie object argument carries dead occurrence until delete_id" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const surface = try compositor.createSurface(s.requests());
    const output = try registry.bind(s.requests(), 2, wl.Output, 3);
    try output.release(s.requests());
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, surface.id, &wl.Surface.interface, 1, &.{.{ .object = output.id }}));
    const leave = (try wl.Surface.Event.decode((try s.nextEvent()).?)).leave;
    try testing.expectEqual(output.stamp, leave.output.stamp);
    try testing.expectError(error.InvalidObject, leave.output.release(s.requests()));
    try s.feed(try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(output.id) }}));
    try testing.expectEqual(@as(?protocol.Message, null), try s.nextEvent());
    try s.feed(try event(&buf, surface.id, &wl.Surface.interface, 1, &.{.{ .object = output.id }}));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
}

test "R4 duplicate delete_id cannot retire a vacant slot twice" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s.requests());
    const compositor = try registry.bind(s.requests(), 1, wl.Compositor, 4);
    const region = try compositor.createRegion(s.requests());
    try region.destroy(s.requests());
    var buf: [64]u8 = undefined;
    const deletion = try event(&buf, .display, &wl.Display.interface, 1, &.{.{ .uint = @backingInt(region.id) }});
    try s.feed(deletion);
    try testing.expectEqual(@as(?protocol.Message, null), try s.nextEvent());
    try s.feed(deletion);
    try testing.expectError(error.InvalidMessage, s.nextEvent());
    try testing.expectError(error.SessionFailed, compositor.createRegion(s.requests()));
}

test "server request decodes nullable wire object and checks negotiated version" {
    var bytes: [32]u8 = undefined;
    const args = [_]protocol.Arg{ .{ .object = .null }, .{ .int = -2 }, .{ .int = 3 } };
    const size = try wire.encodedSize(wl.Surface.interface.requests[1].args, &args);
    wire.encode(bytes[0..size], @fromBackingInt(@intCast(5)), 1, &args);
    const request = try wl.Surface.Request.decode(1, 1, bytes[wire.header_size..size], &.{});
    try testing.expectEqual(protocol.ObjectId.null, request.attach.buffer);
    try testing.expectEqual(@as(i32, -2), request.attach.x);
    try testing.expectEqual(@as(i32, 3), request.attach.y);
    try testing.expectError(error.InvalidMessage, wl.Surface.Request.decode(1, 1, bytes[wire.header_size .. size - 4], &.{}));
    try testing.expectError(error.InvalidOpcode, wl.Surface.Request.decode(65535, 1, &.{}, &.{}));
    // damage_buffer is since version 4.
    try testing.expectError(error.UnsupportedVersion, wl.Surface.Request.decode(9, 3, &.{}, &.{}));
    try testing.expectError(error.UnsupportedVersion, wl.Surface.Request.decode(1, 0, bytes[wire.header_size..size], &.{}));
}

test "server request preserves descriptor and typed enum without taking ownership" {
    var bytes: [40]u8 = undefined;
    const args = [_]protocol.Arg{ .{ .new_id = @fromBackingInt(@intCast(7)) }, .{ .fd = 42 }, .{ .int = 8192 } };
    const size = try wire.encodedSize(wl.Shm.interface.requests[0].args, &args);
    wire.encode(bytes[0..size], @fromBackingInt(@intCast(4)), 0, &args);
    const request = try wl.Shm.Request.decode(0, 1, bytes[wire.header_size..size], &.{42});
    try testing.expectEqual(@as(protocol.ObjectId, @fromBackingInt(@intCast(7))), request.create_pool.id);
    try testing.expectEqual(@as(protocol.Fd, 42), request.create_pool.fd);
    try testing.expectEqual(@as(i32, 8192), request.create_pool.size);
    try testing.expectError(error.InvalidMessage, wl.Shm.Request.decode(0, 1, bytes[wire.header_size..size], &.{}));
    try testing.expectError(error.InvalidMessage, wl.Shm.Request.decode(0, 1, bytes[wire.header_size..size], &.{ 42, 43 }));
    const buffer_args = [_]protocol.Arg{ .{ .new_id = @fromBackingInt(@intCast(8)) }, .{ .int = 0 }, .{ .int = 32 }, .{ .int = 16 }, .{ .int = 128 }, .{ .uint = @backingInt(wl.Shm.Format.xrgb8888) } };
    const buffer_size = try wire.encodedSize(wl.ShmPool.interface.requests[0].args, &buffer_args);
    wire.encode(bytes[0..buffer_size], @fromBackingInt(@intCast(7)), 0, &buffer_args);
    const decoded = try wl.ShmPool.Request.decode(0, 1, bytes[wire.header_size..buffer_size], &.{});
    try testing.expectEqual(wl.Shm.Format.xrgb8888, decoded.create_buffer.format);
    try testing.expectEqual(@as(i32, 128), decoded.create_buffer.stride);
}
