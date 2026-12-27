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
    shm_name: u32 = 0,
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
    try fresh.destroyRegistry(s, before_delete);
    try fresh.destroyRegistry(s, new_registry);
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

fn sendRight(fd: i32, bytes: []const u8, right: i32) !void {
    var control: [std.mem.alignForward(usize, @sizeOf(linux.cmsghdr) + @sizeOf(i32), @alignOf(linux.cmsghdr))]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    const header: *linux.cmsghdr = @ptrCast(&control);
    header.* = .{ .len = @sizeOf(linux.cmsghdr) + @sizeOf(i32), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(control[@sizeOf(linux.cmsghdr)..][0..@sizeOf(i32)], std.mem.asBytes(&right));
    var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    try equal(bytes.len, linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL));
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
    try sendRight(fds[0], &msg_bytes, pipe[1]);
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

fn backing(size: usize) !i32 {
    const rc = linux.memfd_create("private-shm-pool-test", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.Memfd;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    try equal(@as(usize, 0), linux.ftruncate(fd, @intCast(size)));
    return fd;
}

/// The test borrows only kernel identity, never reads the mapped bytes.
const PoolWitness = struct {
    fd: i32,
    address: [*]u8,
    fn get(peer: *const server.Peer, id: protocol.ObjectId) !PoolWitness {
        for (peer.pools) |slot| if (slot != null and slot.?.id == id) {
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
    return registry.bind(s, trace.shm_name, wl.Shm, 1);
}

test "typed pool accepts duplicate and move in order, resizes, retires and disconnects" {
    var fds = try pair();
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
    var owner: ?*client.TestOwner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer if (owner) |value| value.deinit();
    const conn = owner.?.conn;
    const shm = try shmBind(&peer, conn);
    const original = try backing(8192);
    defer _ = linux.close(original);
    var transferred = try backing(4096);
    defer if (transferred >= 0) {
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
    try pump(&peer, conn);
    try equal(@as(usize, 1), trace.done);
    try equal(@as(?usize, 4096), peer.poolSize(first.id));
    try equal(@as(?usize, 4096), peer.poolSize(second.id));
    const a = try PoolWitness.get(&peer, first.id);
    const b = try PoolWitness.get(&peer, second.id);
    try expect(a.fd != b.fd and a.fd != original);
    try a.live();
    try b.live();
    try equal(@as(usize, 0), peer.incoming_fd_count);

    try first.resize(s, 8192);
    try conn.flush();
    try peer.turn();
    try equal(@as(?usize, 8192), peer.poolSize(first.id));
    const resized = try PoolWitness.get(&peer, first.id);
    try equal(a.fd, resized.fd);
    try expect(a.address != resized.address);
    var page: [1]u8 = undefined;
    try equal(linux.E.NOMEM, linux.errno(linux.mincore(a.address, 1, &page)));
    try resized.live();

    try first.destroy(s);
    try conn.flush();
    try peer.turn();
    try equal(@as(?usize, null), peer.poolSize(first.id));
    try resized.retired();
    try b.live();
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
    try pump(&peer, conn);
    // No destroy request for the second pool: disconnect retires its mapping
    // and descriptor once, independently from the first pool's lifecycle.
    owner.?.deinit();
    owner = null;
    try testing.expectError(error.ConnectionClosed, peer.turn());
    try b.retired();
}

test "non-regular backing is refused and transferred pipe endpoint closes" {
    var fds = try pair();
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(&peer, conn);
    var pipe: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer _ = linux.close(pipe[0]);
    defer if (pipe[1] >= 0) {
        _ = linux.close(pipe[1]);
    };
    const pool = try shm.createPool(conn.requests(), .{ .move = &pipe[1] }, 4096);
    try conn.flush();
    try equal(@as(i32, -1), pipe[1]);
    var byte: [1]u8 = undefined;
    try equal(linux.E.AGAIN, linux.errno(linux.read(pipe[0], &byte, 1)));
    try peer.turn();
    try equal(@as(usize, 0), linux.read(pipe[0], &byte, 1));
    try equal(@as(?usize, null), peer.poolSize(pool.id));
    try peer.turn();
    _ = try conn.readSome();
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(shm.id, conn.protocolError().?.object);
    try equal(@as(u32, 2), conn.protocolError().?.code);
}

test "undersized pool backing refuses actual typed request" {
    var fds = try pair();
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(&peer, conn);
    var fd = try backing(4096);
    defer if (fd >= 0) {
        _ = linux.close(fd);
    };
    const pool = try shm.createPool(conn.requests(), .{ .move = &fd }, 8192);
    try equal(@as(i32, -1), fd);
    try conn.flush();
    try peer.turn();
    try equal(@as(?usize, null), peer.poolSize(pool.id));
    try equal(@as(usize, 0), peer.incoming_fd_count);
    try peer.turn();
    _ = try conn.readSome();
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(u32, 2), conn.protocolError().?.code);
}

test "fragmented pool request retains queued FD until complete request" {
    var fds = try pair();
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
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

    var original = try backing(4096);
    defer if (original >= 0) {
        _ = linux.close(original);
    };
    const pool_args: []const protocol.Arg = &.{ .{ .new_id = pool }, .{ .fd = original }, .{ .int = 4096 } };
    const pool_size = try protocol.wire.encodedSize(wl.Shm.interface.requests[0].args, pool_args);
    protocol.wire.encode(request[0..pool_size], shm, 0, pool_args);
    try sendRight(fds[0], request[0..5], original);
    _ = linux.close(original);
    original = -1;
    try peer.turn();
    try equal(@as(usize, 1), peer.incoming_fd_count);
    try equal(@as(?usize, null), peer.poolSize(pool));
    const queued = peer.incoming_fds[0];
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(queued, linux.F.GETFD, 0)));
    try write(fds[0], request[5..pool_size]);
    try peer.turn();
    try equal(@as(usize, 0), peer.incoming_fd_count);
    try equal(@as(?usize, 4096), peer.poolSize(pool));
    const witness = try PoolWitness.get(&peer, pool);
    try equal(queued, witness.fd);
    try witness.live();
    peer.close();
    try witness.retired();
}

test "malformed fragmented request closes queued descriptor before fatal reply" {
    var fds = try pair();
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
    defer _ = linux.close(fds[0]);
    var pipe: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer _ = linux.close(pipe[0]);
    defer if (pipe[1] >= 0) {
        _ = linux.close(pipe[1]);
    };
    var message: [8]u8 = undefined;
    (protocol.wire.Header{ .object = .display, .opcode = 0, .size = 4 }).encode(&message);
    try sendRight(fds[0], message[0..5], pipe[1]);
    _ = linux.close(pipe[1]);
    pipe[1] = -1;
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
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(&peer, conn);
    const original = try backing(4096);
    defer _ = linux.close(original);
    var pools: [server.pool_limit]wl.ShmPool = undefined;
    for (&pools) |*pool| pool.* = try shm.createPool(conn.requests(), .{ .duplicate = original }, 4096);
    try pump(&peer, conn);
    var witnesses: [server.pool_limit]PoolWitness = undefined;
    for (&witnesses, pools) |*witness, pool| {
        witness.* = try PoolWitness.get(&peer, pool.id);
        try witness.live();
    }
    const refused = try shm.createPool(conn.requests(), .{ .duplicate = original }, 4096);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try equal(@as(?usize, null), peer.poolSize(refused.id));
    try equal(@as(usize, 0), peer.incoming_fd_count);
    try peer.turn();
    for (witnesses) |witness| try witness.retired();
    _ = try conn.readSome();
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(@as(u32, 2), conn.protocolError().?.code);
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(original, linux.F.GETFD, 0)));
}

test "private pool role refuses buffer creation and retires its backing" {
    var fds = try pair();
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
    const owner = try client.TestOwner.fromFd(testing.allocator, testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const shm = try shmBind(&peer, conn);
    var fd = try backing(4096);
    defer if (fd >= 0) {
        _ = linux.close(fd);
    };
    const pool = try shm.createPool(conn.requests(), .{ .move = &fd }, 4096);
    try pump(&peer, conn);
    const witness = try PoolWitness.get(&peer, pool.id);
    try witness.live();
    _ = try pool.createBuffer(conn.requests(), 0, 8, 8, 32, .argb8888);
    try conn.flush();
    try peer.turn();
    try expect(peer.terminal);
    try peer.turn();
    try witness.retired();
    _ = try conn.readSome();
    try testing.expectError(error.ProtocolError, conn.dispatchPending());
    try equal(pool.id, conn.protocolError().?.object);
}
