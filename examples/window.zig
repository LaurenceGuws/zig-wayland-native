// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A window: an `xdg_toplevel` showing a gradient drawn into shared memory,
//! which follows the size the compositor asks for and goes away when it is
//! closed.
//!
//! `--once` draws the first frame, waits for the compositor to have it, and
//! exits, which is how to check it against a headless compositor.

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("client").Connection;
const protocols = @import("wayland-protocols");
const wl = protocols.wl;
const xdg = protocols.xdg;

const State = struct {
    compositor: ?wl.Compositor = null,
    shm: ?wl.Shm = null,
    wm_base: ?xdg.WmBase = null,

    surface: wl.Surface = undefined,
    width: i32 = 640,
    height: i32 = 480,
    frames: usize = 0,
    running: bool = true,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const once = for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--once")) break true;
    } else false;

    var conn: Connection = try .connect(init.gpa, init.io, init.environ_map);
    defer conn.deinit();
    const s = &conn.session;

    var state: State = .{};
    const registry = try (wl.Display{ .id = .display }).getRegistry(s);
    try conn.setListener(registry, &state, onRegistryEvent);
    try conn.roundtrip();

    const compositor = state.compositor orelse return error.NoCompositor;
    const wm_base = state.wm_base orelse return error.NoXdgWmBase;
    if (state.shm == null) return error.NoShm;
    try conn.setListener(wm_base, {}, onWmBaseEvent);

    state.surface = try compositor.createSurface(s);
    const xdg_surface = try wm_base.getXdgSurface(s, state.surface);
    const toplevel = try xdg_surface.getToplevel(s);
    try conn.setListener(xdg_surface, &state, onXdgSurfaceEvent);
    try conn.setListener(toplevel, &state, onToplevelEvent);
    try toplevel.setTitle(s, "zig-wayland-native");
    try toplevel.setAppId(s, "dev.jcollie.zig-wayland-native");
    // Nothing may be attached until the compositor has sent the first
    // configure, and it sends that in reply to this empty commit.
    try state.surface.commit(s);

    while (state.running) {
        _ = try conn.dispatch();
        if (once and state.frames > 0) {
            try conn.roundtrip();
            std.log.info("drew a {d}x{d} frame", .{ state.width, state.height });
            break;
        }
    }
}

fn onRegistryEvent(state: *State, conn: *Connection, registry: wl.Registry, event: wl.Registry.Event) !void {
    const global = switch (event) {
        .global => |g| g,
        .global_remove => return,
    };
    const s = &conn.session;
    if (std.mem.eql(u8, global.interface, "wl_compositor")) {
        state.compositor = try registry.bind(s, global.name, wl.Compositor, @min(global.version, 4));
    } else if (std.mem.eql(u8, global.interface, "wl_shm")) {
        state.shm = try registry.bind(s, global.name, wl.Shm, 1);
    } else if (std.mem.eql(u8, global.interface, "xdg_wm_base")) {
        state.wm_base = try registry.bind(s, global.name, xdg.WmBase, @min(global.version, 2));
    }
}

fn onWmBaseEvent(_: void, conn: *Connection, wm_base: xdg.WmBase, event: xdg.WmBase.Event) !void {
    switch (event) {
        .ping => |ping| try wm_base.pong(&conn.session, ping.serial),
    }
}

fn onToplevelEvent(state: *State, _: *Connection, _: xdg.Toplevel, event: xdg.Toplevel.Event) void {
    switch (event) {
        // Zero means the compositor has no opinion, and the window keeps the
        // size it has.
        .configure => |c| {
            if (c.width > 0) state.width = c.width;
            if (c.height > 0) state.height = c.height;
        },
        .close => state.running = false,
        else => {},
    }
}

fn onXdgSurfaceEvent(state: *State, conn: *Connection, xdg_surface: xdg.Surface, event: xdg.Surface.Event) !void {
    switch (event) {
        .configure => |c| {
            try xdg_surface.ackConfigure(&conn.session, c.serial);
            try draw(state, conn);
        },
    }
}

fn onBufferEvent(_: void, conn: *Connection, buffer: wl.Buffer, event: wl.Buffer.Event) !void {
    switch (event) {
        // The compositor has finished with it, and each frame gets a new one.
        .release => try buffer.destroy(&conn.session),
    }
}

/// Draws a frame into a new buffer and commits it.
fn draw(state: *State, conn: *Connection) !void {
    const s = &conn.session;
    const width: usize = @intCast(state.width);
    const height: usize = @intCast(state.height);
    const stride = width * 4;
    const size = stride * height;

    const fd = try memfd(size);
    // The descriptor travels with the request that names it, so it has to
    // stay open until that request has been sent.
    defer _ = linux.close(fd);

    const mapped = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (std.posix.errno(mapped) != .SUCCESS) return error.MapFailed;
    const pixels: [*]u32 = @ptrFromInt(mapped);
    defer _ = linux.munmap(@ptrCast(pixels), size);

    for (0..height) |y| {
        for (0..width) |x| {
            const r: u32 = @intCast(x * 255 / width);
            const g: u32 = @intCast(y * 255 / height);
            const b: u32 = if ((x / 32 + y / 32) % 2 == 0) 0xc0 else 0x60;
            pixels[y * width + x] = r << 16 | g << 8 | b;
        }
    }

    const pool = try state.shm.?.createPool(s, fd, @intCast(size));
    const buffer = try pool.createBuffer(s, 0, state.width, state.height, @intCast(stride), .xrgb8888);
    // The buffer keeps what it needs of the pool alive.
    try pool.destroy(s);
    try conn.setListener(buffer, {}, onBufferEvent);

    try state.surface.attach(s, buffer, 0, 0);
    try state.surface.damage(s, 0, 0, state.width, state.height);
    try state.surface.commit(s);
    try conn.flush();
    state.frames += 1;
}

fn memfd(size: usize) !linux.fd_t {
    const rc = linux.memfd_create("zig-wayland-native", linux.MFD.CLOEXEC);
    if (std.posix.errno(rc) != .SUCCESS) return error.MemfdFailed;
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);
    if (std.posix.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.TruncateFailed;
    return fd;
}
