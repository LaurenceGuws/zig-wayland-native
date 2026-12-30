//! Actual private socketpair qualification of the experimental server.
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const protocol = @import("protocol");
const server = @import("server");
const Fixture = @import("server_fixture.zig");
const client = @import("client");
const wl = @import("wayland-protocols").wl;
const xdg = @import("wayland-protocols").xdg;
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
    shm_name: u32 = 0,
    compositor_name: u32 = 0,
    callback: u32 = 0,
    done: usize = 0,

    fn registry(t: *Trace, _: *Connection, _: wl.Registry, event: wl.Registry.Event) !void {
        switch (event) {
            .global => |g| {
                try equal(@as(u32, 1), g.version);
                if (std.mem.eql(u8, g.interface, "wl_fixes")) {
                    t.name = g.name;
                    t.globals += 1;
                } else if (std.mem.eql(u8, g.interface, "wl_shm")) {
                    t.shm_name = g.name;
                } else if (std.mem.eql(u8, g.interface, "wl_compositor")) {
                    t.compositor_name = g.name;
                } else return error.UnexpectedGlobal;
            },
            else => return error.UnexpectedEvent,
        }
    }

    fn sync(t: *Trace, _: *Connection, _: wl.Callback, event: wl.Callback.Event) !void {
        t.callback = event.done.callback_data;
        t.done += 1;
    }
};

const pump = Fixture.pump;

test "actual typed client registry bind sync destruction and callback ID reuse" {
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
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
    const original_registry = peer.resource(registry.id).?;
    try equal(&wl.Registry.interface, original_registry.interface);
    try equal(@as(u32, 1), original_registry.version);
    try expect(peer.resource(first.id) == null);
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
    try fresh.destroyRegistry(s, registry);
    try testing.expectError(error.InvalidObject, registry.bind(s, trace.name, wl.Fixes, 1));
    // The argument is already retired locally, but its numeric ID is not
    // reusable until the actual ordered delete_id crosses the socket.
    const before_delete = try display.getRegistry(s);
    try expect(before_delete.id != registry.id);
    try pump(&peer, conn);
    const new_registry = try display.getRegistry(s);
    try equal(registry.id, new_registry.id);
    try expect(registry.stamp != new_registry.stamp);
    try conn.setListener(new_registry, &trace, Trace.registry);
    try pump(&peer, conn);
    try equal(@as(usize, 2), trace.globals);
    const replacement = peer.resource(new_registry.id).?;
    try equal(original_registry.interface, replacement.interface);
    try equal(original_registry.version, replacement.version);
    try expect(original_registry.stamp != replacement.stamp);
    try fresh.destroyRegistry(s, before_delete);
    try fresh.destroyRegistry(s, new_registry);
    try fresh.destroy(s);
    try pump(&peer, conn);
}

test "independent peers and explicit registry/global error" {
    var sequence: server.DisplaySequence = .{};
    var a = try pair();
    var b = try pair();
    var pa = try server.Peer.adopt(&a[1], std.testing.allocator, &sequence, .{});
    defer pa.close();
    var pb = try server.Peer.adopt(&b[1], std.testing.allocator, &sequence, .{});
    defer pb.close();
    const Shared = struct {
        fn request(_: *server.Peer, _: protocol.ObjectId, _: wl.Shm.Request) !void {
            return error.UnexpectedRequest;
        }
    };
    const global = server.Global.init(9, wl.Shm, 1, null, .{ .request = Shared.request });
    try pa.registerGlobal(global);
    try pb.registerGlobal(global);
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
    const other_registry = try db.getRegistry(sb);
    var other_trace: Trace = .{};
    try cb.conn.setListener(other_registry, &other_trace, Trace.registry);
    try pump(&pb, cb.conn);
    const a_ref = pa.resolve(registry.id, wl.Registry).?;
    const b_ref = pb.resolve(other_registry.id, wl.Registry).?;
    try equal(a_ref.id, b_ref.id);
    try equal(@as(u32, 9), trace.shm_name);
    try equal(trace.shm_name, other_trace.shm_name);
    try expect(a_ref.stamp != b_ref.stamp);
    try expect(pa.resolve(registry.id, wl.Callback) == null);
    try testing.expectError(error.InvalidResource, a_ref.sendGlobalRemove(&pb, other_trace.name));
    try pump(&pb, cb.conn);
    try equal(@as(usize, 1), other_trace.globals);
    const first_sync = try da.sync(sa);
    try ca.conn.setListener(first_sync, &trace, Trace.sync);
    try pump(&pa, ca.conn);
    try equal(@as(u32, 1), trace.callback);
    // zig-audit: acknowledge discard
    // reason: The existing unknown-global witness checks the terminal protocol receipt, not a live newly reserved client handle.
    _ = try registry.bind(sa, trace.name + 1, wl.Fixes, 1);
    try ca.conn.flush();
    try pa.turn();
    try pa.turn();
    try expect(try ca.conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, ca.conn.dispatchPending());
    const fault = ca.conn.protocolError().?;
    try equal(registry.id, fault.object);
    try equal(@as(u32, 0), fault.code);
    try expect(pa.fd == -1);

    const callback = try db.sync(sb);
    try cb.conn.setListener(callback, &trace, Trace.sync);
    try pump(&pb, cb.conn);
    try equal(@as(u32, 2), trace.callback);
    try expect(pb.fd >= 0);
}

fn write(fd: i32, bytes: []const u8) !void {
    try equal(bytes.len, linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0));
}

test "fragmented ordinary sync and disconnect" {
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    defer if (fds[0] >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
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
    const close_status = linux.errno(linux.close(fds[0]));
    fds[0] = -1;
    try equal(linux.E.SUCCESS, close_status);
    try testing.expectError(error.ConnectionClosed, peer.turn());
    try equal(@as(i32, -1), peer.fd);
}

test "ordinary invalid header size terminates only that peer" {
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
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

fn sendRight(fd: i32, bytes: []const u8, right: i32) !void {
    var control: [std.mem.alignForward(usize, @sizeOf(linux.cmsghdr) + @sizeOf(i32), @alignOf(linux.cmsghdr))]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    // zig-audit: acknowledge ptr_cast
    // reason: Construct the actual Linux rights header in the explicitly aligned local fixture control buffer.
    const header: *linux.cmsghdr = @ptrCast(&control);
    header.* = .{ .len = @sizeOf(linux.cmsghdr) + @sizeOf(i32), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(control[@sizeOf(linux.cmsghdr)..][0..@sizeOf(i32)], std.mem.asBytes(&right));
    var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    try equal(bytes.len, linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL));
}

test "unsupported SCM_RIGHTS receipt closes exact transferred descriptor" {
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
    defer _ = linux.close(fds[0]);
    var pipe: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    // zig-audit: acknowledge discard
    // reason: Retire the test-retained read endpoint after checking exact peer descriptor transfer or retirement.
    defer _ = linux.close(pipe[0]);
    defer if (pipe[1] >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(pipe[1]);
    };
    var msg_bytes: [12]u8 = undefined;
    protocol.wire.encode(&msg_bytes, .display, 0, &.{.{ .new_id = @fromBackingInt(@intCast(2)) }});
    try sendRight(fds[0], &msg_bytes, pipe[1]);
    const close_status = linux.errno(linux.close(pipe[1]));
    pipe[1] = -1;
    try equal(linux.E.SUCCESS, close_status);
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
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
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

fn backing(size: usize) !i32 {
    const rc = linux.memfd_create("private-shm-pool-test", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.Memfd;
    const fd: i32 = @intCast(rc);
    // zig-audit: acknowledge discard
    // reason: The local backing was created but its size setup failed before transfer; retire it once.
    errdefer _ = linux.close(fd);
    try equal(@as(usize, 0), linux.ftruncate(fd, @intCast(size)));
    return fd;
}

/// The test borrows only kernel identity, never reads the mapped bytes.
const PoolWitness = struct {
    fd: i32,
    address: [*]u8,
    fn get(fixture: *const Fixture, id: protocol.ObjectId) !PoolWitness {
        for (fixture.pools) |slot| if (slot != null and slot.?.id == id) {
            return .{ .fd = slot.?.fd, .address = slot.?.memory.ptr };
        };
        return error.MissingPool;
    }
    fn live(w: PoolWitness) !void {
        const flags = linux.fcntl(w.fd, linux.F.GETFD, 0);
        try equal(linux.E.SUCCESS, linux.errno(flags));
        try expect(flags & linux.FD_CLOEXEC != 0);
        var page: [1]u8 = undefined;
        try equal(linux.E.SUCCESS, linux.errno(linux.mincore(w.address, 1, &page)));
    }
    fn retired(w: PoolWitness) !void {
        try equal(linux.E.BADF, linux.errno(linux.fcntl(w.fd, linux.F.GETFD, 0)));
        var page: [1]u8 = undefined;
        try equal(linux.E.NOMEM, linux.errno(linux.mincore(w.address, 1, &page)));
    }
};

fn shmBind(peer: *server.Peer, conn: *Connection) !wl.Shm {
    const s = conn.requests();
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    const registry = try display.getRegistry(s);
    var trace: Trace = .{};
    try conn.setListener(registry, &trace, Trace.registry);
    try pump(peer, conn);
    try expect(trace.shm_name != 0);
    try conn.clearListener(registry);
    const shm = try registry.bind(s, trace.shm_name, wl.Shm, 1);
    const Formats = struct {
        count: usize = 0,
        fn event(f: *@This(), _: *Connection, _: wl.Shm, value: wl.Shm.Event) !void {
            const wanted = [_]wl.Shm.Format{ .argb8888, .xrgb8888 };
            try expect(f.count < wanted.len);
            try equal(wanted[f.count], value.format.format);
            f.count += 1;
        }
    };
    var formats: Formats = .{};
    try conn.setListener(shm, &formats, Formats.event);
    try pump(peer, conn);
    try equal(@as(usize, 2), formats.count);
    try conn.clearListener(shm);
    return shm;
}

test "typed pool accepts duplicate and move in order, resizes, retires and disconnects" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    var owner: ?*client.TestOwner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer if (owner) |value| value.deinit();
    const conn = owner.?.conn;
    const shm = try shmBind(peer, conn);
    const original = try backing(8192);
    // zig-audit: acknowledge discard
    // reason: The original backing remains fixture-owned while requests duplicate it; retire that original once after the scenario.
    defer _ = linux.close(original);
    var transferred = try backing(4096);
    defer if (transferred >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(transferred);
    };
    const s = conn.requests();
    // The descriptor-bearing requests are batched with an ordinary sync.
    const first = try shm.createPool(s, .{ .duplicate = original }, 4096);
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    var trace: Trace = .{};
    const callback = try display.sync(s);
    try conn.setListener(callback, &trace, Trace.sync);
    const second = try shm.createPool(s, .{ .move = &transferred }, 4096);
    try equal(@as(i32, -1), transferred);
    try pump(peer, conn);
    try equal(@as(usize, 1), trace.done);
    try equal(@as(?usize, 4096), fixture.poolSize(first.id));
    try equal(@as(?usize, 4096), fixture.poolSize(second.id));
    const a = try PoolWitness.get(&fixture, first.id);
    const b = try PoolWitness.get(&fixture, second.id);
    try expect(a.fd != b.fd and a.fd != original);
    try a.live();
    try b.live();
    try equal(@as(usize, 0), peer.incoming_fd_count);

    try first.resize(s, 8192);
    try conn.flush();
    try peer.turn();
    try equal(@as(?usize, 8192), fixture.poolSize(first.id));
    const resized = try PoolWitness.get(&fixture, first.id);
    try equal(a.fd, resized.fd);
    try expect(a.address != resized.address);
    var page: [1]u8 = undefined;
    try equal(linux.E.NOMEM, linux.errno(linux.mincore(a.address, 1, &page)));
    try resized.live();

    try first.destroy(s);
    try conn.flush();
    try peer.turn();
    try equal(@as(?usize, null), fixture.poolSize(first.id));
    try resized.retired();
    try b.live();
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
    try pump(peer, conn);
    // No destroy request for the second pool: disconnect retires its mapping
    // and descriptor once, independently from the first pool's lifecycle.
    owner.?.deinit();
    owner = null;
    try testing.expectError(error.ConnectionClosed, peer.turn());
    try b.retired();
}

test "non-regular backing is refused and transferred pipe endpoint closes" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    var pipe: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    // zig-audit: acknowledge discard
    // reason: Retire the test-retained read endpoint after checking exact peer descriptor transfer or retirement.
    defer _ = linux.close(pipe[0]);
    defer if (pipe[1] >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(pipe[1]);
    };
    const pool = try shm.createPool(conn.requests(), .{ .move = &pipe[1] }, 4096);
    try conn.flush();
    try equal(@as(i32, -1), pipe[1]);
    var byte: [1]u8 = undefined;
    try equal(linux.E.AGAIN, linux.errno(linux.read(pipe[0], &byte, 1)));
    try peer.turn();
    try equal(@as(usize, 0), linux.read(pipe[0], &byte, 1));
    try equal(@as(?usize, null), fixture.poolSize(pool.id));
    try peer.turn();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(shm.id, conn.protocolError().?.object);
    try equal(@as(u32, 2), conn.protocolError().?.code);
}

test "undersized pool backing refuses actual typed request" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    var fd = try backing(4096);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fd);
    };
    const pool = try shm.createPool(conn.requests(), .{ .move = &fd }, 8192);
    try equal(@as(i32, -1), fd);
    try conn.flush();
    try peer.turn();
    try equal(@as(?usize, null), fixture.poolSize(pool.id));
    try equal(@as(usize, 0), peer.incoming_fd_count);
    try peer.turn();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(u32, 2), conn.protocolError().?.code);
}

