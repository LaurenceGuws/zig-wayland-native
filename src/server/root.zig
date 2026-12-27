//! Experimental server role for explicitly adopted private Unix stream peers.
//! This is not a compositor, a listener, or a general protocol dispatcher.
const std = @import("std");
const linux = std.os.linux;
const protocol = @import("protocol");
const wire = protocol.wire;
const core = protocol.core;
const wl = @import("wayland-protocols").wl;
const socket = @import("socket");
const Fd = protocol.Fd;
const Id = protocol.ObjectId;

/// A fixed per-connection bound; no sparse attacker-controlled allocation.
pub const object_limit = 256;
const global_name = 1;
const shm_name = 2;
const Object = enum { vacant, display, registry, fixes, shm, pool, retiring };

/// Private experimental pool admission, not a renderer or buffer authority.
pub const pool_limit = 8;
pub const pool_max_bytes = 16 * 1024 * 1024;
const Pool = struct {
    id: Id,
    fd: Fd,
    memory: []align(std.heap.page_size_min) u8,

    fn map(fd: Fd, size: usize) ![]align(std.heap.page_size_min) u8 {
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &stat)) != .SUCCESS or
            !stat.mask.TYPE or !stat.mask.SIZE or stat.mode & linux.S.IFMT != linux.S.IFREG or stat.size < size)
            return error.InvalidBacking;
        const mapped = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(mapped) != .SUCCESS) return error.InvalidBacking;
        // No mapped byte is read or written by this private pool owner.
        return @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(mapped))[0..size];
    }

    fn close(pool: *const Pool) void {
        _ = linux.munmap(pool.memory.ptr, pool.memory.len);
        _ = linux.close(pool.fd);
    }
};

