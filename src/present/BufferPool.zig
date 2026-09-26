// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Buffers to draw into, which are never handed out while the compositor
//! still holds them.
//!
//! A buffer goes through three states. `acquire` hands out a *free* one as
//! *acquired*; presenting it makes it *busy*, because the compositor may read
//! it until it sends `wl_buffer.release`; the release makes it free again.
//! Two buffers are usually enough -- one on screen, one being drawn -- and a
//! third is made when both are busy, up to `Options.max_buffers`. When every
//! buffer is busy and no more may be made, `acquire` returns null and the
//! caller dispatches until a release arrives.
//!
//! Asking for a different size or format is a resize. Free buffers of the old
//! shape are destroyed at once; busy ones are marked stale and destroyed when
//! the compositor releases them, since destroying a buffer the compositor may
//! still be showing invites a glitch on some compositors.
//!
//! Each buffer is its own `memfd`, mapped here and shared with the compositor
//! through its own `wl_shm_pool`, which is destroyed straight away -- the
//! buffer keeps what it needs of the pool alive. One pool per buffer costs a
//! file descriptor each and makes a resize nothing more than a new buffer.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Connection = @import("client").Connection;
const Session = @import("protocol").Session;
const wl = @import("wayland-protocols").wl;
const Format = @import("format.zig").Format;
const Shm = @import("Shm.zig");

const BufferPool = @This();

gpa: Allocator,
conn: *Connection,
shm: *Shm,
options: Options,
buffers: std.ArrayList(*Buffer) = .empty,

pub const Options = struct {
    /// How many buffers of the current shape may exist at once. Two is the
    /// least that lets drawing overlap with the compositor reading; three
    /// covers a compositor that holds on to the previous buffer for a frame.
    max_buffers: u8 = 3,
};

/// One buffer: the compositor's `wl_buffer`, and what backs it.
pub const Buffer = struct {
    pool: *BufferPool,
    wl_buffer: wl.Buffer,
    width: u32,
    height: u32,
    /// Bytes from the start of one row to the start of the next.
    stride: u32,
    format: Format,
    state: State = .acquired,
    /// Of a shape the pool no longer hands out; destroyed on release.
    stale: bool = false,
    storage: Storage,

    pub const State = enum { free, acquired, busy };

    /// What the buffer's pixels live in. Shared memory only, for now; a
    /// dma-buf backing is the other shape this will take, and has no CPU
    /// mapping, which is why `pixels` is not simply a field.
    pub const Storage = union(enum) {
        shm: struct { memory: []align(std.heap.page_size_min) u8 },
    };

    /// The pixels, `stride * height` bytes, mapped and writable, for a buffer
    /// in shared memory. Valid until the buffer is destroyed.
    pub fn pixels(b: *const Buffer) []u8 {
        return switch (b.storage) {
            .shm => |shm| shm.memory,
        };
    }
};

pub const AcquireError = Connection.IoError || Session.RequestError || error{
    /// The format has no single-plane layout this pool can allocate, or the
    /// compositor has not said it accepts it in shared memory.
    UnsupportedFormat,
    /// Zero, or too large for `wl_shm`'s 32-bit sizes.
    InvalidSize,
    /// memfd_create, ftruncate or mmap failed.
    SystemResources,
};

/// A pool drawing its buffers from `shm`. `conn` and `shm` must outlive it.
pub fn create(gpa: Allocator, conn: *Connection, shm: *Shm, options: Options) Allocator.Error!*BufferPool {
    const pool = try gpa.create(BufferPool);
    pool.* = .{ .gpa = gpa, .conn = conn, .shm = shm, .options = options };
    return pool;
}

/// Destroys every buffer, busy or not, and the pool. A buffer on screen stays
/// on screen: the compositor keeps what it last showed.
pub fn destroy(pool: *BufferPool) void {
    for (pool.buffers.items) |b| pool.free(b);
    pool.buffers.deinit(pool.gpa);
    pool.gpa.destroy(pool);
}