test "fragmented pool request retains queued FD until complete request" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
    defer _ = linux.close(fds[0]);
    var request: [128]u8 = undefined;
    const registry: protocol.ObjectId = @fromBackingInt(@intCast(2));
    const shm: protocol.ObjectId = @fromBackingInt(@intCast(3));
    const pool: protocol.ObjectId = @fromBackingInt(@intCast(4));
    protocol.wire.encode(request[0..12], .display, 1, &.{.{ .new_id = registry }});
    try write(fds[0], request[0..12]);
    try peer.turn();
    try peer.turn();
    var reply: [256]u8 = undefined;
    const received = linux.recvfrom(fds[0], &reply, reply.len, linux.MSG.DONTWAIT, null, null);
    try expect(received >= 8 and received <= reply.len);
    const bind_args: []const protocol.Arg = &.{ .{ .uint = 2 }, .{ .string = "wl_shm" }, .{ .uint = 1 }, .{ .new_id = shm } };
    const bind_size = try protocol.wire.encodedSize(protocol.core.registry.requests[0].args, bind_args);
    protocol.wire.encode(request[0..bind_size], registry, 0, bind_args);
    try write(fds[0], request[0..bind_size]);
    try peer.turn();
    try peer.turn();
    try equal(@as(usize, 24), linux.recvfrom(fds[0], &reply, reply.len, linux.MSG.DONTWAIT, null, null));

    var original = try backing(4096);
    defer if (original >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(original);
    };
    const pool_args: []const protocol.Arg = &.{ .{ .new_id = pool }, .{ .fd = original }, .{ .int = 4096 } };
    const pool_size = try protocol.wire.encodedSize(wl.Shm.interface.requests[0].args, pool_args);
    protocol.wire.encode(request[0..pool_size], shm, 0, pool_args);
    try sendRight(fds[0], request[0..5], original);
    const close_status = linux.errno(linux.close(original));
    original = -1;
    try equal(linux.E.SUCCESS, close_status);
    try peer.turn();
    try equal(@as(usize, 1), peer.incoming_fd_count);
    try equal(@as(?usize, null), fixture.poolSize(pool));
    const queued = peer.incoming_fds[0];
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(queued, linux.F.GETFD, 0)));
    try write(fds[0], request[5..pool_size]);
    try peer.turn();
    try equal(@as(usize, 0), peer.incoming_fd_count);
    try equal(@as(?usize, 4096), fixture.poolSize(pool));
    const witness = try PoolWitness.get(&fixture, pool);
    try equal(queued, witness.fd);
    try witness.live();
    peer.close();
    try witness.retired();
}

test "malformed fragmented request closes queued descriptor before fatal reply" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
    defer _ = linux.close(fds[0]);
    var pipe: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    // zig-audit: acknowledge discard
    // reason: Retire the test-retained read endpoint after checking exact peer descriptor transfer or retirement.
    defer _ = linux.close(pipe[0]);
    defer if (pipe[1] >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(pipe[1]);
    };
    var message: [8]u8 = undefined;
    (protocol.wire.Header{ .object = .display, .opcode = 0, .size = 4 }).encode(&message);
    try sendRight(fds[0], message[0..5], pipe[1]);
    const close_status = linux.errno(linux.close(pipe[1]));
    pipe[1] = -1;
    try equal(linux.E.SUCCESS, close_status);
    try peer.turn();
    try equal(@as(usize, 1), peer.incoming_fd_count);
    var byte: [1]u8 = undefined;
    try equal(linux.E.AGAIN, linux.errno(linux.read(pipe[0], &byte, 1)));
    try write(fds[0], message[5..]);
    try peer.turn();
    try expect(peer.terminal);
    try equal(@as(usize, 0), peer.incoming_fd_count);
    try equal(@as(usize, 0), linux.read(pipe[0], &byte, 1));
    try peer.turn();
    try equal(@as(i32, -1), peer.fd);
}

test "pool capacity refusal retires every exact existing pool" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    const original = try backing(4096);
    // zig-audit: acknowledge discard
    // reason: The original backing remains fixture-owned while requests duplicate it; retire that original once after the scenario.
    defer _ = linux.close(original);
    var pools: [Fixture.pool_limit]wl.ShmPool = undefined;
    for (&pools) |*pool| pool.* = try shm.createPool(conn.requests(), .{ .duplicate = original }, 4096);
    try pump(peer, conn);
    var witnesses: [Fixture.pool_limit]PoolWitness = undefined;
    for (&witnesses, pools) |*witness, pool| {
        witness.* = try PoolWitness.get(&fixture, pool.id);
        try witness.live();
    }
    const refused = try shm.createPool(conn.requests(), .{ .duplicate = original }, 4096);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try equal(@as(?usize, null), fixture.poolSize(refused.id));
    try equal(@as(usize, 0), peer.incoming_fd_count);
    try peer.turn();
    for (witnesses) |witness| try witness.retired();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(u32, 2), conn.protocolError().?.code);
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
}

