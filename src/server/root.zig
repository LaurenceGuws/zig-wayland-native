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
const compositor_name = 3;
/// An admitted resource's actual protocol and negotiated version. A stamp
/// distinguishes occurrences of the same wire ID within one live peer.
pub const Resource = struct {
    interface: *const protocol.Interface,
    version: u32,
    stamp: u64,
};
const Slot = union(enum) { vacant, live: Resource, retiring };

/// Private SHM backing admission, not a renderer. Slots retain independent
/// wire-pool and buffer references until their final owning resource retires.
pub const pool_limit = 8;
pub const pool_max_bytes = 16 * 1024 * 1024;
pub const buffer_limit = 64;
const Pool = struct {
    id: ?Id,
    buffer_refs: usize = 0,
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

const Buffer = struct {
    id: ?Id,
    pending_refs: usize = 0,
    committed_refs: usize = 0,
    backing: usize,
    offset: usize,
    width: usize,
    height: usize,
    stride: usize,
    format: wl.Shm.Format,
};

pub const surface_limit = 32;
const Attachment = struct {
    buffer: usize,
    x: i32,
    y: i32,
};
const Pending = union(enum) {
    unchanged,
    detach,
    attach: Attachment,
};
const Surface = struct {
    id: Id,
    pending: Pending = .unchanged,
    committed: ?Attachment = null,
};

/// One exclusively transferred peer. The owner must keep this value stable and
/// close it exactly once. No other thread or descriptor alias may access it.
pub const Peer = struct {
    fd: Fd = -1,
    resources: [object_limit]Slot = @splat(.vacant),
    resource_stamp: u64 = 0,
    incoming: [wire.max_message_size]u8 = undefined,
    incoming_len: usize = 0,
    incoming_fds: [wire.max_fds_out]Fd = undefined,
    incoming_fd_count: usize = 0,
    shm_pools: bool = false,
    pools: [pool_limit]?Pool = @splat(null),
    buffers: [buffer_limit]?Buffer = @splat(null),
    surfaces: [surface_limit]?Surface = @splat(null),
    outgoing: [wire.max_message_size * 2]u8 = undefined,
    outgoing_len: usize = 0,
    outgoing_head: usize = 0,
    serial: u32 = 0,
    terminal: bool = false,

    /// Validate and consume a caller-owned connected Unix stream.
    pub fn adopt(source: *Fd) !Peer {
        try socket.validate(source.*);
        var peer: Peer = .{ .fd = source.* };
        try peer.installResource(.display, &wl.Display.interface, 1);
        source.* = -1;
        return peer;
    }

    /// Explicit private SHM lifetime experiment: wl_shm is otherwise absent.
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
            for (&peer.resources) |*slot| if (slot.* == .retiring) {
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

    /// Read-only observation of a currently live resource. A retiring
    /// resource cannot be resolved or re-admitted until ordered delete_id.
    pub fn resource(peer: *const Peer, id: Id) ?Resource {
        const index = @backingInt(id);
        if (index >= object_limit) return null;
        return switch (peer.resources[index]) {
            .live => |value| value,
            else => null,
        };
    }

    fn validateNew(peer: *Peer, id: Id) !bool {
        const index = @backingInt(id);
        if (index <= 1 or id.isServer() or (index < object_limit and peer.resources[index] != .vacant)) {
            try peer.refuse(.display, 0, "invalid new object");
            return false;
        }
        if (index >= object_limit) {
            try peer.refuse(.display, 2, "object limit");
            return false;
        }
        return true;
    }

    fn installResource(peer: *Peer, id: Id, iface: *const protocol.Interface, version: u32) !void {
        const slot = &peer.resources[@backingInt(id)];
        std.debug.assert(slot.* == .vacant and version > 0 and version <= iface.version);
        peer.resource_stamp = std.math.add(u64, peer.resource_stamp, 1) catch return error.ResourceIdentityExhausted;
        slot.* = .{ .live = .{ .interface = iface, .version = version, .stamp = peer.resource_stamp } };
    }

    fn admit(peer: *Peer, id: Id, iface: *const protocol.Interface, version: u32) !bool {
        if (!try peer.validateNew(id)) return false;
        try peer.installResource(id, iface, version);
        return true;
    }

    fn findPool(peer: *const Peer, id: Id) ?usize {
        for (peer.pools, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
        return null;
    }

    fn findBuffer(peer: *const Peer, id: Id) ?usize {
        for (peer.buffers, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
        return null;
    }

    fn releaseBacking(peer: *Peer, index: usize) void {
        const slot = &peer.pools[index];
        const pool = &slot.*.?;
        if (pool.id == null and pool.buffer_refs == 0) {
            pool.close();
            slot.* = null;
        }
    }

    fn destroyPool(peer: *Peer, id: Id) !void {
        const index = peer.findPool(id).?;
        peer.pools[index].?.id = null;
        peer.releaseBacking(index);
        try peer.retire(id);
    }

    fn releaseBuffer(peer: *Peer, index: usize) void {
        const slot = &peer.buffers[index];
        const buffer = &slot.*.?;
        if (buffer.id != null or buffer.pending_refs != 0 or buffer.committed_refs != 0) return;
        const backing = buffer.backing;
        slot.* = null;
        const pool = &peer.pools[backing].?;
        std.debug.assert(pool.buffer_refs > 0);
        pool.buffer_refs -= 1;
        peer.releaseBacking(backing);
    }

    fn destroyBuffer(peer: *Peer, id: Id) !void {
        const index = peer.findBuffer(id).?;
        const buffer = &peer.buffers[index].?;
        buffer.id = null;
        // A destroyed pending buffer has unspecified protocol behavior.
        // Choose detach at the next commit, without changing current content.
        for (&peer.surfaces) |*slot| {
            if (slot.*) |*surface| {
                if (surface.pending == .attach and surface.pending.attach.buffer == index) {
                    surface.pending = .detach;
                    std.debug.assert(buffer.pending_refs > 0);
                    buffer.pending_refs -= 1;
                }
            }
        }
        peer.releaseBuffer(index);
        try peer.retire(id);
    }

    fn findSurface(peer: *const Peer, id: Id) ?usize {
        for (peer.surfaces, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
        return null;
    }

    fn createSurface(peer: *Peer, id: Id) !void {
        const slot = for (&peer.surfaces) |*slot| {
            if (slot.* == null) break slot;
        } else return peer.refuse(.display, 2, "surface limit");
        if (!try peer.validateNew(id)) return;
        try peer.installResource(id, &wl.Surface.interface, 1);
        slot.* = .{ .id = id };
    }

    fn dropPending(peer: *Peer, index: usize) void {
        const buffer = &peer.buffers[index].?;
        std.debug.assert(buffer.pending_refs > 0);
        buffer.pending_refs -= 1;
        peer.releaseBuffer(index);
    }

    fn dropCommitted(peer: *Peer, index: usize) !void {
        const buffer = &peer.buffers[index].?;
        std.debug.assert(buffer.committed_refs > 0);
        buffer.committed_refs -= 1;
        // There is no renderer. Release reports the final committed
        // storage use ending, never a frame or presentation completion.
        if (buffer.committed_refs == 0) {
            if (buffer.id) |id| try peer.emit(id, &wl.Buffer.interface, 0, &.{});
        }
        peer.releaseBuffer(index);
    }

    fn attach(peer: *Peer, id: Id, buffer_id: Id, x: i32, y: i32) !void {
        const surface = &peer.surfaces[peer.findSurface(id).?].?;
        const pending: Pending = if (buffer_id == .null) .detach else blk: {
            const index = peer.findBuffer(buffer_id) orelse return peer.refuse(.display, 0, "unknown buffer");
            peer.buffers[index].?.pending_refs += 1;
            break :blk .{ .attach = .{ .buffer = index, .x = x, .y = y } };
        };
        if (surface.pending == .attach) peer.dropPending(surface.pending.attach.buffer);
        surface.pending = pending;
    }

    fn commitSurface(peer: *Peer, id: Id) !void {
        const surface = &peer.surfaces[peer.findSurface(id).?].?;
        if (surface.pending == .unchanged) return;
        const old = surface.committed;
        surface.committed = switch (surface.pending) {
            .unchanged => unreachable,
            .detach => null,
            .attach => |attachment| blk: {
                const buffer = &peer.buffers[attachment.buffer].?;
                std.debug.assert(buffer.pending_refs > 0);
                buffer.pending_refs -= 1;
                buffer.committed_refs += 1;
                break :blk attachment;
            },
        };
        surface.pending = .unchanged;
        // Acquire the next committed reference before ending the previous
        // one, so recommit of the same buffer never emits an early release.
        if (old) |attachment| try peer.dropCommitted(attachment.buffer);
    }

    fn destroySurface(peer: *Peer, id: Id) !void {
        const slot = &peer.surfaces[peer.findSurface(id).?];
        const surface = slot.*.?;
        slot.* = null;
        if (surface.pending == .attach) peer.dropPending(surface.pending.attach.buffer);
        if (surface.committed) |attachment| try peer.dropCommitted(attachment.buffer);
        try peer.retire(id);
    }

    fn createBuffer(peer: *Peer, id: Id, new_id: Id, offset: i32, width: i32, height: i32, stride: i32, pixel_format: wl.Shm.Format) !void {
        if (pixel_format != .argb8888 and pixel_format != .xrgb8888)
            return peer.refuse(id, 0, "unsupported SHM format");
        if (offset < 0 or width <= 0 or height <= 0 or stride <= 0)
            return peer.refuse(id, 1, "invalid SHM buffer geometry");
        const w: usize = @intCast(width);
        const h: usize = @intCast(height);
        const row_stride: usize = @intCast(stride);
        const start: usize = @intCast(offset);
        const row = std.math.mul(usize, w, 4) catch return peer.refuse(id, 1, "invalid SHM row extent");
        const extent = std.math.mul(usize, row_stride, h) catch return peer.refuse(id, 1, "invalid SHM buffer extent");
        const end = std.math.add(usize, start, extent) catch return peer.refuse(id, 1, "invalid SHM buffer extent");
        const backing = peer.findPool(id).?;
        const pool = &peer.pools[backing].?;
        if (row_stride < row or end > pool.memory.len)
            return peer.refuse(id, 1, "SHM buffer exceeds backing");
        const slot = for (&peer.buffers) |*slot| {
            if (slot.* == null) break slot;
        } else return peer.refuse(.display, 2, "buffer limit");
        if (!try peer.validateNew(new_id)) return;
        try peer.installResource(new_id, &wl.Buffer.interface, 1);
        slot.* = .{ .id = new_id, .backing = backing, .offset = start, .width = w, .height = h, .stride = row_stride, .format = pixel_format };
        pool.buffer_refs += 1;
    }

    fn createPool(peer: *Peer, shm: Id, id: Id, fd: Fd, size: i32) !void {
        if (size <= 0 or size > pool_max_bytes) return peer.refuse(shm, 1, "invalid pool size");
        const slot = for (&peer.pools) |*slot| {
            if (slot.* == null) break slot;
        } else return peer.refuse(.display, 2, "pool limit");
        if (!try peer.validateNew(id)) return;
        // No resource or FD transfer before exact request admission checks.
        std.debug.assert(peer.incoming_fd_count > 0 and peer.incoming_fds[0] == fd);
        const memory = Pool.map(fd, @intCast(size)) catch return peer.refuse(shm, 2, "invalid pool backing");
        errdefer _ = linux.munmap(memory.ptr, memory.len);
        try peer.installResource(id, &wl.ShmPool.interface, 1);
        slot.* = .{ .id = id, .fd = fd, .memory = memory };
        // Ownership passes from the FIFO to this exact pool once, only after
        // the mapping and object admission both succeeded.
        peer.incoming_fd_count -= 1;
        std.mem.copyForwards(Fd, peer.incoming_fds[0..peer.incoming_fd_count], peer.incoming_fds[1..][0..peer.incoming_fd_count]);
    }

    fn resizePool(peer: *Peer, id: Id, size: i32) !void {
        const pool = &peer.pools[peer.findPool(id).?].?;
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
        std.debug.assert(peer.resource(id) != null);
        try peer.emit(.display, &core.display, core.display_event.delete_id, &.{.{ .uint = @backingInt(id) }});
        peer.resources[@backingInt(id)] = .retiring;
    }

    /// Consume one complete request at a time. Incomplete messages retain
    /// their prefix; no request becomes an object before schema validation.
    fn dispatch(peer: *Peer) !void {
        while (!peer.writable() and !peer.terminal and peer.incoming_len >= wire.header_size) {
            const h = wire.Header.decode(peer.incoming[0..wire.header_size]);
            if (h.size < wire.header_size or h.size > wire.max_message_size or h.size % 4 != 0)
                return peer.refuse(.display, 1, "invalid message size");
            if (peer.incoming_len < h.size) return;
            const admitted = peer.resource(h.object) orelse return peer.refuse(.display, 0, "unknown object");
            const iface = admitted.interface;
            if (h.opcode >= iface.requests.len or iface.requests[h.opcode].since > admitted.version)
                return peer.refuse(h.object, 1, "unsupported request");
            const spec = iface.requests[h.opcode];
            const fd_count = spec.fdCount();
            if (peer.incoming_fd_count < fd_count) {
                if (peer.incoming_len == peer.incoming.len) return peer.refuse(h.object, 1, "missing descriptor");
                return;
            }
            const payload = peer.incoming[wire.header_size..h.size];
            const fds = peer.incoming_fds[0..fd_count];
            // The scanner decodes the exact request at the negotiated version.
            // The role still owns admission, reference checks and side effects.
            if (iface == &wl.Display.interface) {
                const request = wl.Display.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                switch (request) {
                    .sync => |sync| {
                        const id = sync.callback;
                        if (try peer.admit(id, &wl.Callback.interface, 1)) {
                            peer.serial +%= 1;
                            try peer.emit(id, &core.callback, 0, &.{.{ .uint = peer.serial }});
                            try peer.retire(id);
                        }
                    },
                    .get_registry => |registry| {
                        const id = registry.registry;
                        if (try peer.admit(id, &wl.Registry.interface, 1)) {
                            try peer.emit(id, &core.registry, 0, &.{ .{ .uint = global_name }, .{ .string = wl.Fixes.interface.name }, .{ .uint = 1 } });
                            if (peer.shm_pools) {
                                try peer.emit(id, &core.registry, 0, &.{ .{ .uint = shm_name }, .{ .string = wl.Shm.interface.name }, .{ .uint = 1 } });
                                try peer.emit(id, &core.registry, 0, &.{ .{ .uint = compositor_name }, .{ .string = wl.Compositor.interface.name }, .{ .uint = 1 } });
                            }
                        }
                    },
                }
            } else if (iface == &wl.Registry.interface) {
                const request = wl.Registry.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                const bind = request.bind;
                if (bind.id.version != 1) return peer.refuse(h.object, 0, "unknown global or version");
                const id = bind.id.id;
                const name = bind.id.interface;
                if (bind.name == global_name and std.mem.eql(u8, name, wl.Fixes.interface.name)) {
                    _ = try peer.admit(id, &wl.Fixes.interface, bind.id.version);
                } else if (peer.shm_pools and bind.name == shm_name and std.mem.eql(u8, name, wl.Shm.interface.name)) {
                    if (try peer.admit(id, &wl.Shm.interface, bind.id.version)) {
                        try peer.emit(id, &wl.Shm.interface, 0, &.{.{ .uint = @backingInt(wl.Shm.Format.argb8888) }});
                        try peer.emit(id, &wl.Shm.interface, 0, &.{.{ .uint = @backingInt(wl.Shm.Format.xrgb8888) }});
                    }
                } else if (peer.shm_pools and bind.name == compositor_name and std.mem.eql(u8, name, wl.Compositor.interface.name)) {
                    _ = try peer.admit(id, &wl.Compositor.interface, bind.id.version);
                } else return peer.refuse(h.object, 0, "unknown global or version");
            } else if (iface == &wl.Fixes.interface) {
                const request = wl.Fixes.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                switch (request) {
                    .destroy => try peer.retire(h.object),
                    .destroy_registry => |destroy| {
                        const registry = peer.resource(destroy.registry) orelse return peer.refuse(h.object, 0, "unknown registry");
                        if (registry.interface != &wl.Registry.interface) return peer.refuse(h.object, 0, "unknown registry");
                        try peer.retire(destroy.registry);
                    },
                    else => unreachable,
                }
            } else if (iface == &wl.Shm.interface) {
                const request = wl.Shm.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                const pool = request.create_pool;
                try peer.createPool(h.object, pool.id, pool.fd, pool.size);
            } else if (iface == &wl.ShmPool.interface) {
                const request = wl.ShmPool.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                switch (request) {
                    .create_buffer => |buffer| try peer.createBuffer(h.object, buffer.id, buffer.offset, buffer.width, buffer.height, buffer.stride, buffer.format),
                    .destroy => try peer.destroyPool(h.object),
                    .resize => |resize| try peer.resizePool(h.object, resize.size),
                }
            } else if (iface == &wl.Buffer.interface) {
                _ = wl.Buffer.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                try peer.destroyBuffer(h.object);
            } else if (iface == &wl.Compositor.interface) {
                const request = wl.Compositor.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                switch (request) {
                    .create_surface => |surface| try peer.createSurface(surface.id),
                    else => return peer.refuse(.display, 1, "region unsupported"),
                }
            } else if (iface == &wl.Surface.interface) {
                const request = wl.Surface.Request.decode(h.opcode, admitted.version, payload, fds) catch return peer.refuse(h.object, 1, "invalid arguments");
                switch (request) {
                    .destroy => try peer.destroySurface(h.object),
                    .attach => |attachment| try peer.attach(h.object, attachment.buffer, attachment.x, attachment.y),
                    .commit => try peer.commitSurface(h.object),
                    else => return peer.refuse(.display, 1, "surface request unsupported"),
                }
            } else unreachable;
            peer.incoming_len -= h.size;
            std.mem.copyForwards(u8, peer.incoming[0..peer.incoming_len], peer.incoming[h.size..][0..peer.incoming_len]);
        }
    }
};