/// A buffer of `width` by `height` in `format` that the compositor is not
/// using, or null if every buffer is busy and no more may be made. What it
/// holds is whatever was last drawn in it, or zeros if it is new.
///
/// The buffer is the caller's until it is presented or given back with
/// `cancel`.
pub fn acquire(pool: *BufferPool, width: u32, height: u32, format: Format) AcquireError!?*Buffer {
    if (format.bytesPerPixel() == null or !pool.shm.supports(format)) return error.UnsupportedFormat;
    if (width == 0 or height == 0) return error.InvalidSize;

    // Retire whatever is of another shape.
    var i: usize = 0;
    while (i < pool.buffers.items.len) {
        const b = pool.buffers.items[i];
        if (b.width == width and b.height == height and b.format == format) {
            i += 1;
            continue;
        }
        if (b.state == .free) {
            pool.free(b);
            _ = pool.buffers.swapRemove(i);
        } else {
            b.stale = true;
            i += 1;
        }
    }

    var current: usize = 0;
    for (pool.buffers.items) |b| {
        if (b.stale) continue;
        if (b.state == .free) {
            b.state = .acquired;
            return b;
        }
        current += 1;
    }
    if (current >= pool.options.max_buffers) return null;

    try pool.buffers.ensureUnusedCapacity(pool.gpa, 1);
    const b = try pool.allocate(width, height, format);
    pool.buffers.appendAssumeCapacity(b);
    return b;
}

/// Gives back a buffer from `acquire` without presenting it.
pub fn cancel(pool: *BufferPool, b: *Buffer) void {
    std.debug.assert(b.pool == pool and b.state == .acquired);
    b.state = .free;
    if (b.stale) pool.remove(b);
}

/// How many buffers exist, stale ones included.
pub fn count(pool: *const BufferPool) usize {
    return pool.buffers.items.len;
}

fn allocate(pool: *BufferPool, width: u32, height: u32, format: Format) AcquireError!*Buffer {
    const bpp = format.bytesPerPixel().?;
    // Rows start on a word boundary, which pixman -- and so most
    // compositors' software paths -- insists on for the 24-bit formats.
    const row = std.math.mul(u32, width, bpp) catch return error.InvalidSize;
    const stride = std.math.add(u32, row, 3) catch return error.InvalidSize;
    const aligned = stride & ~@as(u32, 3);
    const size = std.math.mul(u32, aligned, height) catch return error.InvalidSize;
    if (size > std.math.maxInt(i32) or width > std.math.maxInt(i32) or height > std.math.maxInt(i32))
        return error.InvalidSize;

    const rc = linux.memfd_create("wayland-shm", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
    if (std.posix.errno(rc) != .SUCCESS) return error.SystemResources;
    const fd: linux.fd_t = @intCast(rc);
    // The descriptor only has to live until the request carrying it is sent.
    defer _ = linux.close(fd);
    if (std.posix.errno(linux.ftruncate(fd, size)) != .SUCCESS) return error.SystemResources;
    // The compositor maps this too; sealing it against shrinking means no
    // client can make it read past the end. Best effort.
    _ = linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_SHRINK | linux.F.SEAL_SEAL);

    const mapped = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (std.posix.errno(mapped) != .SUCCESS) return error.SystemResources;
    const memory = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(mapped))[0..size];
    errdefer _ = linux.munmap(memory.ptr, memory.len);

    const b = try pool.gpa.create(Buffer);
    errdefer pool.gpa.destroy(b);

    const s = &pool.conn.session;
    const shm_pool = try pool.shm.shm.createPool(s, fd, @intCast(size));
    const wl_buffer = try shm_pool.createBuffer(s, 0, @intCast(width), @intCast(height), @intCast(aligned), @enumFromInt(format.toShm()));
    try shm_pool.destroy(s);
    try pool.conn.flush();

    b.* = .{
        .pool = pool,
        .wl_buffer = wl_buffer,
        .width = width,
        .height = height,
        .stride = aligned,
        .format = format,
        .storage = .{ .shm = .{ .memory = memory } },
    };
    try pool.conn.setListener(wl_buffer, b, onBufferEvent);
    return b;
}

fn onBufferEvent(b: *Buffer, _: *Connection, _: wl.Buffer, event: wl.Buffer.Event) void {
    switch (event) {
        .release => {
            b.state = .free;
            if (b.stale) b.pool.remove(b);
        },
    }
}

/// Takes `b` out of the list and frees it.
fn remove(pool: *BufferPool, b: *Buffer) void {
    const i = std.mem.findScalar(*Buffer, pool.buffers.items, b).?;
    _ = pool.buffers.swapRemove(i);
    pool.free(b);
}

/// Destroys `b`'s `wl_buffer`, unmaps it and frees it, leaving the list alone.
fn free(pool: *BufferPool, b: *Buffer) void {
    // A destructor request cannot fail for want of memory in a way worth
    // reporting here: the session is gone if it does.
    b.wl_buffer.destroy(&pool.conn.session) catch {};
    switch (b.storage) {
        .shm => |shm| _ = linux.munmap(shm.memory.ptr, shm.memory.len),
    }
    pool.gpa.destroy(b);
}