fn bufferIndex(fixture: *const Fixture, id: protocol.ObjectId) !usize {
    for (fixture.buffers, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
    return error.MissingBuffer;
}

test "typed ARGB and XRGB retain exact backing through growth, pool ID reuse and final buffer retirement" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    var owner: ?*client.TestOwner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer if (owner) |value| value.deinit();
    const conn = owner.?.conn;
    const shm = try shmBind(peer, conn);
    const s = conn.requests();
    const original = try backing(8192);
    // zig-audit: acknowledge discard
    // reason: The original backing remains fixture-owned while requests duplicate it; retire that original once after the scenario.
    defer _ = linux.close(original);
    const marker_a = [_]u8{ 0x12, 0x34, 0x56, 0x78 };
    const marker_b = [_]u8{ 0x87, 0x65, 0x43, 0x21 };
    try equal(marker_a.len, linux.pwrite(original, &marker_a, marker_a.len, 0));
    try equal(marker_b.len, linux.pwrite(original, &marker_b, marker_b.len, 1024));

    const pool = try shm.createPool(s, .{ .duplicate = original }, 4096);
    const a = try pool.createBuffer(s, 0, 16, 16, 64, .argb8888);
    const b = try pool.createBuffer(s, 1024, 16, 16, 64, .xrgb8888);
    try pump(peer, conn);
    const before = try PoolWitness.get(&fixture, pool.id);
    const ai = try bufferIndex(&fixture, a.id);
    const bi = try bufferIndex(&fixture, b.id);
    const backing_index = fixture.buffers[ai].?.backing;
    try equal(backing_index, fixture.buffers[bi].?.backing);
    try equal(wl.Shm.Format.argb8888, fixture.buffers[ai].?.format);
    try equal(wl.Shm.Format.xrgb8888, fixture.buffers[bi].?.format);
    try equal(@as(usize, 2), fixture.pools[backing_index].?.buffer_refs);
    try equal(@as(usize, 1024), fixture.buffers[bi].?.offset);

    try pool.resize(s, 8192);
    try pump(peer, conn);
    const resized = try PoolWitness.get(&fixture, pool.id);
    try equal(before.fd, resized.fd);
    try expect(before.address != resized.address);
    try equal(backing_index, fixture.buffers[ai].?.backing);
    try equal(backing_index, fixture.buffers[bi].?.backing);
    // Fixture-only readback of the exact bytes written by the independent
    // local backing creator, never a product mapping access/render.
    try testing.expectEqualSlices(u8, &marker_a, fixture.pools[backing_index].?.memory[0..4]);
    try testing.expectEqualSlices(u8, &marker_b, fixture.pools[backing_index].?.memory[1024..1028]);
    try pool.destroy(s);
    try pump(peer, conn);
    try equal(@as(?usize, null), fixture.poolSize(pool.id));
    try expect(fixture.pools[backing_index].?.id == null);
    try resized.live();

    var fresh_fd = try backing(4096);
    defer if (fresh_fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fresh_fd);
    };
    const replacement = try shm.createPool(s, .{ .move = &fresh_fd }, 4096);
    try equal(pool.id, replacement.id);
    try expect(pool.stamp != replacement.stamp);
    try pump(peer, conn);
    const fresh = try PoolWitness.get(&fixture, replacement.id);
    try expect(fresh.fd != resized.fd);
    try a.destroy(s);
    try pump(peer, conn);
    try equal(@as(usize, 1), fixture.pools[backing_index].?.buffer_refs);
    try resized.live();
    const replacement_buffer = try replacement.createBuffer(s, 0, 16, 16, 64, .xrgb8888);
    try equal(a.id, replacement_buffer.id);
    try expect(a.stamp != replacement_buffer.stamp);
    try pump(peer, conn);
    try expect(fixture.buffers[try bufferIndex(&fixture, replacement_buffer.id)].?.backing != backing_index);
    try b.destroy(s);
    try conn.flush();
    try peer.turn();
    try expect(fixture.pools[backing_index] == null);
    try resized.retired();
    try fresh.live();
    try pump(peer, conn);

    try replacement.destroy(s);
    try pump(peer, conn);
    try fresh.live();
    // Buffer-owned backing survives its wire pool and is dropped on EOF.
    owner.?.deinit();
    owner = null;
    try testing.expectError(error.ConnectionClosed, peer.turn());
    try fresh.retired();
}

const InvalidBuffer = enum { format, extent, stride, offset, dimensions };
fn invalidBuffer(kind: InvalidBuffer) !void {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    var fd = try backing(4096);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fd);
    };
    const pool = try shm.createPool(conn.requests(), .{ .move = &fd }, 4096);
    try pump(peer, conn);
    const witness = try PoolWitness.get(&fixture, pool.id);
    try witness.live();
    const buffer = try pool.createBuffer(conn.requests(), if (kind == .offset) -1 else if (kind == .extent) 4080 else 0, if (kind == .dimensions) 0 else 8, 8, if (kind == .stride) 31 else 32, if (kind == .format) @fromBackingInt(2) else .argb8888);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try testing.expectError(error.MissingBuffer, bufferIndex(&fixture, buffer.id));
    try peer.turn();
    try witness.retired();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(pool.id, conn.protocolError().?.object);
    try equal(@as(u32, if (kind == .format) 0 else 1), conn.protocolError().?.code);
}
test "unsupported format refuses before buffer birth" {
    try invalidBuffer(.format);
}
test "invalid buffer extent refuses before buffer birth" {
    try invalidBuffer(.extent);
}
test "short stride refuses before buffer birth" {
    try invalidBuffer(.stride);
}
test "negative offset refuses before buffer birth" {
    try invalidBuffer(.offset);
}
test "zero geometry refuses before buffer birth" {
    try invalidBuffer(.dimensions);
}

test "actual bounded buffer count refuses excess and retires one shared backing" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    var fd = try backing(4096);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fd);
    };
    const pool = try shm.createPool(conn.requests(), .{ .move = &fd }, 4096);
    var buffers: [Fixture.buffer_limit]wl.Buffer = undefined;
    for (&buffers) |*buffer| buffer.* = try pool.createBuffer(conn.requests(), 0, 8, 8, 32, .argb8888);
    try pump(peer, conn);
    const witness = try PoolWitness.get(&fixture, pool.id);
    const index = fixture.buffers[try bufferIndex(&fixture, buffers[0].id)].?.backing;
    try equal(Fixture.buffer_limit, fixture.pools[index].?.buffer_refs);
    const refused = try pool.createBuffer(conn.requests(), 0, 8, 8, 32, .argb8888);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try testing.expectError(error.MissingBuffer, bufferIndex(&fixture, refused.id));
    try peer.turn();
    try witness.retired();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(u32, 2), conn.protocolError().?.code);
}

test "detached buffer-owned backings still consume the exact backing limit" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    const original = try backing(4096);
    // zig-audit: acknowledge discard
    // reason: The original backing remains fixture-owned while requests duplicate it; retire that original once after the scenario.
    defer _ = linux.close(original);
    var witnesses: [Fixture.pool_limit]PoolWitness = undefined;
    for (&witnesses) |*witness| {
        const pool = try shm.createPool(conn.requests(), .{ .duplicate = original }, 4096);
        const buffer = try pool.createBuffer(conn.requests(), 0, 8, 8, 32, .argb8888);
        try pump(peer, conn);
        const buffer_slot = try bufferIndex(&fixture, buffer.id);
        try equal(pool.id, fixture.pools[fixture.buffers[buffer_slot].?.backing].?.id.?);
        witness.* = try PoolWitness.get(&fixture, pool.id);
        try pool.destroy(conn.requests());
        try pump(peer, conn);
        try equal(@as(?usize, null), fixture.poolSize(pool.id));
        try witness.live();
    }
    const refused = try shm.createPool(conn.requests(), .{ .duplicate = original }, 4096);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try equal(@as(?usize, null), fixture.poolSize(refused.id));
    try peer.turn();
    for (witnesses) |witness| try witness.retired();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(u32, 2), conn.protocolError().?.code);
}

fn compositorBind(peer: *server.Peer, conn: *Connection) !wl.Compositor {
    const s = conn.requests();
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    const registry = try display.getRegistry(s);
    var trace: Trace = .{};
    try conn.setListener(registry, &trace, Trace.registry);
    try pump(peer, conn);
    try expect(trace.compositor_name != 0);
    try conn.clearListener(registry);
    return registry.bind(s, trace.compositor_name, wl.Compositor, 1);
}

