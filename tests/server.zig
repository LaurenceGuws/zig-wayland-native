//! Actual private socketpair qualification of the experimental server.
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const protocol = @import("protocol");
const server = @import("server");
const client = @import("client");
const wl = @import("wayland-protocols").wl;
const Connection = client.Connection;
const equal = testing.expectEqual;
const expect = testing.expect;

fn pair() ![2]i32 {
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    return fds;
}

const Trace = struct {
    globals: usize = 0,
    name: u32 = 0,
    callback: u32 = 0,
    done: usize = 0,

    fn registry(t: *Trace, _: *Connection, _: wl.Registry, event: wl.Registry.Event) !void {
        switch (event) {
            .global => |g| {
                try equal(@as(u32, 1), g.version);
                try testing.expectEqualStrings("wl_fixes", g.interface);
                t.name = g.name;
                t.globals += 1;
            },
            else => return error.UnexpectedEvent,
        }
    }

    fn sync(t: *Trace, _: *Connection, _: wl.Callback, event: wl.Callback.Event) !void {
        t.callback = event.done.callback_data;
        t.done += 1;
    }
};

fn pump(peer: *server.Peer, conn: *Connection) !void {
    try conn.flush();
    for (0..16) |_| {
        try peer.turn();
        _ = try conn.readSome();
        _ = try conn.dispatchPending();
    }
}

test "actual typed client registry bind sync destruction and callback ID reuse" {
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1]);
    defer peer.close();
    try equal(@as(i32, -1), fds[1]);
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    const registry = try display.getRegistry(s);
    var trace: Trace = .{};
    try conn.setListener(registry, &trace, Trace.registry);
    const first = try display.sync(s);
    try conn.setListener(first, &trace, Trace.sync);
    try pump(&peer, conn);
    try equal(@as(usize, 1), trace.globals);
    try equal(@as(usize, 1), trace.done);
    try equal(@as(u32, 1), trace.callback);
    const second = try display.sync(s);
    try equal(first.id, second.id);
    try expect(first.stamp != second.stamp);
    try conn.setListener(second, &trace, Trace.sync);
    const fixes = try registry.bind(s, trace.name, wl.Fixes, 1);
    try pump(&peer, conn);
    try equal(@as(usize, 2), trace.done);
    try equal(@as(u32, 2), trace.callback);
    try fixes.destroy(s);
    try pump(&peer, conn);
    const fresh = try registry.bind(s, trace.name, wl.Fixes, 1);
    try expect(fresh.stamp != fixes.stamp);
    try fresh.destroy(s);
    try pump(&peer, conn);
}

test "independent peers and explicit registry/global error" {
    var a = try pair();
    var b = try pair();
    var pa = try server.Peer.adopt(&a[1]);
    defer pa.close();
    var pb = try server.Peer.adopt(&b[1]);
    defer pb.close();
    const ca = try client.TestOwner.fromFd(testing.allocator, testing.io, a[0]);
    defer ca.deinit();
    const cb = try client.TestOwner.fromFd(testing.allocator, testing.io, b[0]);
    defer cb.deinit();
    const sa = ca.conn.requests();
    const sb = cb.conn.requests();
    const da: wl.Display = .{ .id = .display, .stamp = sa.display().stamp };
    const db: wl.Display = .{ .id = .display, .stamp = sb.display().stamp };
    const registry = try da.getRegistry(sa);
    var trace: Trace = .{};
    try ca.conn.setListener(registry, &trace, Trace.registry);
    try pump(&pa, ca.conn);
    _ = try registry.bind(sa, trace.name + 1, wl.Fixes, 1);
    try ca.conn.flush();
    try pa.turn();
    try pa.turn();
    _ = try ca.conn.readSome();
    try testing.expectError(error.ProtocolError, ca.conn.dispatchPending());
    const fault = ca.conn.protocolError().?;
    try equal(registry.id, fault.object);
    try equal(@as(u32, 0), fault.code);
    try expect(pa.fd == -1);

    const callback = try db.sync(sb);
    try cb.conn.setListener(callback, &trace, Trace.sync);
    try pump(&pb, cb.conn);
    try equal(@as(u32, 1), trace.callback);
    try expect(pb.fd >= 0);
}

fn write(fd: i32, bytes: []const u8) !void {
    try equal(bytes.len, linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0));
}

