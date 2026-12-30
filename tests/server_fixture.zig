//! Private SHM and surface protocol qualification roles. The product
//! transport has no buffer, compositor or renderer policy.
const std = @import("std");
const linux = std.os.linux;
const protocol = @import("protocol");
const wl = @import("wayland-protocols").wl;
const server = @import("server");
const Fd = protocol.Fd;
const Id = protocol.ObjectId;
const Fixture = @This();

/// Advance the ordinary private peer and typed client for the existing
/// bounded 16-turn fixture budget. Actual receipts belong to each caller.
pub fn pump(peer: *server.Peer, conn: *@import("client").Connection) !void {
    try conn.flush();
    for (0..16) |_| {
        try peer.turn();
        // zig-audit: acknowledge discard
        // reason: Each turn may legitimately be idle, interrupted or partially received; scenario receipts determine success.
        _ = try conn.readSome();
        // zig-audit: acknowledge discard
        // reason: A turn may deliver zero or multiple events; each caller checks its own exact listener or resource receipt.
        _ = try conn.dispatchPending();
    }
}

/// Private SHM backing admission, not a renderer. Slots retain independent
/// wire-pool and buffer references until their final owning resource retires.
pub const pool_limit = 8;
/// Maximum mapping extent admitted by this private SHM fixture.
pub const pool_max_bytes = 16 * 1024 * 1024;
/// Maximum retained buffer slots in the private backing fixture.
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
        // zig-audit: acknowledge ptr_from_int
        // reason: Only the checked successful mmap result becomes the exact bounded private backing mapping; no mapped bytes are dereferenced by this owner.
        return @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(mapped))[0..size];
    }

    fn close(pool: *const Pool) void {
        // zig-audit: acknowledge discard
        // reason: Retire the exact owned pool mapping when its last fixture resource closes.
        _ = linux.munmap(pool.memory.ptr, pool.memory.len);
        // zig-audit: acknowledge discard
        // reason: The private pool retains this transferred descriptor until final backing retirement; close consumes it once.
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

/// Maximum private surface slots for attachment lifetime witnesses.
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

sequence: server.DisplaySequence = .{},
peer: server.Peer = .{},
pools: [pool_limit]?Pool = @splat(null),
buffers: [buffer_limit]?Buffer = @splat(null),
surfaces: [surface_limit]?Surface = @splat(null),

/// Consume a private connected descriptor and register the actual SHM and compositor fixture roles.
pub fn open(fixture: *Fixture, source: *Fd) !void {
    fixture.peer = try server.Peer.adopt(source, std.testing.allocator, &fixture.sequence, .{});
    errdefer fixture.peer.close();
    try fixture.peer.permitRequestDescriptors();
    try fixture.peer.registerGlobal(server.Global.init(2, wl.Shm, 1, fixture, .{ .request = shmRequest, .bound = shmBound, .destroy = shmDestroyed }));
    try fixture.peer.registerGlobal(server.Global.init(3, wl.Compositor, 1, fixture, .{ .request = compositorRequest }));
}

fn cleanup(fixture: *Fixture) void {
    for (&fixture.pools) |*slot| {
        if (slot.*) |pool| pool.close();
        slot.* = null;
    }
    fixture.buffers = @splat(null);
    fixture.surfaces = @splat(null);
}

/// Retire the peer and every remaining fixture-owned backing and attachment.
pub fn close(fixture: *Fixture) void {
    fixture.peer.close();
    fixture.cleanup();
}

fn shmDestroyed(_: *server.Peer, _: Id, _: server.Resource, fixture: *Fixture, reason: server.DestroyReason) void {
    if (reason == .disconnected) fixture.cleanup();
}

fn refuse(fixture: *Fixture, id: Id, code: u32, message: [:0]const u8) !void {
    const resource = fixture.peer.resource(id) orelse return error.InvalidResource;
    try fixture.peer.postError(id, resource.stamp, code, message);
}

fn retire(fixture: *Fixture, id: Id) !void {
    const resource = fixture.peer.resource(id) orelse return error.InvalidResource;
    try fixture.peer.retireResource(id, resource.stamp);
}

fn emit(fixture: *Fixture, id: Id, iface: *const protocol.Interface, opcode: u16, args: []const protocol.request.Arg) !void {
    const resource = fixture.peer.resource(id) orelse return error.InvalidResource;
    try fixture.peer.sendEvent(.{ .id = id, .stamp = resource.stamp }, iface, opcode, args);
}

fn shmBound(_: *server.Peer, id: Id, _: u32, fixture: *Fixture) !void {
    try fixture.emit(id, &wl.Shm.interface, 0, &.{.{ .uint = @backingInt(wl.Shm.Format.argb8888) }});
    try fixture.emit(id, &wl.Shm.interface, 0, &.{.{ .uint = @backingInt(wl.Shm.Format.xrgb8888) }});
}

fn shmRequest(_: *server.Peer, object: Id, fixture: *Fixture, request: wl.Shm.Request) !void {
    const pool = request.create_pool;
    try fixture.createPool(object, pool.id, pool.fd, pool.size);
}

fn poolRequest(_: *server.Peer, object: Id, fixture: *Fixture, request: wl.ShmPool.Request) !void {
    switch (request) {
        .create_buffer => |buffer| try fixture.createBuffer(object, buffer.id, buffer.offset, buffer.width, buffer.height, buffer.stride, buffer.format),
        .destroy => try fixture.destroyPool(object),
        .resize => |resize| try fixture.resizePool(object, resize.size),
    }
}

fn bufferRequest(_: *server.Peer, object: Id, fixture: *Fixture, _: wl.Buffer.Request) !void {
    try fixture.destroyBuffer(object);
}

fn compositorRequest(_: *server.Peer, _: Id, fixture: *Fixture, request: wl.Compositor.Request) !void {
    switch (request) {
        .create_surface => |surface| try fixture.createSurface(surface.id),
        else => return fixture.refuse(.display, 1, "region unsupported"),
    }
}

fn surfaceRequest(_: *server.Peer, object: Id, fixture: *Fixture, request: wl.Surface.Request) !void {
    switch (request) {
        .destroy => try fixture.destroySurface(object),
        .attach => |attachment| try fixture.attach(object, attachment.buffer, attachment.x, attachment.y),
        .commit => try fixture.commitSurface(object),
        else => return fixture.refuse(.display, 1, "surface request unsupported"),
    }
}

fn findPool(fixture: *const Fixture, id: Id) ?usize {
    for (fixture.pools, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
    return null;
}

fn findBuffer(fixture: *const Fixture, id: Id) ?usize {
    for (fixture.buffers, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
    return null;
}

fn releaseBacking(fixture: *Fixture, index: usize) void {
    const slot = &fixture.pools[index];
    const pool = &slot.*.?;
    if (pool.id == null and pool.buffer_refs == 0) {
        pool.close();
        slot.* = null;
    }
}

fn destroyPool(fixture: *Fixture, id: Id) !void {
    const index = fixture.findPool(id).?;
    fixture.pools[index].?.id = null;
    fixture.releaseBacking(index);
    try fixture.retire(id);
}

fn releaseBuffer(fixture: *Fixture, index: usize) void {
    const slot = &fixture.buffers[index];
    const buffer = &slot.*.?;
    if (buffer.id != null or buffer.pending_refs != 0 or buffer.committed_refs != 0) return;
    const backing = buffer.backing;
    slot.* = null;
    const pool = &fixture.pools[backing].?;
    std.debug.assert(pool.buffer_refs > 0);
    pool.buffer_refs -= 1;
    fixture.releaseBacking(backing);
}

fn destroyBuffer(fixture: *Fixture, id: Id) !void {
    const index = fixture.findBuffer(id).?;
    const buffer = &fixture.buffers[index].?;
    buffer.id = null;
    // A destroyed pending buffer has unspecified protocol behavior.
    // Choose detach at the next commit, without changing current content.
    for (&fixture.surfaces) |*slot| {
        if (slot.*) |*surface| {
            if (surface.pending == .attach and surface.pending.attach.buffer == index) {
                surface.pending = .detach;
                std.debug.assert(buffer.pending_refs > 0);
                buffer.pending_refs -= 1;
            }
        }
    }
    fixture.releaseBuffer(index);
    try fixture.retire(id);
}

fn findSurface(fixture: *const Fixture, id: Id) ?usize {
    for (fixture.surfaces, 0..) |slot, index| if (slot != null and slot.?.id == id) return index;
    return null;
}

fn createSurface(fixture: *Fixture, id: Id) !void {
    const slot = for (&fixture.surfaces) |*slot| {
        if (slot.* == null) break slot;
    } else return fixture.refuse(.display, 2, "surface limit");
    if (!try fixture.peer.checkNewId(id)) return;
    if (!try fixture.peer.admitResource(id, wl.Surface, 1, fixture, .{ .request = surfaceRequest })) return;
    slot.* = .{ .id = id };
}

fn dropPending(fixture: *Fixture, index: usize) void {
    const buffer = &fixture.buffers[index].?;
    std.debug.assert(buffer.pending_refs > 0);
    buffer.pending_refs -= 1;
    fixture.releaseBuffer(index);
}

fn dropCommitted(fixture: *Fixture, index: usize) !void {
    const buffer = &fixture.buffers[index].?;
    std.debug.assert(buffer.committed_refs > 0);
    buffer.committed_refs -= 1;
    // There is no renderer. Release reports the final committed
    // storage use ending, never a frame or presentation completion.
    if (buffer.committed_refs == 0) {
        if (buffer.id) |id| try fixture.emit(id, &wl.Buffer.interface, 0, &.{});
    }
    fixture.releaseBuffer(index);
}

fn attach(fixture: *Fixture, id: Id, buffer_id: Id, x: i32, y: i32) !void {
    const surface = &fixture.surfaces[fixture.findSurface(id).?].?;
    const pending: Pending = if (buffer_id == .null) .detach else blk: {
        const index = fixture.findBuffer(buffer_id) orelse return fixture.refuse(.display, 0, "unknown buffer");
        fixture.buffers[index].?.pending_refs += 1;
        break :blk .{ .attach = .{ .buffer = index, .x = x, .y = y } };
    };
    if (surface.pending == .attach) fixture.dropPending(surface.pending.attach.buffer);
    surface.pending = pending;
}

fn commitSurface(fixture: *Fixture, id: Id) !void {
    const surface = &fixture.surfaces[fixture.findSurface(id).?].?;
    if (surface.pending == .unchanged) return;
    const old = surface.committed;
    surface.committed = switch (surface.pending) {
        // zig-audit: acknowledge unreachable
        // reason: The preceding pending-state check returns for unchanged, so only detach or attach reaches the commit switch.
        .unchanged => unreachable,
        .detach => null,
        .attach => |attachment| blk: {
            const buffer = &fixture.buffers[attachment.buffer].?;
            std.debug.assert(buffer.pending_refs > 0);
            buffer.pending_refs -= 1;
            buffer.committed_refs += 1;
            break :blk attachment;
        },
    };
    surface.pending = .unchanged;
    // Acquire the next committed reference before ending the previous
    // one, so recommit of the same buffer never emits an early release.
    if (old) |attachment| try fixture.dropCommitted(attachment.buffer);
}

fn destroySurface(fixture: *Fixture, id: Id) !void {
    const slot = &fixture.surfaces[fixture.findSurface(id).?];
    const surface = slot.*.?;
    slot.* = null;
    if (surface.pending == .attach) fixture.dropPending(surface.pending.attach.buffer);
    if (surface.committed) |attachment| try fixture.dropCommitted(attachment.buffer);
    try fixture.retire(id);
}

fn createBuffer(fixture: *Fixture, id: Id, new_id: Id, offset: i32, width: i32, height: i32, stride: i32, pixel_format: wl.Shm.Format) !void {
    if (pixel_format != .argb8888 and pixel_format != .xrgb8888)
        return fixture.refuse(id, 0, "unsupported SHM format");
    if (offset < 0 or width <= 0 or height <= 0 or stride <= 0)
        return fixture.refuse(id, 1, "invalid SHM buffer geometry");
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const row_stride: usize = @intCast(stride);
    const start: usize = @intCast(offset);
    const row = std.math.mul(usize, w, 4) catch return fixture.refuse(id, 1, "invalid SHM row extent");
    const extent = std.math.mul(usize, row_stride, h) catch return fixture.refuse(id, 1, "invalid SHM buffer extent");
    const end = std.math.add(usize, start, extent) catch return fixture.refuse(id, 1, "invalid SHM buffer extent");
    const backing = fixture.findPool(id).?;
    const pool = &fixture.pools[backing].?;
    if (row_stride < row or end > pool.memory.len)
        return fixture.refuse(id, 1, "SHM buffer exceeds backing");
    const slot = for (&fixture.buffers) |*slot| {
        if (slot.* == null) break slot;
    } else return fixture.refuse(.display, 2, "buffer limit");
    if (!try fixture.peer.checkNewId(new_id)) return;
    if (!try fixture.peer.admitResource(new_id, wl.Buffer, 1, fixture, .{ .request = bufferRequest })) return;
    slot.* = .{ .id = new_id, .backing = backing, .offset = start, .width = w, .height = h, .stride = row_stride, .format = pixel_format };
    pool.buffer_refs += 1;
}

fn createPool(fixture: *Fixture, shm: Id, id: Id, fd: Fd, size: i32) !void {
    if (size <= 0 or size > pool_max_bytes) return fixture.refuse(shm, 1, "invalid pool size");
    const slot = for (&fixture.pools) |*slot| {
        if (slot.* == null) break slot;
    } else return fixture.refuse(.display, 2, "pool limit");
    if (!try fixture.peer.checkNewId(id)) return;
    // No resource or FD transfer before exact request admission checks.
    const memory = Pool.map(fd, @intCast(size)) catch return fixture.refuse(shm, 2, "invalid pool backing");
    // zig-audit: acknowledge discard
    // reason: Resource admission or exact descriptor transfer failed before publication; unmap the locally owned candidate backing.
    errdefer _ = linux.munmap(memory.ptr, memory.len);
    if (!try fixture.peer.admitResource(id, wl.ShmPool, 1, fixture, .{ .request = poolRequest })) {
        // zig-audit: acknowledge discard
        // reason: Admission explicitly refused the pool; retire the candidate mapping without publishing backing state.
        _ = linux.munmap(memory.ptr, memory.len);
        return;
    }
    // The request owns the borrowed descriptor until mapping and
    // resource admission succeed; transfer only the exact current FD.
    slot.* = .{ .id = id, .fd = try fixture.peer.takeFd(fd), .memory = memory };
}

fn resizePool(fixture: *Fixture, id: Id, size: i32) !void {
    const pool = &fixture.pools[fixture.findPool(id).?].?;
    if (size <= 0 or size > pool_max_bytes or size <= pool.memory.len) return fixture.refuse(id, 1, "invalid pool resize");
    const memory = Pool.map(pool.fd, @intCast(size)) catch return fixture.refuse(id, 1, "invalid pool backing size");
    // zig-audit: acknowledge discard
    // reason: Retire the exact old pool mapping before replacing its backing extent.
    _ = linux.munmap(pool.memory.ptr, pool.memory.len);
    pool.memory = memory;
}

/// Observation exposes only extent, no mapping or FD ownership.
pub fn poolSize(fixture: *const Fixture, id: Id) ?usize {
    for (fixture.pools) |slot| if (slot != null and slot.?.id == id) return slot.?.memory.len;
    return null;
}