fn surfaceIndex(fixture: *const Fixture, id: protocol.ObjectId) !usize {
    for (fixture.surfaces, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
    return error.MissingSurface;
}

const Releases = struct {
    buffer: wl.Buffer,
    count: usize = 0,
    fn event(trace: *Releases, _: *Connection, buffer: wl.Buffer, value: wl.Buffer.Event) !void {
        try equal(trace.buffer, buffer);
        try expect(value == .release);
        trace.count += 1;
    }
};

test "actual attach is pending until commit, replacement and detach release only committed buffers" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    const compositor = try compositorBind(peer, conn);
    const s = conn.requests();
    var fd = try backing(4096);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fd);
    };
    const pool = try shm.createPool(s, .{ .move = &fd }, 4096);
    const a = try pool.createBuffer(s, 0, 8, 8, 32, .argb8888);
    const b = try pool.createBuffer(s, 256, 8, 8, 32, .xrgb8888);
    const surface = try compositor.createSurface(s);
    const sibling = try compositor.createSurface(s);
    var ar: Releases = .{ .buffer = a };
    var br: Releases = .{ .buffer = b };
    try conn.setListener(a, &ar, Releases.event);
    try conn.setListener(b, &br, Releases.event);
    try pump(peer, conn);
    const ai = try bufferIndex(&fixture, a.id);
    const bi = try bufferIndex(&fixture, b.id);
    const si = try surfaceIndex(&fixture, surface.id);
    const ti = try surfaceIndex(&fixture, sibling.id);
    try expect(fixture.surfaces[si].?.pending == .unchanged and fixture.surfaces[si].?.committed == null);

    try surface.attach(s, a, -2, 4);
    try pump(peer, conn);
    try equal(ai, fixture.surfaces[si].?.pending.attach.buffer);
    try expect(fixture.surfaces[si].?.committed == null);
    try equal(@as(usize, 1), fixture.buffers[ai].?.pending_refs);
    try equal(@as(usize, 0), ar.count);

    try surface.attach(s, b, 3, -5);
    try pump(peer, conn);
    try equal(@as(usize, 0), fixture.buffers[ai].?.pending_refs);
    try equal(@as(usize, 0), ar.count);
    try equal(bi, fixture.surfaces[si].?.pending.attach.buffer);
    try surface.commit(s);
    try pump(peer, conn);
    const committed = fixture.surfaces[si].?.committed.?;
    try equal(bi, committed.buffer);
    try equal([2]i32{ 3, -5 }, .{ committed.x, committed.y });
    try expect(fixture.surfaces[si].?.pending == .unchanged);
    try equal(@as(usize, 1), fixture.buffers[bi].?.committed_refs);
    try equal(@as(usize, 0), br.count);
    try surface.commit(s);
    try surface.attach(s, b, 0, 0);
    try surface.commit(s);
    try pump(peer, conn);
    try equal(@as(usize, 1), fixture.buffers[bi].?.committed_refs);
    try equal(@as(usize, 0), br.count);

    try surface.attach(s, a, 0, 0);
    try pump(peer, conn);
    try equal(bi, fixture.surfaces[si].?.committed.?.buffer);
    try equal(@as(usize, 0), br.count);
    try surface.commit(s);
    try pump(peer, conn);
    try equal(@as(usize, 1), br.count);
    try equal(ai, fixture.surfaces[si].?.committed.?.buffer);
    try surface.attach(s, null, 0, 0);
    try pump(peer, conn);
    try expect(fixture.surfaces[si].?.pending == .detach and fixture.surfaces[si].?.committed != null);
    try equal(@as(usize, 0), ar.count);
    try surface.commit(s);
    try pump(peer, conn);
    try expect(fixture.surfaces[si].?.committed == null);
    try equal(@as(usize, 1), ar.count);

    // Conservative shared use: a second committed surface keeps storage
    // held until its own final reference ends. Never claim presentation.
    try surface.attach(s, b, 0, 0);
    try surface.commit(s);
    try sibling.attach(s, b, 0, 0);
    try sibling.commit(s);
    try pump(peer, conn);
    try equal(@as(usize, 2), fixture.buffers[bi].?.committed_refs);
    try surface.destroy(s);
    try pump(peer, conn);
    try expect(fixture.surfaces[si] == null);
    try equal(@as(usize, 1), fixture.buffers[bi].?.committed_refs);
    try equal(@as(usize, 1), br.count);
    const fresh_surface = try compositor.createSurface(s);
    try equal(surface.id, fresh_surface.id);
    try expect(surface.stamp != fresh_surface.stamp);
    try pump(peer, conn);
    const fresh_index = try surfaceIndex(&fixture, fresh_surface.id);
    try expect(fixture.surfaces[fresh_index].?.committed == null and fixture.surfaces[fresh_index].?.pending == .unchanged);
    try fresh_surface.attach(s, a, 0, 0);
    try fresh_surface.destroy(s);
    try pump(peer, conn);
    try equal(@as(usize, 1), ar.count);
    try equal(@as(usize, 1), br.count);
    try equal(@as(usize, 0), fixture.buffers[ai].?.pending_refs);
    try sibling.destroy(s);
    try pump(peer, conn);
    try expect(fixture.surfaces[ti] == null);
    try equal(@as(usize, 2), br.count);
    try a.destroy(s);
    try b.destroy(s);
    try pool.destroy(s);
    try pump(peer, conn);
}

test "destroyed committed buffer retains exact backing through numeric ID reuse" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    var owner: ?*client.TestOwner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer if (owner) |value| value.deinit();
    const conn = owner.?.conn;
    const shm = try shmBind(peer, conn);
    const compositor = try compositorBind(peer, conn);
    const s = conn.requests();
    var fd = try backing(4096);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fd);
    };
    var next_fd = try backing(4096);
    defer if (next_fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(next_fd);
    };
    const old_pool = try shm.createPool(s, .{ .move = &fd }, 4096);
    const old = try old_pool.createBuffer(s, 0, 8, 8, 32, .argb8888);
    const next_pool = try shm.createPool(s, .{ .move = &next_fd }, 4096);
    const surface = try compositor.createSurface(s);
    try surface.attach(s, old, 0, 0);
    try surface.commit(s);
    try pump(peer, conn);
    const old_witness = try PoolWitness.get(&fixture, old_pool.id);
    const new_witness = try PoolWitness.get(&fixture, next_pool.id);
    const previous = try bufferIndex(&fixture, old.id);
    const si = try surfaceIndex(&fixture, surface.id);
    try old_pool.destroy(s);
    try old.destroy(s);
    try pump(peer, conn);
    try expect(fixture.buffers[previous].?.id == null);
    try equal(previous, fixture.surfaces[si].?.committed.?.buffer);
    try old_witness.live();

    const replacement = try next_pool.createBuffer(s, 0, 8, 8, 32, .xrgb8888);
    try equal(old.id, replacement.id);
    try expect(old.stamp != replacement.stamp);
    try surface.attach(s, replacement, 0, 0);
    try pump(peer, conn);
    const replacement_index = try bufferIndex(&fixture, replacement.id);
    try expect(replacement_index != previous);
    try equal(previous, fixture.surfaces[si].?.committed.?.buffer);
    try old_witness.live();
    try surface.commit(s);
    try conn.flush();
    try peer.turn();
    try expect(fixture.buffers[previous] == null);
    try old_witness.retired();
    try equal(replacement_index, fixture.surfaces[si].?.committed.?.buffer);
    try new_witness.live();

    // A committed ref outlives both wire resource destructors and then
    // disconnect closes the final backing, without a late release to a dead ID.
    try replacement.destroy(s);
    try next_pool.destroy(s);
    try pump(peer, conn);
    try expect(fixture.buffers[replacement_index].?.id == null);
    try new_witness.live();
    owner.?.deinit();
    owner = null;
    try testing.expectError(error.ConnectionClosed, peer.turn());
    try new_witness.retired();
}

test "destroyed pending buffer selects detach only at next commit" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(peer, conn);
    const compositor = try compositorBind(peer, conn);
    const s = conn.requests();
    var fd = try backing(4096);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fd);
    };
    var other_fd = try backing(4096);
    defer if (other_fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(other_fd);
    };
    const pool = try shm.createPool(s, .{ .move = &fd }, 4096);
    const other_pool = try shm.createPool(s, .{ .move = &other_fd }, 4096);
    const a = try pool.createBuffer(s, 0, 8, 8, 32, .argb8888);
    const b = try other_pool.createBuffer(s, 0, 8, 8, 32, .xrgb8888);
    const surface = try compositor.createSurface(s);
    var ar: Releases = .{ .buffer = a };
    try conn.setListener(a, &ar, Releases.event);
    try surface.attach(s, a, 0, 0);
    try surface.commit(s);
    try surface.attach(s, b, 1, 1);
    try pump(peer, conn);
    const si = try surfaceIndex(&fixture, surface.id);
    const ai = try bufferIndex(&fixture, a.id);
    const bi = try bufferIndex(&fixture, b.id);
    try equal(ai, fixture.surfaces[si].?.committed.?.buffer);
    try equal(bi, fixture.surfaces[si].?.pending.attach.buffer);
    const pending_backing = try PoolWitness.get(&fixture, other_pool.id);
    try other_pool.destroy(s);
    try b.destroy(s);
    try pump(peer, conn);
    try pending_backing.retired();
    try expect(fixture.surfaces[si].?.pending == .detach);
    try equal(ai, fixture.surfaces[si].?.committed.?.buffer);
    try equal(@as(usize, 0), ar.count);
    try surface.commit(s);
    try pump(peer, conn);
    try expect(fixture.surfaces[si].?.committed == null);
    try equal(@as(usize, 1), ar.count);
    try surface.destroy(s);
    try a.destroy(s);
    try pool.destroy(s);
    try pump(peer, conn);
}

test "private surface limit refuses before creating excess resource" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const compositor = try compositorBind(peer, conn);
    const s = conn.requests();
    var surfaces: [Fixture.surface_limit]wl.Surface = undefined;
    for (&surfaces) |*surface| surface.* = try compositor.createSurface(s);
    try pump(peer, conn);
    for (surfaces, 0..) |surface, index| try equal(index, try surfaceIndex(&fixture, surface.id));
    const excess = try compositor.createSurface(s);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try testing.expectError(error.MissingSurface, surfaceIndex(&fixture, excess.id));
    try peer.turn();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(u32, 2), conn.protocolError().?.code);
}

test "private surface does not fabricate frame callback delivery" {
    var fds = try pair();
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const compositor = try compositorBind(peer, conn);
    const surface = try compositor.createSurface(conn.requests());
    var trace: Trace = .{};
    const callback = try surface.frame(conn.requests());
    try conn.setListener(callback, &trace, Trace.sync);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try peer.turn();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(protocol.ObjectId.display, conn.protocolError().?.object);
    try equal(@as(u32, 1), conn.protocolError().?.code);
    try equal(@as(usize, 0), trace.done);
}