test "fragmented ordinary sync and disconnect" {
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1]);
    defer peer.close();
    defer if (fds[0] >= 0) {
        _ = linux.close(fds[0]);
    };
    var message: [12]u8 = undefined;
    protocol.wire.encode(&message, .display, 0, &.{.{ .new_id = @fromBackingInt(@intCast(2)) }});
    try write(fds[0], message[0..5]);
    try peer.turn();
    try expect(!peer.writable());
    try write(fds[0], message[5..]);
    try peer.turn();
    try expect(peer.writable());
    try peer.turn();
    var events: [24]u8 = undefined;
    try equal(events.len, linux.recvfrom(fds[0], &events, events.len, linux.MSG.DONTWAIT, null, null));
    try equal(@as(protocol.ObjectId, @fromBackingInt(@intCast(2))), protocol.wire.Header.decode(events[0..8]).object);
    try equal(protocol.ObjectId.display, protocol.wire.Header.decode(events[12..20]).object);
    _ = linux.close(fds[0]);
    fds[0] = -1;
    try testing.expectError(error.ConnectionClosed, peer.turn());
    try equal(@as(i32, -1), peer.fd);
}

test "ordinary invalid header size terminates only that peer" {
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1]);
    defer peer.close();
    defer _ = linux.close(fds[0]);
    var message: [8]u8 = undefined;
    (protocol.wire.Header{ .object = .display, .opcode = 0, .size = 4 }).encode(&message);
    try write(fds[0], &message);
    try peer.turn();
    try expect(peer.writable() and peer.terminal);
    try peer.turn();
    try equal(@as(i32, -1), peer.fd);
    var reply: [256]u8 = undefined;
    const got = linux.recvfrom(fds[0], &reply, reply.len, linux.MSG.DONTWAIT, null, null);
    try expect(got >= 8 and got <= reply.len);
    try equal(@as(u16, 0), protocol.wire.Header.decode(reply[0..8]).opcode);
}

test "unsupported SCM_RIGHTS receipt closes exact transferred descriptor" {
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1]);
    defer peer.close();
    defer _ = linux.close(fds[0]);
    var pipe: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer _ = linux.close(pipe[0]);
    defer if (pipe[1] >= 0) {
        _ = linux.close(pipe[1]);
    };
    var msg_bytes: [12]u8 = undefined;
    protocol.wire.encode(&msg_bytes, .display, 0, &.{.{ .new_id = @fromBackingInt(@intCast(2)) }});
    var control: [std.mem.alignForward(usize, @sizeOf(linux.cmsghdr) + @sizeOf(i32), @alignOf(linux.cmsghdr))]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    const header: *linux.cmsghdr = @ptrCast(&control);
    header.* = .{ .len = @sizeOf(linux.cmsghdr) + @sizeOf(i32), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(control[@sizeOf(linux.cmsghdr)..][0..@sizeOf(i32)], std.mem.asBytes(&pipe[1]));
    var iov = [_]std.posix.iovec_const{.{ .base = &msg_bytes, .len = msg_bytes.len }};
    const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    try equal(msg_bytes.len, linux.sendmsg(fds[0], &msg, linux.MSG.NOSIGNAL));
    _ = linux.close(pipe[1]);
    pipe[1] = -1;
    var byte: [1]u8 = undefined;
    // A queued transferred write endpoint prevents EOF until received/closed.
    try equal(linux.E.AGAIN, linux.errno(linux.read(pipe[0], &byte, 1)));
    try peer.turn();
    try equal(@as(usize, 0), linux.read(pipe[0], &byte, 1));
    try expect(peer.terminal and peer.writable());
    try peer.turn();
    try equal(@as(i32, -1), peer.fd);
}

test "duplicate live registry ID is refused before replacement" {
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1]);
    defer peer.close();
    defer _ = linux.close(fds[0]);
    // Two ordinary registry requests for the same still-live object.
    var request: [12]u8 = undefined;
    protocol.wire.encode(&request, .display, 1, &.{.{ .new_id = @fromBackingInt(@intCast(2)) }});
    try write(fds[0], &request);
    try peer.turn();
    try peer.turn();
    var reply: [256]u8 = undefined;
    const received = linux.recvfrom(fds[0], &reply, reply.len, linux.MSG.DONTWAIT, null, null);
    try expect(received >= 8 and received <= reply.len);
    try equal(@as(protocol.ObjectId, @fromBackingInt(@intCast(2))), protocol.wire.Header.decode(reply[0..8]).object);
    try write(fds[0], &request);
    try peer.turn();
    try expect(peer.terminal and peer.writable());
    try peer.turn();
    const failure = linux.recvfrom(fds[0], &reply, reply.len, linux.MSG.DONTWAIT, null, null);
    try expect(failure >= 8 and failure <= reply.len);
    const h = protocol.wire.Header.decode(reply[0..8]);
    try equal(protocol.ObjectId.display, h.object);
    try equal(@as(u16, 0), h.opcode);
    var args: [3]protocol.Arg = undefined;
    try protocol.wire.decodeArgs(reply[8..h.size], protocol.core.display.events[0].args, &.{}, &args);
    try equal(@as(u32, 0), args[1].uint);
    try equal(@as(i32, -1), peer.fd);
}
