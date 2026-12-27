//! Independent system libwayland-client reference. The server has no C ABI.
const std = @import("std");
const linux = std.os.linux;
const c = @import("wayland_client_abi");
const server = @import("server");
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const Trace = struct {
    name: u32 = 0,
    shm_name: u32 = 0,
    globals: u32 = 0,
    data: u32 = 0,
    dones: u32 = 0,
    callback_id: u32 = 0,

    fn global(context: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
        const trace: *Trace = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, std.mem.span(interface), "wl_fixes") and version == 1) {
            trace.name = name;
            trace.globals += 1;
        } else if (std.mem.eql(u8, std.mem.span(interface), "wl_shm") and version == 1) {
            trace.shm_name = name;
        }
    }
    fn removed(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}
    fn done(context: ?*anyopaque, callback: ?*c.struct_wl_callback, value: u32) callconv(.c) void {
        const trace: *Trace = @ptrCast(@alignCast(context));
        trace.callback_id = c.wl_proxy_get_id(@ptrCast(callback));
        trace.data = value;
        trace.dones += 1;
        c.wl_callback_destroy(callback);
    }
    const registry_listener: c.struct_wl_registry_listener = .{ .global = global, .global_remove = removed };
    const callback_listener: c.struct_wl_callback_listener = .{ .done = done };
};

fn drive(peer: *server.Peer, display: *c.struct_wl_display, trace: *Trace, serial: u32) !void {
    const callback = c.wl_display_sync(display) orelse return error.Callback;
    try equal(@as(c_int, 0), c.wl_callback_add_listener(callback, &Trace.callback_listener, trace));
    try expect(c.wl_display_flush(display) >= 0);
    for (0..16) |_| try peer.turn();
    var pollfds = [_]linux.pollfd{.{ .fd = c.wl_display_get_fd(display), .events = linux.POLL.IN }};
    try equal(@as(usize, 1), linux.poll(&pollfds, pollfds.len, 250));
    try expect(c.wl_display_dispatch(display) >= 0);
    try equal(serial, trace.data);
    try equal(serial, trace.dones);
}

test "system client binds registry retires it and reuses actual ID" {
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1]);
    defer peer.close();
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(&peer, display, &trace, 1);
    try equal(@as(u32, 1), trace.globals);
    const old_id = c.wl_proxy_get_id(@ptrCast(registry));
    const fixes: *c.struct_wl_fixes = @ptrCast(c.wl_registry_bind(registry, trace.name, &c.wl_fixes_interface, 1) orelse return error.Fixes);
    c.wl_fixes_destroy_registry(fixes, registry);
    c.wl_registry_destroy(registry);
    try drive(&peer, display, &trace, 2);
    // A further complete registry round establishes that retired ID can be used
    // independently of the old registry and its callbacks.
    const fresh = c.wl_display_get_registry(display) orelse return error.Registry;
    // libwayland uses the last returned callback ID first; the next callback
    // will reuse the retired registry ID.
    try expect(old_id != c.wl_proxy_get_id(@ptrCast(fresh)));
    try equal(@as(c_int, 0), c.wl_registry_add_listener(fresh, &Trace.registry_listener, &trace));
    try drive(&peer, display, &trace, 3);
    try equal(old_id, trace.callback_id);
    try equal(@as(u32, 2), trace.globals);
    c.wl_fixes_destroy_registry(fixes, fresh);
    c.wl_registry_destroy(fresh);
    c.wl_fixes_destroy(fixes);
    try drive(&peer, display, &trace, 4);
    try equal(@as(c_int, 0), c.wl_display_get_error(display));
}