test "caller-owned global dispatches typed requests at its negotiated version" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        name: u32 = 0,
        advertised: u32 = 0,
        bound_version: u32 = 0,
        stamp: u64 = 0,
        ping: u32 = 0,
        pongs: usize = 0,
        retired: usize = 0,
        disconnected: usize = 0,
        cleanup_invalid: bool = false,

        fn registry(t: *@This(), _: *Connection, _: wl.Registry, event: wl.Registry.Event) !void {
            switch (event) {
                .global => |global| {
                    if (std.mem.eql(u8, global.interface, xdg.WmBase.interface.name)) {
                        t.name = global.name;
                        t.advertised = global.version;
                    }
                },
                else => return error.UnexpectedEvent,
            }
        }

        fn bound(peer: *server.Peer, id: protocol.ObjectId, version: u32, t: *@This()) !void {
            try testing.expectError(error.Reentrant, peer.turn());
            t.bound_version = version;
            const object = peer.resolve(id, xdg.WmBase) orelse return error.InvalidResource;
            t.stamp = object.stamp;
            try object.sendPing(peer, 19);
        }

        fn request(peer: *server.Peer, id: protocol.ObjectId, t: *@This(), value: xdg.WmBase.Request) !void {
            switch (value) {
                .pong => |pong| {
                    try equal(@as(u32, 19), pong.serial);
                    t.pongs += 1;
                },
                .destroy => try peer.retireResource(id, t.stamp),
                else => return error.UnexpectedRequest,
            }
        }

        fn destroyed(peer: *server.Peer, id: protocol.ObjectId, value: server.Resource, t: *@This(), reason: server.DestroyReason) void {
            if (peer.resource(id) != null or value.stamp != t.stamp) t.cleanup_invalid = true;
            switch (reason) {
                .retired => t.retired += 1,
                .disconnected => t.disconnected += 1,
            }
        }

        fn onPing(t: *@This(), _: *Connection, _: xdg.WmBase, value: xdg.WmBase.Event) !void {
            t.ping = value.ping.serial;
        }
    };

    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var trace: External = .{};
    try testing.expectError(error.NoRequest, peer.admitResource(@fromBackingInt(5), xdg.WmBase, 1, &trace, .{ .request = External.request }));
    try peer.registerGlobal(server.Global.init(9, xdg.WmBase, 3, &trace, .{ .request = External.request, .bound = External.bound, .destroy = External.destroyed }));
    try testing.expectError(error.InvalidGlobal, peer.registerGlobal(server.Global.init(9, xdg.WmBase, 3, &trace, .{ .request = External.request, .bound = External.bound, .destroy = External.destroyed })));
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    var owner_live = true;
    defer if (owner_live) owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    try conn.setListener(registry, &trace, External.registry);
    try pump(&peer, conn);
    try equal(@as(u32, 9), trace.name);
    try equal(@as(u32, 3), trace.advertised);
    try testing.expectError(error.InvalidGlobal, peer.registerGlobal(server.Global.init(9, xdg.WmBase, 1, &trace, .{ .request = External.request, .bound = External.bound, .destroy = External.destroyed })));
    const first = try registry.bind(s, trace.name, xdg.WmBase, 2);
    try conn.setListener(first, &trace, External.onPing);
    try pump(&peer, conn);
    try equal(@as(u32, 2), trace.bound_version);
    try equal(@as(u32, 19), trace.ping);
    try equal(@as(u32, 2), peer.resource(first.id).?.version);
    const old_stamp = trace.stamp;
    try testing.expectError(error.InvalidOpcode, peer.sendEvent(.{ .id = first.id, .stamp = old_stamp }, &xdg.WmBase.interface, 65535, &.{}));
    try testing.expectError(error.InvalidResource, (wl.Callback{ .id = first.id, .stamp = old_stamp }).sendDone(&peer, 19));
    try first.pong(s, trace.ping);
    try pump(&peer, conn);
    try equal(@as(usize, 1), trace.pongs);
    try first.destroy(s);
    try pump(&peer, conn);
    try expect(peer.resource(first.id) == null);
    const second = try registry.bind(s, trace.name, xdg.WmBase, 1);
    try equal(first.id, second.id);
    try conn.setListener(second, &trace, External.onPing);
    try pump(&peer, conn);
    try expect(trace.stamp != old_stamp);
    try equal(@as(u32, 1), trace.bound_version);
    try testing.expectError(error.InvalidResource, (xdg.WmBase{ .id = second.id, .stamp = old_stamp }).sendPing(&peer, 20));
    try testing.expectError(error.InvalidResource, peer.retireResource(second.id, old_stamp));
    try second.pong(s, trace.ping);
    try second.destroy(s);
    try pump(&peer, conn);
    try equal(@as(usize, 2), trace.pongs);
    try expect(peer.resource(second.id) == null);
    try equal(@as(usize, 2), trace.retired);
    const third = try registry.bind(s, trace.name, xdg.WmBase, 1);
    try conn.setListener(third, &trace, External.onPing);
    try pump(&peer, conn);
    try expect(peer.resource(third.id) != null);
    owner.deinit();
    owner_live = false;
    try testing.expectError(error.ConnectionClosed, peer.turn());
    try equal(@as(usize, 1), trace.disconnected);
    try expect(!trace.cleanup_invalid);
    peer.close();
    try equal(@as(usize, 1), trace.disconnected);
}

test "caller-owned keyboard event transfers duplicate and move descriptors once" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        name: u32 = 0,
        keymaps: usize = 0,
        keyboard_stamp: u64 = 0,

        fn registry(t: *@This(), _: *Connection, _: wl.Registry, value: wl.Registry.Event) !void {
            switch (value) {
                .global => |global| {
                    if (std.mem.eql(u8, global.interface, wl.Seat.interface.name)) t.name = global.name;
                },
                else => return error.UnexpectedEvent,
            }
        }

        fn seat(peer: *server.Peer, object: protocol.ObjectId, t: *@This(), request: wl.Seat.Request) !void {
            switch (request) {
                .get_keyboard => |keyboard| {
                    const version = peer.resource(object).?.version;
                    try expect(try peer.admitResource(keyboard.id, wl.Keyboard, version, t, .{ .request = keyboardRequest }));
                    t.keyboard_stamp = peer.resource(keyboard.id).?.stamp;
                },
                .release => try peer.retireResource(object, peer.resource(object).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }

        fn bound(peer: *server.Peer, object: protocol.ObjectId, _: u32, _: *@This()) !void {
            const current = peer.resource(object).?;
            try (wl.Seat{ .id = object, .stamp = current.stamp }).sendCapabilities(peer, .{ .keyboard = true });
        }

        fn keyboardRequest(peer: *server.Peer, object: protocol.ObjectId, _: *@This(), request: wl.Keyboard.Request) !void {
            switch (request) {
                .release => try peer.retireResource(object, peer.resource(object).?.stamp),
            }
        }

        fn keymap(t: *@This(), _: *Connection, _: wl.Keyboard, event: wl.Keyboard.Event) !void {
            switch (event) {
                .keymap => |map| {
                    // zig-audit: acknowledge discard
                    // reason: Retire the actual keymap event descriptor transferred to the test listener after its read.
                    defer _ = linux.close(map.fd);
                    try equal(wl.Keyboard.KeymapFormat.xkb_v1, map.format);
                    try equal(@as(u32, 6), map.size);
                    const flags = linux.fcntl(map.fd, linux.F.GETFD, 0);
                    try equal(linux.E.SUCCESS, linux.errno(flags));
                    try expect(flags & linux.FD_CLOEXEC != 0);
                    var bytes: [6]u8 = undefined;
                    try equal(bytes.len, linux.pread(map.fd, &bytes, bytes.len, 0));
                    try testing.expectEqualStrings("keymap", &bytes);
                    t.keymaps += 1;
                },
                else => return error.UnexpectedEvent,
            }
        }
    };
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var trace: External = .{};
    try peer.registerGlobal(server.Global.init(11, wl.Seat, 7, &trace, .{ .request = External.seat, .bound = External.bound }));
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    try conn.setListener(registry, &trace, External.registry);
    try pump(&peer, conn);
    const seat = try registry.bind(s, trace.name, wl.Seat, 7);
    const keyboard = try seat.getKeyboard(s);
    try conn.setListener(keyboard, &trace, External.keymap);
    try pump(&peer, conn);
    var fd = try backing(4096);
    defer if (fd >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fd);
    };
    try equal(@as(usize, 6), linux.pwrite(fd, "keymap", 6, 0));
    const original = fd;

    try testing.expectError(error.InvalidResource, (wl.Keyboard{ .id = keyboard.id, .stamp = trace.keyboard_stamp + 1 }).sendKeymap(&peer, .xkb_v1, .{ .move = &fd }, 6));
    try equal(original, fd);
    try (wl.Keyboard{ .id = keyboard.id, .stamp = trace.keyboard_stamp }).sendKeymap(&peer, .xkb_v1, .{ .duplicate = fd }, 6);
    try pump(&peer, conn);
    try equal(@as(usize, 1), trace.keymaps);
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    try (wl.Keyboard{ .id = keyboard.id, .stamp = trace.keyboard_stamp }).sendKeymap(&peer, .xkb_v1, .{ .move = &fd }, 6);
    try equal(@as(i32, -1), fd);
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
    try peer.turn();
    try equal(linux.E.BADF, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
    try pump(&peer, conn);
    try equal(@as(usize, 2), trace.keymaps);
    // An unflushed transferred descriptor is still peer-owned and retires on close.
    fd = try backing(4096);
    const unsent = fd;
    try (wl.Keyboard{ .id = keyboard.id, .stamp = trace.keyboard_stamp }).sendKeymap(&peer, .xkb_v1, .{ .move = &fd }, 6);
    try equal(@as(i32, -1), fd);
    try testing.expectError(error.DescriptorAliased, (wl.Keyboard{ .id = keyboard.id, .stamp = trace.keyboard_stamp }).sendKeymap(&peer, .xkb_v1, .{ .duplicate = unsent }, 6));
    // Saturate this private socket after its final client observation. The
    // queued event must retain its FD on an actual EAGAIN, not merely a model.
    const filler: [4096]u8 = @splat(0);
    var blocked = false;
    for (0..1024) |_| {
        const result = linux.sendto(peer.fd, &filler, filler.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(result) == .AGAIN) {
            blocked = true;
            break;
        }
        try equal(linux.E.SUCCESS, linux.errno(result));
    }
    try expect(blocked);
    try peer.turn();
    try expect(peer.writable());
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(unsent, linux.F.GETFD, 0)));
    peer.close();
    try equal(linux.E.BADF, linux.errno(linux.fcntl(unsent, linux.F.GETFD, 0)));
}