/// One exclusively transferred peer. The owner must keep this value stable and
/// close it exactly once. No other thread or descriptor alias may access it.
pub const Peer = struct {
    fd: Fd = -1,
    objects: [object_limit]Object = @splat(.vacant),
    incoming: [wire.max_message_size]u8 = undefined,
    incoming_len: usize = 0,
    incoming_fds: [wire.max_fds_out]Fd = undefined,
    incoming_fd_count: usize = 0,
    shm_pools: bool = false,
    pools: [pool_limit]?Pool = @splat(null),
    outgoing: [wire.max_message_size * 2]u8 = undefined,
    outgoing_len: usize = 0,
    outgoing_head: usize = 0,
    serial: u32 = 0,
    terminal: bool = false,

    /// Validate and consume a caller-owned connected Unix stream.
    pub fn adopt(source: *Fd) !Peer {
        try socket.validate(source.*);
        var peer: Peer = .{ .fd = source.* };
        peer.objects[1] = .display;
        source.* = -1;
        return peer;
    }

    /// Explicit private pool-only experiment: wl_shm is otherwise absent.
    pub fn adoptShmPools(source: *Fd) !Peer {
        var peer = try adopt(source);
        peer.shm_pools = true;
        return peer;
    }

    fn discardFds(peer: *Peer) void {
        for (peer.incoming_fds[0..peer.incoming_fd_count]) |fd| _ = linux.close(fd);
        peer.incoming_fd_count = 0;
    }

    pub fn close(peer: *Peer) void {
        peer.discardFds();
        for (peer.pools) |pool| if (pool) |value| value.close();
        if (peer.fd >= 0) _ = linux.close(peer.fd);
        peer.* = .{};
    }

    pub fn writable(peer: *const Peer) bool {
        return peer.outgoing_head < peer.outgoing_len;
    }

    pub fn readable(peer: *const Peer) bool {
        return peer.fd >= 0 and !peer.terminal and !peer.writable();
    }

    /// One nonblocking turn. Queue and flush ordered events before admitting
    /// further ingress; a short write retains the exact unsent suffix.
    pub fn turn(peer: *Peer) !void {
        if (peer.fd < 0) return error.ConnectionClosed;
        if (peer.writable()) {
            try peer.flush();
            return;
        }
        if (peer.terminal) {
            peer.close();
            return;
        }
        peer.dispatch() catch |err| {
            peer.close();
            return err;
        };
        if (peer.writable() or peer.terminal) return;
        peer.receive() catch |err| {
            peer.close();
            return err;
        };
        if (!peer.terminal) peer.dispatch() catch |err| {
            peer.close();
            return err;
        };
    }

    fn emit(peer: *Peer, id: Id, iface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg) !void {
        const size = try wire.encodedSize(iface.events[opcode].args, args);
        if (size > peer.outgoing.len - peer.outgoing_len) return error.OutputCapacity;
        wire.encode(peer.outgoing[peer.outgoing_len..][0..size], id, opcode, args);
        peer.outgoing_len += size;
    }

    fn flush(peer: *Peer) !void {
        const remaining = peer.outgoing[peer.outgoing_head..peer.outgoing_len];
        const rc = linux.sendto(peer.fd, remaining.ptr, remaining.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) {
                peer.close();
                return error.ConnectionClosed;
            },
            .AGAIN, .INTR => return,
            else => {
                peer.close();
                return error.ConnectionClosed;
            },
        }
        peer.outgoing_head += rc;
        if (!peer.writable()) {
            peer.outgoing_head = 0;
            peer.outgoing_len = 0;
            // On the same stream the ID can only be re-admitted in a later
            // turn, after its ordered delete_id has been sent.
            for (&peer.objects) |*slot| if (slot.* == .retiring) {
                slot.* = .vacant;
            };
            if (peer.terminal) peer.close();
        }
    }

    fn refuse(peer: *Peer, id: Id, code: u32, message: [:0]const u8) !void {
        try peer.emit(.display, &core.display, core.display_event.@"error", &.{ .{ .object = id }, .{ .uint = code }, .{ .string = message } });
        peer.terminal = true;
        peer.discardFds();
    }

    /// SCM_RIGHTS follows request order, not recvmsg boundaries. Queue
    /// received descriptors separately from bytes until the schema consumes
    /// them; every excess/truncated or refused descriptor is retired.
    fn receive(peer: *Peer) !void {
        var control: [std.mem.alignForward(usize, @sizeOf(linux.cmsghdr) + wire.max_fds_out * @sizeOf(Fd), @alignOf(linux.cmsghdr))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov: [1]std.posix.iovec = .{.{ .base = peer.incoming[peer.incoming_len..].ptr, .len = peer.incoming.len - peer.incoming_len }};
        var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const rc = linux.recvmsg(peer.fd, &msg, linux.MSG.CMSG_CLOEXEC | linux.MSG.DONTWAIT);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return,
            else => return error.ConnectionClosed,
        }
        var offset: usize = 0;
        var refused_fds = false;
        while (offset + @sizeOf(linux.cmsghdr) <= msg.controllen) {
            const header: *align(1) const linux.cmsghdr = @ptrCast(control[offset..].ptr);
            if (header.len < @sizeOf(linux.cmsghdr) or header.len > msg.controllen - offset) break;
            if (header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS) {
                const data = control[offset + @sizeOf(linux.cmsghdr) .. offset + header.len];
                var n: usize = 0;
                while (n + @sizeOf(Fd) <= data.len) : (n += @sizeOf(Fd)) {
                    const fd = std.mem.readInt(Fd, data[n..][0..@sizeOf(Fd)], @import("builtin").cpu.arch.endian());
                    if (!peer.shm_pools or peer.incoming_fd_count == peer.incoming_fds.len) {
                        _ = linux.close(fd);
                        refused_fds = true;
                    } else {
                        peer.incoming_fds[peer.incoming_fd_count] = fd;
                        peer.incoming_fd_count += 1;
                    }
                }
            }
            offset += std.mem.alignForward(usize, header.len, @alignOf(linux.cmsghdr));
        }
        if (refused_fds or msg.flags & linux.MSG.CTRUNC != 0) return peer.refuse(.display, 1, "descriptor admission refused");
        if (rc == 0) return error.ConnectionClosed;
        peer.incoming_len += rc;
    }

    fn object(peer: *const Peer, id: Id) Object {
        const index = @backingInt(id);
        if (index >= object_limit) return .vacant;
        return peer.objects[index];
    }

    fn validateNew(peer: *Peer, id: Id) !bool {
        const index = @backingInt(id);
        if (index <= 1 or id.isServer() or peer.object(id) != .vacant) {
            try peer.refuse(.display, 0, "invalid new object");
            return false;
        }
        if (index >= object_limit) {
            try peer.refuse(.display, 2, "object limit");
            return false;
        }
        return true;
    }

    fn admit(peer: *Peer, id: Id, kind: Object) !bool {
        if (!try peer.validateNew(id)) return false;
        peer.objects[@backingInt(id)] = kind;
        return true;
    }

    fn findPool(peer: *Peer, id: Id) ?*?Pool {
        for (&peer.pools) |*slot| if (slot.* != null and slot.*.?.id == id) return slot;
        return null;
    }

    fn createPool(peer: *Peer, shm: Id, id: Id, size: i32) !void {
        if (size <= 0 or size > pool_max_bytes) return peer.refuse(shm, 1, "invalid pool size");
        const slot = for (&peer.pools) |*slot| {
            if (slot.* == null) break slot;
        } else return peer.refuse(.display, 2, "pool limit");
        if (!try peer.validateNew(id)) return;
        // No resource or FD transfer before exact request admission checks.
        const fd = peer.incoming_fds[0];
        const memory = Pool.map(fd, @intCast(size)) catch return peer.refuse(shm, 2, "invalid pool backing");
        slot.* = .{ .id = id, .fd = fd, .memory = memory };
        peer.objects[@backingInt(id)] = .pool;
        // Ownership passes from the FIFO to this exact pool once, only after
        // the mapping and object admission both succeeded.
        peer.incoming_fd_count -= 1;
        std.mem.copyForwards(Fd, peer.incoming_fds[0..peer.incoming_fd_count], peer.incoming_fds[1..][0..peer.incoming_fd_count]);
    }

    fn resizePool(peer: *Peer, id: Id, size: i32) !void {
        const slot = peer.findPool(id).?;
        const pool = &slot.*.?;
        if (size <= 0 or size > pool_max_bytes or size <= pool.memory.len) return peer.refuse(id, 1, "invalid pool resize");
        const memory = Pool.map(pool.fd, @intCast(size)) catch return peer.refuse(id, 1, "invalid pool backing size");
        _ = linux.munmap(pool.memory.ptr, pool.memory.len);
        pool.memory = memory;
    }

    /// Observation exposes only extent, no mapping or FD ownership.
    pub fn poolSize(peer: *const Peer, id: Id) ?usize {
        for (peer.pools) |slot| if (slot != null and slot.?.id == id) return slot.?.memory.len;
        return null;
    }

    fn retire(peer: *Peer, id: Id) !void {
        try peer.emit(.display, &core.display, core.display_event.delete_id, &.{.{ .uint = @backingInt(id) }});
        peer.objects[@backingInt(id)] = .retiring;
    }

    /// Consume one complete request at a time. Incomplete messages retain
    /// their prefix; no request becomes an object before schema validation.
    fn dispatch(peer: *Peer) !void {
        while (!peer.writable() and !peer.terminal and peer.incoming_len >= wire.header_size) {
            const h = wire.Header.decode(peer.incoming[0..wire.header_size]);
            if (h.size < wire.header_size or h.size > wire.max_message_size or h.size % 4 != 0)
                return peer.refuse(.display, 1, "invalid message size");
            if (peer.incoming_len < h.size) return;
            const kind = peer.object(h.object);
            const iface: *const protocol.Interface = switch (kind) {
                .display => &core.display,
                .registry => &core.registry,
                .fixes => &wl.Fixes.interface,
                .shm => &wl.Shm.interface,
                .pool => &wl.ShmPool.interface,
                else => return peer.refuse(.display, 0, "unknown object"),
            };
            if (h.opcode >= iface.requests.len or iface.requests[h.opcode].since > 1)
                return peer.refuse(h.object, 1, "unsupported request");
            const spec = iface.requests[h.opcode];
            const fd_count = spec.fdCount();
            if (peer.incoming_fd_count < fd_count) {
                if (peer.incoming_len == peer.incoming.len) return peer.refuse(h.object, 1, "missing descriptor");
                return;
            }
            var args: [wire.max_args]protocol.Arg = undefined;
            wire.decodeArgs(peer.incoming[wire.header_size..h.size], spec.args, peer.incoming_fds[0..fd_count], args[0..spec.args.len]) catch
                return peer.refuse(h.object, 1, "invalid arguments");
            switch (kind) {
                .display => switch (h.opcode) {
                    core.display_request.sync => {
                        const id = args[0].new_id;
                        if (try peer.admit(id, .retiring)) {
                            peer.serial +%= 1;
                            try peer.emit(id, &core.callback, 0, &.{.{ .uint = peer.serial }});
                            try peer.retire(id);
                        }
                    },
                    core.display_request.get_registry => {
                        const id = args[0].new_id;
                        if (try peer.admit(id, .registry)) {
                            try peer.emit(id, &core.registry, 0, &.{ .{ .uint = global_name }, .{ .string = wl.Fixes.interface.name }, .{ .uint = 1 } });
                            if (peer.shm_pools)
                                try peer.emit(id, &core.registry, 0, &.{ .{ .uint = shm_name }, .{ .string = wl.Shm.interface.name }, .{ .uint = 1 } });
                        }
                    },
                    else => unreachable,
                },
                .registry => {
                    if (args[2].uint != 1) return peer.refuse(h.object, 0, "unknown global or version");
                    const name = args[1].string.?;
                    if (args[0].uint == global_name and std.mem.eql(u8, name, wl.Fixes.interface.name)) {
                        _ = try peer.admit(args[3].new_id, .fixes);
                    } else if (peer.shm_pools and args[0].uint == shm_name and std.mem.eql(u8, name, wl.Shm.interface.name)) {
                        // Only pool ownership is implemented in this opt-in
                        // private role; do not advertise pixel format support.
                        _ = try peer.admit(args[3].new_id, .shm);
                    } else return peer.refuse(h.object, 0, "unknown global or version");
                },
                .fixes => switch (h.opcode) {
                    0 => try peer.retire(h.object),
                    1 => {
                        const id = args[0].object;
                        if (peer.object(id) != .registry) return peer.refuse(h.object, 0, "unknown registry");
                        try peer.retire(id);
                    },
                    else => unreachable,
                },
                .shm => try peer.createPool(h.object, args[0].new_id, args[2].int),
                .pool => switch (h.opcode) {
                    0 => return peer.refuse(h.object, 0, "buffer creation unsupported in pool-only role"),
                    1 => {
                        const slot = peer.findPool(h.object).?;
                        slot.*.?.close();
                        slot.* = null;
                        try peer.retire(h.object);
                    },
                    2 => try peer.resizePool(h.object, args[0].int),
                    else => unreachable,
                },
                else => unreachable,
            }
            peer.incoming_len -= h.size;
            std.mem.copyForwards(u8, peer.incoming[0..peer.incoming_len], peer.incoming[h.size..][0..peer.incoming_len]);
        }
    }
};