fn makeBacking(size: usize) !i32 {
    const rc = linux.memfd_create("system-private-shm-test", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.Memfd;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    try equal(@as(usize, 0), linux.ftruncate(fd, @intCast(size)));
    return fd;
}

const PoolObservation = struct {
    fd: i32,
    address: [*]u8,
    fn get(peer: *const server.Peer, proxy_id: u32) !PoolObservation {
        for (peer.pools) |slot| if (slot != null and @backingInt(slot.?.id) == proxy_id) {
            return .{ .fd = slot.?.fd, .address = slot.?.memory.ptr };
        };
        return error.MissingPool;
    }
    fn live(w: PoolObservation) !void {
        const flags = linux.fcntl(w.fd, linux.F.GETFD, 0);
        try equal(linux.E.SUCCESS, linux.errno(flags));
        try expect(flags & linux.FD_CLOEXEC != 0);
        var page: [1]u8 = undefined;
        try equal(linux.E.SUCCESS, linux.errno(linux.mincore(w.address, 1, &page)));
    }
    fn retired(w: PoolObservation) !void {
        try equal(linux.E.BADF, linux.errno(linux.fcntl(w.fd, linux.F.GETFD, 0)));
        var page: [1]u8 = undefined;
        try equal(linux.E.NOMEM, linux.errno(linux.mincore(w.address, 1, &page)));
    }
};

test "system client transfers backing and independently retires two pool lifetimes" {
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adoptShmPools(&fds[1]);
    defer peer.close();
    var display: ?*c.struct_wl_display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer if (display) |value| c.wl_display_disconnect(value);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display.?) orelse return error.Registry;
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(&peer, display.?, &trace, 1);
    try expect(trace.shm_name != 0);
    const shm: *c.struct_wl_shm = @ptrCast(c.wl_registry_bind(registry, trace.shm_name, &c.wl_shm_interface, 1) orelse return error.Shm);
    const original = try makeBacking(8192);
    defer _ = linux.close(original);
    var transferred = try makeBacking(4096);
    defer if (transferred >= 0) {
        _ = linux.close(transferred);
    };
    const first = c.wl_shm_create_pool(shm, original, 4096) orelse return error.Pool;
    const second = c.wl_shm_create_pool(shm, transferred, 4096) orelse return error.Pool;
    const first_id = c.wl_proxy_get_id(@ptrCast(first));
    const second_id = c.wl_proxy_get_id(@ptrCast(second));
    try drive(&peer, display.?, &trace, 2);
    _ = linux.close(transferred);
    transferred = -1;
    try equal(@as(?usize, 4096), peer.poolSize(@fromBackingInt(@intCast(first_id))));
    try equal(@as(?usize, 4096), peer.poolSize(@fromBackingInt(@intCast(second_id))));
    const a = try PoolObservation.get(&peer, first_id);
    const b = try PoolObservation.get(&peer, second_id);
    try expect(a.fd != b.fd and a.fd != original);
    try a.live();
    try b.live();
    c.wl_shm_pool_resize(first, 8192);
    try drive(&peer, display.?, &trace, 3);
    try equal(@as(?usize, 8192), peer.poolSize(@fromBackingInt(@intCast(first_id))));
    const resized = try PoolObservation.get(&peer, first_id);
    try equal(a.fd, resized.fd);
    try expect(a.address != resized.address);
    var page: [1]u8 = undefined;
    try equal(linux.E.NOMEM, linux.errno(linux.mincore(a.address, 1, &page)));
    try resized.live();

    c.wl_shm_pool_destroy(first);
    try expect(c.wl_display_flush(display.?) >= 0);
    try peer.turn();
    try equal(@as(?usize, null), peer.poolSize(@fromBackingInt(@intCast(first_id))));
    try resized.retired();
    try b.live();
    try drive(&peer, display.?, &trace, 4);

    // Retire local proxy storage without sending the second pool destructor.
    // The server still owns its received FD until the actual socket EOF.
    c.wl_proxy_destroy(@ptrCast(second));
    c.wl_shm_destroy(shm);
    c.wl_registry_destroy(registry);
    c.wl_display_disconnect(display.?);
    display = null;
    try std.testing.expectError(error.ConnectionClosed, peer.turn());
    try b.retired();
}