test "caller-owned request handler can take only its current descriptor" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        name: u32 = 0,
        requests: usize = 0,
        received: protocol.Fd = -1,
        deferred_close: bool = false,

        fn registry(t: *@This(), _: *Connection, _: wl.Registry, value: wl.Registry.Event) !void {
            switch (value) {
                .global => |global| {
                    if (std.mem.eql(u8, global.interface, wl.Shm.interface.name)) t.name = global.name;
                },
                else => return error.UnexpectedEvent,
            }
        }

        fn shmRequest(peer: *server.Peer, _: protocol.ObjectId, t: *@This(), request: wl.Shm.Request) !void {
            const create = request.create_pool;
            try equal(@as(i32, 4096), create.size);
            t.received = create.fd;
            var bytes: [5]u8 = undefined;
            try equal(bytes.len, linux.pread(create.fd, &bytes, bytes.len, 0));
            try testing.expectEqualStrings("owned", &bytes);
            if (t.requests == 0) {
                const taken = try peer.takeFd(create.fd);
                // zig-audit: acknowledge discard
                // reason: The typed test handler took this exact request descriptor; retire it once after ownership assertions.
                defer _ = linux.close(taken);
                try equal(create.fd, taken);
                try testing.expectError(error.InvalidDescriptor, peer.takeFd(create.fd));
            }
            if (t.requests == 2) {
                // Closing from a handler must defer destroying its borrowed
                // message and unclaimed FD until that handler returns.
                peer.close();
                try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(create.fd, linux.F.GETFD, 0)));
                t.deferred_close = true;
                t.requests += 1;
                return;
            }
            // Second request intentionally leaves the descriptor borrowed.
            try expect(try peer.admitResource(create.id, wl.ShmPool, 1, t, .{ .request = pool }));
            t.requests += 1;
        }

        fn pool(peer: *server.Peer, object: protocol.ObjectId, _: *@This(), request: wl.ShmPool.Request) !void {
            switch (request) {
                .destroy => try peer.retireResource(object, peer.resource(object).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
    };
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var trace: External = .{};
    try peer.permitRequestDescriptors();
    try peer.registerGlobal(server.Global.init(12, wl.Shm, 1, &trace, .{ .request = External.shmRequest }));
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    try conn.setListener(registry, &trace, External.registry);
    try pump(&peer, conn);
    const shm = try registry.bind(s, trace.name, wl.Shm, 1);
    const original = try backing(4096);
    // zig-audit: acknowledge discard
    // reason: The original backing remains fixture-owned while requests duplicate it; retire that original once after the scenario.
    defer _ = linux.close(original);
    try equal(@as(usize, 5), linux.pwrite(original, "owned", 5, 0));
    for (0..2) |_| {
        const pool = try shm.createPool(s, .{ .duplicate = original }, 4096);
        try pump(&peer, conn);
        try equal(linux.E.BADF, linux.errno(linux.fcntl(trace.received, linux.F.GETFD, 0)));
        try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
        try testing.expectError(error.InvalidDescriptor, peer.takeFd(trace.received));
        try pool.destroy(s);
        try pump(&peer, conn);
    }
    try equal(@as(usize, 2), trace.requests);
    // zig-audit: acknowledge discard
    // reason: The third existing request intentionally triggers deferred peer close before a pool can be published; exact descriptor and request receipts are checked below.
    _ = try shm.createPool(s, .{ .duplicate = original }, 4096);
    try conn.flush();
    try peer.turn();
    try expect(trace.deferred_close);
    try equal(@as(i32, -1), peer.fd);
    try equal(linux.E.BADF, linux.errno(linux.fcntl(trace.received, linux.F.GETFD, 0)));
    try equal(@as(usize, 3), trace.requests);
}

test "server-created data offers publish densely and reuse only retired occurrences" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        seat_name: u32 = 0,
        manager_name: u32 = 0,
        device: ?protocol.Handle = null,
        offer: ?wl.DataOffer = null,
        mime_count: usize = 0,
        selections: usize = 0,
        retired: usize = 0,

        fn registry(t: *@This(), _: *Connection, _: wl.Registry, value: wl.Registry.Event) !void {
            switch (value) {
                .global => |g| {
                    if (std.mem.eql(u8, g.interface, wl.Seat.interface.name)) t.seat_name = g.name;
                    if (std.mem.eql(u8, g.interface, wl.DataDeviceManager.interface.name)) t.manager_name = g.name;
                },
                else => return error.UnexpectedEvent,
            }
        }
        fn seat(peer: *server.Peer, id: protocol.ObjectId, _: *@This(), request: wl.Seat.Request) !void {
            switch (request) {
                .release => try peer.retireResource(id, peer.resource(id).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
        fn manager(peer: *server.Peer, id: protocol.ObjectId, t: *@This(), request: wl.DataDeviceManager.Request) !void {
            switch (request) {
                .get_data_device => |create| {
                    const seat_resource = peer.resource(create.seat) orelse return error.InvalidResource;
                    try equal(&wl.Seat.interface, seat_resource.interface);
                    try expect(try peer.admitResource(create.id, wl.DataDevice, peer.resource(id).?.version, t, .{ .request = deviceRequest }));
                    t.device = .{ .id = create.id, .stamp = peer.resource(create.id).?.stamp };
                },
                else => return error.UnexpectedRequest,
            }
        }
        fn deviceRequest(peer: *server.Peer, id: protocol.ObjectId, _: *@This(), request: wl.DataDevice.Request) !void {
            switch (request) {
                .release => try peer.retireResource(id, peer.resource(id).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
        fn offerRequest(peer: *server.Peer, id: protocol.ObjectId, _: *@This(), request: wl.DataOffer.Request) !void {
            switch (request) {
                .destroy => try peer.retireResource(id, peer.resource(id).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
        fn offerDestroyed(_: *server.Peer, _: protocol.ObjectId, _: server.Resource, t: *@This(), reason: server.DestroyReason) void {
            if (reason == .retired) t.retired += 1;
        }
        fn deviceEvent(t: *@This(), conn: *Connection, _: wl.DataDevice, event: wl.DataDevice.Event) !void {
            switch (event) {
                .data_offer => |created| {
                    t.offer = created.id;
                    try conn.setListener(created.id, t, offerEvent);
                },
                .selection => |selection| if (selection.id) |selected| {
                    try equal(t.offer.?.id, selected.id);
                    try equal(t.offer.?.stamp, selected.stamp);
                    t.selections += 1;
                },
                else => return error.UnexpectedEvent,
            }
        }
        fn offerEvent(t: *@This(), _: *Connection, _: wl.DataOffer, event: wl.DataOffer.Event) !void {
            switch (event) {
                .offer => |offer| {
                    try testing.expectEqualStrings("text/plain", offer.mime_type);
                    t.mime_count += 1;
                },
                else => return error.UnexpectedEvent,
            }
        }
    };
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{ .outgoing_bytes = 16 * 1024 });
    defer peer.close();
    var trace: External = .{};
    try peer.registerGlobal(server.Global.init(21, wl.Seat, 7, &trace, .{ .request = External.seat }));
    try peer.registerGlobal(server.Global.init(22, wl.DataDeviceManager, 3, &trace, .{ .request = External.manager }));
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    try conn.setListener(registry, &trace, External.registry);
    try pump(&peer, conn);
    const seat = try registry.bind(s, trace.seat_name, wl.Seat, 7);
    const manager = try registry.bind(s, trace.manager_name, wl.DataDeviceManager, 3);
    const device = try manager.getDataDevice(s, seat);
    try conn.setListener(device, &trace, External.deviceEvent);
    try pump(&peer, conn);
    const parent = trace.device.?;
    try equal(device.id, parent.id);
    // Fill a valid event queue, fail the publication, then prove there is no
    // leaked reservation or gap in the first server-created wire ID.
    var full = false;
    for (0..2048) |_| {
        (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendSelection(&peer, null) catch |err| {
            try equal(error.OutputCapacity, err);
            full = true;
            break;
        };
    }
    try expect(full);
    try expect(peer.outgoing.items.len > 8 * 1024);
    const original_sequence = sequence.last_resource;
    const original_slots = peer.server_resources.items.len;
    const original_bytes = peer.outgoing.items.len;
    try testing.expectError(error.ServerObjectLimit, peer.reserveIntroductions(&.{.{ .interface = &wl.DataOffer.interface, .count = peer.limits.server_objects + 1 }}, 12));
    try testing.expectError(error.OutputCapacity, peer.reserveIntroductions(&.{.{ .interface = &wl.DataOffer.interface, .count = 2 }}, 24));
    try equal(original_sequence, sequence.last_resource);
    try equal(original_slots, peer.server_resources.items.len);
    try equal(original_bytes, peer.outgoing.items.len);
    try testing.expectError(error.OutputCapacity, peer.registerGlobal(server.Global.init(23, wl.DataDeviceManager, 3, &trace, .{ .request = External.manager })));
    try expect(!peer.globalAvailable(23));
    try testing.expectError(error.OutputCapacity, (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendDataOffer(&peer, &trace, .{ .request = External.offerRequest, .destroy = External.offerDestroyed }));
    try expect(peer.resource(@fromBackingInt(protocol.ObjectId.server_start)) == null);
    try pump(&peer, conn);
    try peer.registerGlobal(server.Global.init(23, wl.DataDeviceManager, 3, &trace, .{ .request = External.manager }));
    try expect(peer.globalAvailable(23));
    try pump(&peer, conn);
    peer.failAdmissionForTest(&wl.DataOffer.interface, 2);
    try testing.expectError(error.OutOfMemory, peer.reserveIntroductions(&.{.{ .interface = &wl.DataOffer.interface, .count = 2 }}, 128));
    try expect(peer.resource(@fromBackingInt(protocol.ObjectId.server_start)) == null);
    try peer.reserveIntroductions(&.{.{ .interface = &wl.DataOffer.interface, .count = 2 }}, 128);
    try expect(peer.resource(@fromBackingInt(protocol.ObjectId.server_start)) == null);
    const first = try (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendDataOffer(&peer, &trace, .{ .request = External.offerRequest, .destroy = External.offerDestroyed });
    try equal(@as(protocol.ObjectId, @fromBackingInt(protocol.ObjectId.server_start)), first.id);
    try equal(@as(u32, 3), peer.resource(first.id).?.version);
    try expect(peer.hasContextForTest(protocol.handle(first)));
    try testing.expectError(error.NotDestructor, peer.retireResource(first.id, first.stamp));
    try first.sendOffer(&peer, "text/plain");
    try (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendSelection(&peer, first);
    try testing.expectError(error.InvalidResource, peer.sendEvent(parent, &wl.DataDevice.interface, 5, &.{.{ .object = parent }}));
    try pump(&peer, conn);
    try equal(@as(usize, 1), trace.mime_count);
    try equal(@as(usize, 1), trace.selections);
    const old = trace.offer.?;
    try equal(first.id, old.id);
    try old.destroy(s);
    try pump(&peer, conn);
    try equal(@as(usize, 1), trace.retired);
    try expect(peer.resource(first.id) == null);
    const second = try (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendDataOffer(&peer, &trace, .{ .request = External.offerRequest, .destroy = External.offerDestroyed });
    try equal(first.id, second.id);
    try expect(first.stamp != second.stamp);
    try testing.expectError(error.InvalidResource, (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendSelection(&peer, first));
    try second.sendOffer(&peer, "text/plain");
    try (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendSelection(&peer, second);
    try pump(&peer, conn);
    try expect(trace.offer.?.stamp != old.stamp);
    try equal(@as(usize, 2), trace.selections);
    try trace.offer.?.destroy(s);
    try pump(&peer, conn);
    try equal(@as(usize, 2), trace.retired);
}

test "actual pathname listener drives buffered requests and an independent peer by readiness" {
    var sequence: server.DisplaySequence = .{};
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/wayland-test", .{tmp.sub_path});
    defer testing.allocator.free(path);
    var listener = try server.Listener.open(path, 4);
    // zig-audit: acknowledge empty_catch
    // reason: The test explicitly checks listener close or replacement refusal on its normal path; fallback cleanup must not obscure an earlier failing assertion.
    defer listener.close() catch {};
    try testing.expectError(error.AddressInUse, server.Listener.open(path, 4));
    try equal(@as(?i32, null), try listener.accept());

    const a = try client.TestOwner.connectToPath(testing.allocator, testing.io, path);
    defer a.deinit();
    var a_fd = (try listener.accept()) orelse return error.NoPeer;
    const a_flags = linux.fcntl(a_fd, linux.F.GETFD, 0);
    try equal(linux.E.SUCCESS, linux.errno(a_flags));
    try expect(a_flags & linux.FD_CLOEXEC != 0);
    var peer_a = try server.Peer.adopt(&a_fd, std.testing.allocator, &sequence, .{});
    defer peer_a.close();
    const credentials = try peer_a.credentials();
    try equal(linux.getpid(), credentials.pid);
    try equal(linux.geteuid(), credentials.uid);
    try equal(linux.getegid(), credentials.gid);
    const b = try client.TestOwner.connectToPath(testing.allocator, testing.io, path);
    defer b.deinit();
    var b_fd = (try listener.accept()) orelse return error.NoPeer;
    var peer_b = try server.Peer.adopt(&b_fd, std.testing.allocator, &sequence, .{});
    defer peer_b.close();
    try equal(@as(?i32, null), try listener.accept());

    var trace_a: Trace = .{};
    var trace_b: Trace = .{};
    const sa = a.conn.requests();
    const sb = b.conn.requests();
    const da: wl.Display = .{ .id = .display, .stamp = sa.display().stamp };
    const db: wl.Display = .{ .id = .display, .stamp = sb.display().stamp };
    const a1 = try da.sync(sa);
    const a2 = try da.sync(sa);
    const b1 = try db.sync(sb);
    try a.conn.setListener(a1, &trace_a, Trace.sync);
    try a.conn.setListener(a2, &trace_a, Trace.sync);
    try b.conn.setListener(b1, &trace_b, Trace.sync);
    try a.conn.flush();
    try b.conn.flush();
    // Drive actual peer readiness, never an unconditional server pump.
    const peers = [_]*server.Peer{ &peer_a, &peer_b };
    for (0..16) |_| {
        var ready = [_]linux.pollfd{ try peer_a.pollInterest(), try peer_b.pollInterest() };
        const poll_status = linux.errno(linux.poll(&ready, ready.len, 0));
        try expect(poll_status == .SUCCESS or poll_status == .INTR);
        for (ready, peers) |item, peer| {
            if (item.revents != 0) try peer.turn();
        }
        // zig-audit: acknowledge discard
        // reason: The readiness-driven private fixture may consume partial or no data on a turn; exact per-peer callback totals determine completion.
        _ = try a.conn.readSome();
        // zig-audit: acknowledge discard
        // reason: The two-peer readiness test observes exact per-peer sync callback totals; per-turn event counts may vary.
        _ = try a.conn.dispatchPending();
        // zig-audit: acknowledge discard
        // reason: The readiness-driven private fixture may consume partial or no data on a turn; exact per-peer callback totals determine completion.
        _ = try b.conn.readSome();
        // zig-audit: acknowledge discard
        // reason: The two-peer readiness test observes exact per-peer sync callback totals; per-turn event counts may vary.
        _ = try b.conn.dispatchPending();
        if (trace_a.done == 2 and trace_b.done == 1) break;
    }
    try equal(@as(usize, 2), trace_a.done);
    try equal(@as(usize, 1), trace_b.done);

    // Deliberately stall A's private socket after its final observation.
    // B must make progress without waiting for A's pending write.
    const filler: [4096]u8 = @splat(0);
    var blocked = false;
    for (0..1024) |_| {
        const rc = linux.sendto(peer_a.fd, &filler, filler.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(rc) == .AGAIN) {
            blocked = true;
            break;
        }
        try equal(linux.E.SUCCESS, linux.errno(rc));
    }
    try expect(blocked);
    // zig-audit: acknowledge discard
    // reason: This private peer is deliberately stalled; the independent peer callback and retained pending output are the actual receipts.
    _ = try da.sync(sa);
    try a.conn.flush();
    try peer_a.turn();
    try expect(peer_a.writable());
    const b2 = try db.sync(sb);
    try b.conn.setListener(b2, &trace_b, Trace.sync);
    try b.conn.flush();
    for (0..16) |_| {
        var ready = [_]linux.pollfd{ try peer_a.pollInterest(), try peer_b.pollInterest() };
        const poll_status = linux.errno(linux.poll(&ready, ready.len, 0));
        try expect(poll_status == .SUCCESS or poll_status == .INTR);
        for (ready, peers) |item, peer| {
            if (item.revents != 0) try peer.turn();
        }
        // zig-audit: acknowledge discard
        // reason: The readiness-driven private fixture may consume partial or no data on a turn; exact per-peer callback totals determine completion.
        _ = try b.conn.readSome();
        // zig-audit: acknowledge discard
        // reason: The two-peer readiness test observes exact per-peer sync callback totals; per-turn event counts may vary.
        _ = try b.conn.dispatchPending();
        if (trace_b.done == 2) break;
    }
    try equal(@as(usize, 2), trace_b.done);
    try expect(peer_a.writable());
    try listener.close();
    try testing.expectError(error.FileNotFound, client.TestOwner.connectToPath(testing.allocator, testing.io, path));
}

test "local listener never removes a replaced pathname" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/wayland-test", .{tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    var listener = try server.Listener.open(path, 4);
    // zig-audit: acknowledge empty_catch
    // reason: The test explicitly checks listener close or replacement refusal on its normal path; fallback cleanup must not obscure an earlier failing assertion.
    defer listener.close() catch {};
    try equal(@as(usize, 0), linux.unlinkat(linux.AT.FDCWD, path, 0));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wayland-test", .data = "not this socket" });
    try testing.expectError(error.PathReplaced, listener.close());
    const bytes = try tmp.dir.readFileAlloc(testing.io, "wayland-test", testing.allocator, .limited(128));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("not this socket", bytes);
}

test "real client grows admitted resources past the prototype bound without eager allocation" {
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], testing.allocator, &sequence, .{ .client_objects = 1024, .server_objects = 128, .globals = 64 });
    defer peer.close();
    try expect(peer.client_resources.capacity < 32);
    try equal(@as(usize, 0), peer.server_resources.capacity);
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    var registries: [300]wl.Registry = undefined;
    for (&registries) |*registry| registry.* = try display.getRegistry(s);
    try conn.flush();
    for (0..400) |_| {
        try peer.turn();
        // zig-audit: acknowledge discard
        // reason: The bounded growing-registry fixture may receive partial data on any turn; final exact admitted registry inventory determines completion.
        _ = try conn.readSome();
        // zig-audit: acknowledge discard
        // reason: The bounded growing-registry fixture checks exact resource existence and ordered stamps, not per-turn event counts.
        _ = try conn.dispatchPending();
        if (peer.resource(registries[registries.len - 1].id) != null and !peer.writable()) break;
    }
    var previous: u64 = 0;
    for (registries) |registry| {
        const actual = peer.resource(registry.id) orelse return error.MissingResource;
        try equal(&wl.Registry.interface, actual.interface);
        try equal(@as(u32, 1), actual.version);
        try expect(actual.stamp > previous);
        previous = actual.stamp;
    }
    try expect(@backingInt(registries[registries.len - 1].id) > 255);
    try expect(peer.client_resources.capacity < peer.limits.client_objects);
    try equal(@as(usize, 0), peer.server_resources.capacity);
}

test "explicit admission bound and allocator failure preserve exact descriptor ownership" {
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
    defer _ = linux.close(fds[0]);
    defer if (fds[1] >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup runs only if this exact fixture descriptor was not already moved or explicitly retired.
        _ = linux.close(fds[1]);
    };
    const original = fds[1];
    try testing.expectError(error.InvalidLimits, server.Peer.adopt(&fds[1], testing.allocator, &sequence, .{ .client_objects = 1 }));
    try equal(original, fds[1]);
    var failed = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, server.Peer.adopt(&fds[1], failed.allocator(), &sequence, .{}));
    try equal(original, fds[1]);
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var peer = try server.Peer.adopt(&fds[1], failing.allocator(), &sequence, .{ .client_objects = 128 });
    defer peer.close();
    try equal(@as(i32, -1), fds[1]);
    // An in-range request needing growth encounters a real allocator refusal.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    var request: [12]u8 = undefined;
    protocol.wire.encode(&request, .display, 1, &.{.{ .new_id = @fromBackingInt(100) }});
    try write(fds[0], &request);
    try testing.expectError(error.OutOfMemory, peer.turn());
    try equal(@as(i32, -1), peer.fd);
    try equal(linux.E.BADF, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));

    var bounded_fds = try pair();
    // zig-audit: acknowledge discard
    // reason: The bounded admission witness retains its raw sending endpoint until the peer refusal completes.
    defer _ = linux.close(bounded_fds[0]);
    var bounded_peer = try server.Peer.adopt(&bounded_fds[1], testing.allocator, &sequence, .{ .client_objects = 32 });
    defer bounded_peer.close();
    const before = bounded_peer.client_resources.capacity;
    protocol.wire.encode(&request, .display, 1, &.{.{ .new_id = @fromBackingInt(32) }});
    try write(bounded_fds[0], &request);
    try bounded_peer.turn();
    try expect(bounded_peer.terminal and bounded_peer.writable());
    try equal(before, bounded_peer.client_resources.capacity);
    try expect(bounded_peer.resource(@fromBackingInt(32)) == null);
    try bounded_peer.turn();
    try equal(@as(i32, -1), bounded_peer.fd);
}

test "real wrong-interface request is refused before its role handler" {
    const Probe = struct {
        name: u32 = 0,
        calls: usize = 0,

        fn registry(self: *@This(), _: *Connection, _: wl.Registry, event: wl.Registry.Event) !void {
            if (event == .global and std.mem.eql(u8, event.global.interface, wl.DataDeviceManager.interface.name))
                self.name = event.global.name;
        }

        fn request(_: *server.Peer, _: protocol.ObjectId, self: *@This(), _: wl.DataDeviceManager.Request) !void {
            self.calls += 1;
        }
    };
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], testing.allocator, &sequence, .{});
    defer peer.close();
    var probe: Probe = .{};
    try peer.registerGlobal(server.Global.init(9, wl.DataDeviceManager, 3, &probe, .{ .request = Probe.request }));
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const session = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = session.display().stamp }).getRegistry(session);
    try conn.setListener(registry, &probe, Probe.registry);
    try pump(&peer, conn);
    const manager = try registry.bind(session, probe.name, wl.DataDeviceManager, 3);
    try pump(&peer, conn);
    // A real get_data_device message whose seat ID is actually wl_display.
    // Bypass only the intentionally type-safe client send path.
    const spec = wl.DataDeviceManager.interface.requests[1];
    const args: []const protocol.Arg = &.{ .{ .new_id = @fromBackingInt(100) }, .{ .object = .display } };
    var bytes: [16]u8 = undefined;
    try equal(@as(u16, bytes.len), try protocol.wire.encodedSize(spec.args, args));
    protocol.wire.encode(&bytes, manager.id, 1, args);
    try write(fds[0], &bytes);
    try peer.turn();
    try peer.turn();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(usize, 0), probe.calls);
    try equal(@as(u32, 0), conn.protocolError().?.code);
    try equal(manager.id, conn.protocolError().?.object);
}

test "unsupported negotiated core request reports exact display invalid_method" {
    const Probe = struct {
        name: u32 = 0,
        calls: usize = 0,
        fn registry(self: *@This(), _: *Connection, _: wl.Registry, event: wl.Registry.Event) !void {
            if (event == .global and std.mem.eql(u8, event.global.interface, wl.Seat.interface.name)) self.name = event.global.name;
        }
        fn request(_: *server.Peer, _: protocol.ObjectId, self: *@This(), _: wl.Seat.Request) !void {
            self.calls += 1;
        }
    };
    var sequence: server.DisplaySequence = .{};
    var fds = try pair();
    var peer = try server.Peer.adopt(&fds[1], testing.allocator, &sequence, .{});
    defer peer.close();
    var probe: Probe = .{};
    try peer.registerGlobal(server.Global.init(9, wl.Seat, 7, &probe, .{ .request = Probe.request }));
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const session = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = session.display().stamp }).getRegistry(session);
    try conn.setListener(registry, &probe, Probe.registry);
    try pump(&peer, conn);
    const seat = try registry.bind(session, probe.name, wl.Seat, 1);
    try pump(&peer, conn);
    // v1 cannot release a seat (introduced in v5). Exercise the real schema
    // gate without bypassing or invoking the admitted role callback.
    var bytes: [8]u8 = undefined;
    (protocol.wire.Header{ .object = seat.id, .opcode = 3, .size = 8 }).encode(&bytes);
    try write(fds[0], &bytes);
    try peer.turn();
    try peer.turn();
    try expect(try conn.readSome() == .transferred);
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(protocol.ObjectId.display, conn.protocolError().?.object);
    try equal(@as(u32, 1), conn.protocolError().?.code);
    try equal(@as(usize, 0), probe.calls);
}

test "surface retirement fences requests and orders exact pointer leave before delete_id" {
    const Probe = struct {
        compositor_name: u32 = 0,
        seat_name: u32 = 0,
        pointer: ?wl.Pointer = null,
        leaves: usize = 0,
        retired: bool = false,
        fn registry(self: *@This(), _: *Connection, _: wl.Registry, event: wl.Registry.Event) !void {
            if (event != .global) return;
            if (std.mem.eql(u8, event.global.interface, wl.Compositor.interface.name)) self.compositor_name = event.global.name;
            if (std.mem.eql(u8, event.global.interface, wl.Seat.interface.name)) self.seat_name = event.global.name;
        }
        fn compositor(peer: *server.Peer, parent: protocol.ObjectId, self: *@This(), request: wl.Compositor.Request) !void {
            switch (request) {
                .create_surface => |r| try expect(try peer.admitResource(r.id, wl.Surface, peer.resource(parent).?.version, self, .{ .request = surfaceRequest, .destroy = surfaceRetired })),
                else => return error.UnexpectedRequest,
            }
        }
        fn seat(peer: *server.Peer, parent: protocol.ObjectId, self: *@This(), request: wl.Seat.Request) !void {
            switch (request) {
                .get_pointer => |r| {
                    try expect(try peer.admitResource(r.id, wl.Pointer, peer.resource(parent).?.version, self, .{ .request = pointerRequest }));
                    self.pointer = peer.resolve(r.id, wl.Pointer).?;
                },
                else => return error.UnexpectedRequest,
            }
        }
        fn pointerRequest(_: *server.Peer, _: protocol.ObjectId, _: *@This(), _: wl.Pointer.Request) !void {
            return error.UnexpectedRequest;
        }
        fn surfaceRequest(peer: *server.Peer, id: protocol.ObjectId, _: *@This(), request: wl.Surface.Request) !void {
            if (request != .destroy) return error.UnexpectedRequest;
            try peer.retireResource(id, peer.resource(id).?.stamp);
        }
        fn surfaceRetired(peer: *server.Peer, id: protocol.ObjectId, resource: server.Resource, self: *@This(), reason: server.DestroyReason) void {
            if (reason != .retired) return;
            std.debug.assert(peer.resource(id) == null);
            const handle: protocol.Handle = .{ .id = id, .stamp = resource.stamp };
            const surface = peer.resolveEventTarget(handle, wl.Surface).?;
            // zig-audit: acknowledge catch_unreachable
            // reason: In this private fixture the pointer and retiring surface occurrence are already admitted and the ordinary output budget is available; missing leave is a test invariant failure.
            self.pointer.?.sendLeave(peer, 7, surface) catch unreachable;
            self.retired = true;
        }
        fn pointerEvent(self: *@This(), _: *Connection, _: wl.Pointer, event: wl.Pointer.Event) !void {
            if (event != .leave or event.leave.serial != 7) return error.UnexpectedEvent;
            self.leaves += 1;
        }
    };
    var sequence: server.DisplaySequence = .{};
    var sockets = try pair();
    var peer = try server.Peer.adopt(&sockets[1], testing.allocator, &sequence, .{});
    defer peer.close();
    var probe: Probe = .{};
    try peer.registerGlobal(server.Global.init(10, wl.Compositor, 6, &probe, .{ .request = Probe.compositor }));
    try peer.registerGlobal(server.Global.init(11, wl.Seat, 7, &probe, .{ .request = Probe.seat }));
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, sockets[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const session = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = session.display().stamp }).getRegistry(session);
    try conn.setListener(registry, &probe, Probe.registry);
    try pump(&peer, conn);
    const compositor = try registry.bind(session, probe.compositor_name, wl.Compositor, 6);
    const seat = try registry.bind(session, probe.seat_name, wl.Seat, 7);
    const pointer = try seat.getPointer(session);
    try conn.setListener(pointer, &probe, Probe.pointerEvent);
    const surface = try compositor.createSurface(session);
    try pump(&peer, conn);
    const original = peer.resolve(surface.id, wl.Surface).?;
    try surface.destroy(session);
    try pump(&peer, conn);
    try expect(probe.retired and probe.leaves == 1);
    try expect(peer.resolveEventTarget(protocol.handle(original), wl.Surface) == null);
}
