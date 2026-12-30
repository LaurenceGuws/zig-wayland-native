//! Independent system libwayland-client reference. The server has no C ABI.
const std = @import("std");
const linux = std.os.linux;
const c = @import("wayland_client_abi");
const server = @import("server");
const Fixture = @import("server_fixture.zig");
const Id = @import("protocol").ObjectId;
const Handle = @import("protocol").Handle;
const wl = @import("wayland-protocols").wl;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const Trace = struct {
    name: u32 = 0,
    shm_name: u32 = 0,
    compositor_name: u32 = 0,
    seat_name: u32 = 0,
    data_manager_name: u32 = 0,
    output_name: u32 = 0,
    output_announcements: usize = 0,
    output_removals: usize = 0,
    globals: u32 = 0,
    data: u32 = 0,
    dones: u32 = 0,
    callback_id: u32 = 0,
    formats: [2]u32 = undefined,
    format_count: usize = 0,

    // zig-audit: acknowledge anyopaque
    // reason: The C registry global callback receives the exact caller-owned Trace installed with the registry listener.
    fn global(context: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
        // zig-audit: acknowledge align_cast
        // reason: The original registry global Trace pointer is supplied to the C listener at its natural alignment.
        // zig-audit: acknowledge ptr_cast
        // reason: Restore the concrete registry global Trace type of the exact context paired with this C callback.
        const trace: *Trace = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, std.mem.span(interface), "wl_fixes") and version == 1) {
            trace.name = name;
            trace.globals += 1;
        } else if (std.mem.eql(u8, std.mem.span(interface), "wl_shm") and version == 1) {
            trace.shm_name = name;
        } else if (std.mem.eql(u8, std.mem.span(interface), "wl_compositor") and version == 1) {
            trace.compositor_name = name;
        } else if (std.mem.eql(u8, std.mem.span(interface), "wl_seat") and version == 7) {
            trace.seat_name = name;
        } else if (std.mem.eql(u8, std.mem.span(interface), "wl_data_device_manager") and version == 3) {
            trace.data_manager_name = name;
        } else if (std.mem.eql(u8, std.mem.span(interface), "wl_output") and version == 3) {
            trace.output_name = name;
            trace.output_announcements += 1;
        }
    }
    // zig-audit: acknowledge anyopaque
    // reason: The C registry removal callback uses the same installed registry Trace context.
    fn removed(context: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
        // zig-audit: acknowledge align_cast
        // reason: The original registry removal Trace pointer is supplied to the C listener at its natural alignment.
        // zig-audit: acknowledge ptr_cast
        // reason: Restore the concrete registry removal Trace type of the exact context paired with this C callback.
        const trace: *Trace = @ptrCast(@alignCast(context));
        if (name == trace.output_name) trace.output_removals += 1;
    }
    // zig-audit: acknowledge anyopaque
    // reason: The C display-sync callback receives the exact Trace installed for that callback occurrence.
    fn done(context: ?*anyopaque, callback: ?*c.struct_wl_callback, value: u32) callconv(.c) void {
        // zig-audit: acknowledge align_cast
        // reason: The original sync callback Trace pointer is supplied to the C listener at its natural alignment.
        // zig-audit: acknowledge ptr_cast
        // reason: Restore the concrete sync callback Trace type of the exact context paired with this C callback.
        const trace: *Trace = @ptrCast(@alignCast(context));
        // zig-audit: acknowledge ptr_cast
        // reason: The generic libwayland wl_proxy ID accessor receives the exact sync callback proxy through its C base type.
        trace.callback_id = c.wl_proxy_get_id(@ptrCast(callback));
        trace.data = value;
        trace.dones += 1;
        c.wl_callback_destroy(callback);
    }
    // zig-audit: acknowledge anyopaque
    // reason: The C SHM format callback receives the fixture Trace installed with this listener.
    fn format(context: ?*anyopaque, _: ?*c.struct_wl_shm, value: u32) callconv(.c) void {
        // zig-audit: acknowledge align_cast
        // reason: The original SHM format Trace pointer is supplied to the C listener at its natural alignment.
        // zig-audit: acknowledge ptr_cast
        // reason: Restore the concrete SHM format Trace type of the exact context paired with this C callback.
        const trace: *Trace = @ptrCast(@alignCast(context));
        std.debug.assert(trace.format_count < trace.formats.len);
        trace.formats[trace.format_count] = value;
        trace.format_count += 1;
    }
    const shm_listener: c.struct_wl_shm_listener = .{ .format = format };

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
    var sequence: server.DisplaySequence = .{};
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(&peer, display, &trace, 1);
    try equal(@as(u32, 1), trace.globals);
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the actual registry proxy through its C base type.
    const old_id = c.wl_proxy_get_id(@ptrCast(registry));
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_fixes proxy for this exact interface; restore its C type after checking non-null.
    const fixes: *c.struct_wl_fixes = @ptrCast(c.wl_registry_bind(registry, trace.name, &c.wl_fixes_interface, 1) orelse return error.Fixes);
    c.wl_fixes_destroy_registry(fixes, registry);
    c.wl_registry_destroy(registry);
    try drive(&peer, display, &trace, 2);
    // A further complete registry round establishes that retired ID can be used
    // independently of the old registry and its callbacks.
    const fresh = c.wl_display_get_registry(display) orelse return error.Registry;
    // libwayland uses the last returned callback ID first; the next callback
    // will reuse the retired registry ID.
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the fresh registry proxy through its C base type.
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
    // zig-audit: acknowledge discard
    // reason: A newly created backing whose sizing failed remains locally owned; retire the exact descriptor once.
    errdefer _ = linux.close(fd);
    try equal(@as(usize, 0), linux.ftruncate(fd, @intCast(size)));
    return fd;
}

const PoolObservation = struct {
    fd: i32,
    address: [*]u8,
    fn get(fixture: *const Fixture, proxy_id: u32) !PoolObservation {
        for (fixture.pools) |slot| if (slot != null and slot.?.id != null and @backingInt(slot.?.id.?) == proxy_id) {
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
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    var display: ?*c.struct_wl_display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer if (display) |value| c.wl_display_disconnect(value);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display.?) orelse return error.Registry;
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(peer, display.?, &trace, 1);
    try expect(trace.shm_name != 0);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_shm proxy for this exact interface; restore its C type after checking non-null.
    const shm: *c.struct_wl_shm = @ptrCast(c.wl_registry_bind(registry, trace.shm_name, &c.wl_shm_interface, 1) orelse return error.Shm);
    try equal(@as(c_int, 0), c.wl_shm_add_listener(shm, &Trace.shm_listener, &trace));
    const original = try makeBacking(8192);
    // zig-audit: acknowledge discard
    // reason: Retire the test-owned original backing after the independent libwayland descriptor-transfer witness.
    defer _ = linux.close(original);
    var transferred = try makeBacking(4096);
    defer if (transferred >= 0) {
        // zig-audit: acknowledge discard
        // reason: Fallback cleanup applies only while this original backing endpoint has not already been explicitly retired.
        _ = linux.close(transferred);
    };
    const first = c.wl_shm_create_pool(shm, original, 4096) orelse return error.Pool;
    const second = c.wl_shm_create_pool(shm, transferred, 4096) orelse return error.Pool;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the first SHM pool proxy through its C base type.
    const first_id = c.wl_proxy_get_id(@ptrCast(first));
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the second SHM pool proxy through its C base type.
    const second_id = c.wl_proxy_get_id(@ptrCast(second));
    try drive(peer, display.?, &trace, 2);
    try equal(@as(usize, 2), trace.format_count);
    try equal([2]u32{ c.WL_SHM_FORMAT_ARGB8888, c.WL_SHM_FORMAT_XRGB8888 }, trace.formats);
    const close_status = linux.errno(linux.close(transferred));
    transferred = -1;
    try equal(linux.E.SUCCESS, close_status);
    try equal(@as(?usize, 4096), fixture.poolSize(@fromBackingInt(@intCast(first_id))));
    try equal(@as(?usize, 4096), fixture.poolSize(@fromBackingInt(@intCast(second_id))));
    const a = try PoolObservation.get(&fixture, first_id);
    const b = try PoolObservation.get(&fixture, second_id);
    try expect(a.fd != b.fd and a.fd != original);
    try a.live();
    try b.live();
    c.wl_shm_pool_resize(first, 8192);
    try drive(peer, display.?, &trace, 3);
    try equal(@as(?usize, 8192), fixture.poolSize(@fromBackingInt(@intCast(first_id))));
    const resized = try PoolObservation.get(&fixture, first_id);
    try equal(a.fd, resized.fd);
    try expect(a.address != resized.address);
    var page: [1]u8 = undefined;
    try equal(linux.E.NOMEM, linux.errno(linux.mincore(a.address, 1, &page)));
    try resized.live();

    c.wl_shm_pool_destroy(first);
    try expect(c.wl_display_flush(display.?) >= 0);
    try peer.turn();
    try equal(@as(?usize, null), fixture.poolSize(@fromBackingInt(@intCast(first_id))));
    try resized.retired();
    try b.live();
    try drive(peer, display.?, &trace, 4);

    // Retire local proxy storage without sending the second pool destructor.
    // The server still owns its received FD until the actual socket EOF.
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland local proxy destructor releases the second pool’s local proxy without sending a destructor.
    c.wl_proxy_destroy(@ptrCast(second));
    c.wl_shm_destroy(shm);
    c.wl_registry_destroy(registry);
    c.wl_display_disconnect(display.?);
    display = null;
    try std.testing.expectError(error.ConnectionClosed, peer.turn());
    try b.retired();
}

test "independent system client buffers retain backing after pool lifetime and resize" {
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(registry);
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(peer, display, &trace, 1);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_shm proxy for this exact interface; restore its C type after checking non-null.
    const shm: *c.struct_wl_shm = @ptrCast(c.wl_registry_bind(registry, trace.shm_name, &c.wl_shm_interface, 1) orelse return error.Shm);
    defer c.wl_shm_destroy(shm);
    try equal(@as(c_int, 0), c.wl_shm_add_listener(shm, &Trace.shm_listener, &trace));
    const original = try makeBacking(8192);
    // zig-audit: acknowledge discard
    // reason: Retire the test-owned original backing after the independent libwayland descriptor-transfer witness.
    defer _ = linux.close(original);
    const marker = [_]u8{ 0x11, 0x32, 0x54, 0x76 };
    try equal(marker.len, linux.pwrite(original, &marker, marker.len, 1024));
    const pool = c.wl_shm_create_pool(shm, original, 4096) orelse return error.Pool;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the exact SHM pool proxy through its C base type.
    const pool_id = c.wl_proxy_get_id(@ptrCast(pool));
    const a = c.wl_shm_pool_create_buffer(pool, 0, 16, 16, 64, c.WL_SHM_FORMAT_ARGB8888) orelse return error.Buffer;
    const b = c.wl_shm_pool_create_buffer(pool, 1024, 16, 16, 64, c.WL_SHM_FORMAT_XRGB8888) orelse return error.Buffer;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the first actual buffer proxy through its C base type.
    const a_id = c.wl_proxy_get_id(@ptrCast(a));
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the second actual buffer proxy through its C base type.
    const b_id = c.wl_proxy_get_id(@ptrCast(b));
    try drive(peer, display, &trace, 2);
    try equal(@as(usize, 2), trace.format_count);
    try equal([2]u32{ c.WL_SHM_FORMAT_ARGB8888, c.WL_SHM_FORMAT_XRGB8888 }, trace.formats);
    const before = try PoolObservation.get(&fixture, pool_id);
    const ai = for (fixture.buffers) |slot| {
        if (slot != null and slot.?.id != null and @backingInt(slot.?.id.?) == a_id) break slot.?;
    } else return error.MissingBuffer;
    const bi = for (fixture.buffers) |slot| {
        if (slot != null and slot.?.id != null and @backingInt(slot.?.id.?) == b_id) break slot.?;
    } else return error.MissingBuffer;
    try equal(ai.backing, bi.backing);
    try equal(@as(usize, 2), fixture.pools[ai.backing].?.buffer_refs);
    try equal(@as(u32, c.WL_SHM_FORMAT_ARGB8888), @backingInt(ai.format));
    try equal(@as(u32, c.WL_SHM_FORMAT_XRGB8888), @backingInt(bi.format));
    c.wl_shm_pool_resize(pool, 8192);
    try drive(peer, display, &trace, 3);
    const resized = try PoolObservation.get(&fixture, pool_id);
    try equal(before.fd, resized.fd);
    try expect(before.address != resized.address);
    try std.testing.expectEqualSlices(u8, &marker, fixture.pools[bi.backing].?.memory[bi.offset..][0..4]);
    c.wl_shm_pool_destroy(pool);
    try drive(peer, display, &trace, 4);
    try equal(@as(?usize, null), fixture.poolSize(@fromBackingInt(@intCast(pool_id))));
    try expect(fixture.pools[ai.backing].?.id == null);
    try resized.live();

    c.wl_buffer_destroy(a);
    try drive(peer, display, &trace, 5);
    try equal(@as(usize, 1), fixture.pools[bi.backing].?.buffer_refs);
    try resized.live();
    c.wl_buffer_destroy(b);
    try expect(c.wl_display_flush(display) >= 0);
    try peer.turn();
    try expect(fixture.pools[bi.backing] == null);
    try resized.retired();
    try drive(peer, display, &trace, 6);
    try equal(@as(c_int, 0), c.wl_display_get_error(display));
}

fn invalidSystemBuffer(invalid_format: bool) !void {
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland local proxy destructor releases the registry proxy after the terminal-error fixture.
    defer c.wl_proxy_destroy(@ptrCast(registry));
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(peer, display, &trace, 1);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_shm proxy for this exact interface; restore its C type after checking non-null.
    const shm: *c.struct_wl_shm = @ptrCast(c.wl_registry_bind(registry, trace.shm_name, &c.wl_shm_interface, 1) orelse return error.Shm);
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland local proxy destructor releases the SHM proxy after the terminal-error fixture.
    defer c.wl_proxy_destroy(@ptrCast(shm));
    try equal(@as(c_int, 0), c.wl_shm_add_listener(shm, &Trace.shm_listener, &trace));
    const fd = try makeBacking(4096);
    // zig-audit: acknowledge discard
    // reason: The fixture retains this original backing while the other peer owns duplicates; close the original once on exit.
    defer _ = linux.close(fd);
    const pool = c.wl_shm_create_pool(shm, fd, 4096) orelse return error.Pool;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland local proxy destructor releases the pool proxy after the terminal-error fixture.
    defer c.wl_proxy_destroy(@ptrCast(pool));
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the exact SHM pool proxy through its C base type.
    const pool_id = c.wl_proxy_get_id(@ptrCast(pool));
    try drive(peer, display, &trace, 2);
    const witness = try PoolObservation.get(&fixture, pool_id);
    const invalid = c.wl_shm_pool_create_buffer(pool, if (invalid_format) 0 else 4080, 8, 8, 32, if (invalid_format) 2 else c.WL_SHM_FORMAT_ARGB8888) orelse return error.Buffer;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland local proxy destructor releases the locally reserved invalid buffer proxy after the terminal-error fixture.
    defer c.wl_proxy_destroy(@ptrCast(invalid));
    try expect(c.wl_display_flush(display) >= 0);
    try peer.turn();
    try expect(peer.terminal);
    try peer.turn();
    try witness.retired();
    var pollfds = [_]linux.pollfd{.{ .fd = c.wl_display_get_fd(display), .events = linux.POLL.IN }};
    try equal(@as(usize, 1), linux.poll(&pollfds, pollfds.len, 250));
    try equal(@as(c_int, -1), c.wl_display_dispatch(display));
    var interface: [*c]const c.struct_wl_interface = null;
    var object: u32 = 0;
    try equal(@as(u32, if (invalid_format) 0 else 1), c.wl_display_get_protocol_error(display, &interface, &object));
    try equal(pool_id, object);
    try expect(interface != null);
    try std.testing.expectEqualStrings("wl_shm_pool", std.mem.span(interface.*.name));
}

test "system client observes unsupported format wire error" {
    try invalidSystemBuffer(true);
}
test "system client observes out-of-bounds extent wire error" {
    try invalidSystemBuffer(false);
}

const Releases = struct {
    id: u32,
    count: usize = 0,
    // zig-audit: acknowledge anyopaque
    // reason: The C buffer release listener receives that specific buffer’s Releases receipt context.
    fn release(context: ?*anyopaque, buffer: ?*c.struct_wl_buffer) callconv(.c) void {
        // zig-audit: acknowledge align_cast
        // reason: The original buffer-specific Releases pointer is supplied to the C listener at its natural alignment.
        // zig-audit: acknowledge ptr_cast
        // reason: Restore the concrete buffer-specific Releases type of the exact context paired with this C callback.
        const trace: *Releases = @ptrCast(@alignCast(context));
        // zig-audit: acknowledge ptr_cast
        // reason: The generic libwayland wl_proxy ID accessor receives the buffer that emitted the C release callback through its C base type.
        std.debug.assert(c.wl_proxy_get_id(@ptrCast(buffer)) == trace.id);
        trace.count += 1;
    }
    const listener: c.struct_wl_buffer_listener = .{ .release = release };
};

test "system client observes pending replacement, commit, detach and final surface backing lifetime" {
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var fixture: Fixture = .{};
    try fixture.open(&fds[1]);
    defer fixture.close();
    const peer = &fixture.peer;
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(registry);
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(peer, display, &trace, 1);
    try expect(trace.compositor_name != 0);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_compositor proxy for this exact interface; restore its C type after checking non-null.
    const compositor: *c.struct_wl_compositor = @ptrCast(c.wl_registry_bind(registry, trace.compositor_name, &c.wl_compositor_interface, 1) orelse return error.Compositor);
    defer c.wl_compositor_destroy(compositor);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_shm proxy for this exact interface; restore its C type after checking non-null.
    const shm: *c.struct_wl_shm = @ptrCast(c.wl_registry_bind(registry, trace.shm_name, &c.wl_shm_interface, 1) orelse return error.Shm);
    defer c.wl_shm_destroy(shm);
    try equal(@as(c_int, 0), c.wl_shm_add_listener(shm, &Trace.shm_listener, &trace));
    const fd = try makeBacking(4096);
    // zig-audit: acknowledge discard
    // reason: The fixture retains this original backing while the other peer owns duplicates; close the original once on exit.
    defer _ = linux.close(fd);
    const pool = c.wl_shm_create_pool(shm, fd, 4096) orelse return error.Pool;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the exact SHM pool proxy through its C base type.
    const pool_id = c.wl_proxy_get_id(@ptrCast(pool));
    const a = c.wl_shm_pool_create_buffer(pool, 0, 8, 8, 32, c.WL_SHM_FORMAT_ARGB8888) orelse return error.Buffer;
    const b = c.wl_shm_pool_create_buffer(pool, 256, 8, 8, 32, c.WL_SHM_FORMAT_XRGB8888) orelse return error.Buffer;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the first actual buffer proxy through its C base type.
    var ar: Releases = .{ .id = c.wl_proxy_get_id(@ptrCast(a)) };
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the second actual buffer proxy through its C base type.
    var br: Releases = .{ .id = c.wl_proxy_get_id(@ptrCast(b)) };
    try equal(@as(c_int, 0), c.wl_buffer_add_listener(a, &Releases.listener, &ar));
    try equal(@as(c_int, 0), c.wl_buffer_add_listener(b, &Releases.listener, &br));
    const surface = c.wl_compositor_create_surface(compositor) orelse return error.Surface;
    const sibling = c.wl_compositor_create_surface(compositor) orelse return error.Surface;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the actual created surface proxy through its C base type.
    const surface_id = c.wl_proxy_get_id(@ptrCast(surface));
    try drive(peer, display, &trace, 2);
    const index = for (fixture.surfaces, 0..) |slot, i| {
        if (slot != null and @backingInt(slot.?.id) == surface_id) break i;
    } else return error.Surface;
    const ai = for (fixture.buffers, 0..) |slot, i| {
        if (slot != null and slot.?.id != null and @backingInt(slot.?.id.?) == ar.id) break i;
    } else return error.Buffer;
    const bi = for (fixture.buffers, 0..) |slot, i| {
        if (slot != null and slot.?.id != null and @backingInt(slot.?.id.?) == br.id) break i;
    } else return error.Buffer;
    const backing = try PoolObservation.get(&fixture, pool_id);

    c.wl_surface_attach(surface, a, 1, -2);
    try drive(peer, display, &trace, 3);
    try equal(ai, fixture.surfaces[index].?.pending.attach.buffer);
    try expect(fixture.surfaces[index].?.committed == null);
    c.wl_surface_attach(surface, b, -3, 4);
    c.wl_surface_commit(surface);
    try drive(peer, display, &trace, 4);
    try equal(@as(usize, 0), ar.count);
    try equal(@as(usize, 0), br.count);
    try equal(bi, fixture.surfaces[index].?.committed.?.buffer);
    try equal([2]i32{ -3, 4 }, .{ fixture.surfaces[index].?.committed.?.x, fixture.surfaces[index].?.committed.?.y });
    c.wl_surface_attach(surface, b, 0, 0);
    c.wl_surface_commit(surface);
    c.wl_surface_commit(surface);
    try drive(peer, display, &trace, 5);
    try equal(@as(usize, 0), br.count);
    c.wl_surface_attach(surface, a, 0, 0);
    try drive(peer, display, &trace, 6);
    try equal(@as(usize, 0), br.count);
    try equal(bi, fixture.surfaces[index].?.committed.?.buffer);
    c.wl_surface_commit(surface);
    try drive(peer, display, &trace, 7);
    try equal(@as(usize, 1), br.count);
    c.wl_surface_attach(surface, null, 0, 0);
    try drive(peer, display, &trace, 8);
    try equal(@as(usize, 0), ar.count);
    c.wl_surface_commit(surface);
    try drive(peer, display, &trace, 9);
    try equal(@as(usize, 1), ar.count);
    try expect(fixture.surfaces[index].?.committed == null);

    c.wl_surface_attach(surface, b, 0, 0);
    c.wl_surface_commit(surface);
    c.wl_surface_attach(sibling, b, 0, 0);
    c.wl_surface_commit(sibling);
    try drive(peer, display, &trace, 10);
    try equal(@as(usize, 2), fixture.buffers[bi].?.committed_refs);
    c.wl_surface_destroy(surface);
    try drive(peer, display, &trace, 11);
    try equal(@as(usize, 1), br.count);
    try equal(@as(usize, 1), fixture.buffers[bi].?.committed_refs);

    // Destroy both buffer wire resources and the pool; the surviving
    // surface's committed reference alone keeps the backing live.
    c.wl_shm_pool_destroy(pool);
    c.wl_buffer_destroy(a);
    c.wl_buffer_destroy(b);
    try drive(peer, display, &trace, 12);
    try expect(fixture.buffers[ai] == null and fixture.buffers[bi].?.id == null);
    try backing.live();
    c.wl_surface_destroy(sibling);
    try expect(c.wl_display_flush(display) >= 0);
    try peer.turn();
    try backing.retired();
    try expect(fixture.buffers[bi] == null);
    try drive(peer, display, &trace, 13);
    try equal(@as(usize, 1), br.count);
    try equal(@as(c_int, 0), c.wl_display_get_error(display));
}

test "independent system client exercises caller-owned compositor and region handlers" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        regions: usize = 0,
        additions: usize = 0,
        destroys: usize = 0,
        stamp: u64 = 0,

        fn compositor(peer: *server.Peer, _: Id, t: *@This(), request: wl.Compositor.Request) !void {
            switch (request) {
                .create_region => |create| {
                    try expect(try peer.admitResource(create.id, wl.Region, 1, t, .{ .request = region }));
                    t.stamp = peer.resource(create.id).?.stamp;
                    t.regions += 1;
                },
                else => return error.UnexpectedRequest,
            }
        }

        fn region(peer: *server.Peer, object: Id, t: *@This(), request: wl.Region.Request) !void {
            switch (request) {
                .add => |add| {
                    try equal(@as(i32, -5), add.x);
                    try equal(@as(i32, 7), add.y);
                    try equal(@as(i32, 90), add.width);
                    try equal(@as(i32, 41), add.height);
                    t.additions += 1;
                },
                .destroy => {
                    try peer.retireResource(object, t.stamp);
                    t.destroys += 1;
                },
                else => return error.UnexpectedRequest,
            }
        }
    };

    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var external: External = .{};
    try peer.registerGlobal(server.Global.init(9, wl.Compositor, 1, &external, .{ .request = External.compositor }));
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(registry);
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(&peer, display, &trace, 1);
    try equal(@as(u32, 9), trace.compositor_name);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_compositor proxy for this exact interface; restore its C type after checking non-null.
    const compositor: *c.struct_wl_compositor = @ptrCast(c.wl_registry_bind(registry, trace.compositor_name, &c.wl_compositor_interface, 1) orelse return error.Compositor);
    defer c.wl_compositor_destroy(compositor);
    const region = c.wl_compositor_create_region(compositor) orelse return error.Region;
    // zig-audit: acknowledge ptr_cast
    // reason: The generic libwayland wl_proxy ID accessor receives the actual created region proxy through its C base type.
    const id: Id = @fromBackingInt(c.wl_proxy_get_id(@ptrCast(region)));
    c.wl_region_add(region, -5, 7, 90, 41);
    try drive(&peer, display, &trace, 2);
    try equal(@as(usize, 1), external.regions);
    try equal(@as(usize, 1), external.additions);
    try equal(&wl.Region.interface, peer.resource(id).?.interface);
    try equal(external.stamp, peer.resource(id).?.stamp);
    c.wl_region_destroy(region);
    try drive(&peer, display, &trace, 3);
    try equal(@as(usize, 1), external.destroys);
    try expect(peer.resource(id) == null);
}

test "independent system keyboard receives a real server-owned descriptor" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        fd: i32,
        keymaps: usize = 0,
        received: [6]u8 = undefined,
        size: usize = 0,
        cloexec: bool = true,
        ordered: bool = true,

        fn seat(peer: *server.Peer, object: Id, t: *@This(), request: wl.Seat.Request) !void {
            switch (request) {
                .get_keyboard => |keyboard| {
                    try expect(try peer.admitResource(keyboard.id, wl.Keyboard, peer.resource(object).?.version, t, .{ .request = keyboardRequest }));
                    const stamp = peer.resource(keyboard.id).?.stamp;
                    for (0..64) |index| try (wl.Keyboard{ .id = keyboard.id, .stamp = stamp }).sendKeymap(peer, .xkb_v1, .{ .duplicate = t.fd }, @intCast(6 + index));
                },
                .release => try peer.retireResource(object, peer.resource(object).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
        fn bound(peer: *server.Peer, object: Id, _: u32, _: *@This()) !void {
            try (wl.Seat{ .id = object, .stamp = peer.resource(object).?.stamp }).sendCapabilities(peer, .{ .keyboard = true });
        }
        fn keyboardRequest(peer: *server.Peer, object: Id, _: *@This(), request: wl.Keyboard.Request) !void {
            switch (request) {
                .release => try peer.retireResource(object, peer.resource(object).?.stamp),
            }
        }
        // zig-audit: acknowledge anyopaque
        // reason: The C wl_seat listener ABI requires a user context even though this fixture ignores capabilities.
        fn caps(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: u32) callconv(.c) void {}
        // zig-audit: acknowledge anyopaque
        // reason: The C keyboard listener receives the caller’s exact stable keymap receipt context.
        fn keymap(context: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, fd: i32, length: u32) callconv(.c) void {
            // zig-audit: acknowledge align_cast
            // reason: The original keyboard keymap External pointer is supplied to the C listener at its natural alignment.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore the concrete keyboard keymap External type of the exact context paired with this C callback.
            const t: *@This() = @ptrCast(@alignCast(context));
            // zig-audit: acknowledge discard
            // reason: The C keymap event transfers this exact descriptor to the listener; retire it on every callback return.
            defer _ = linux.close(fd);
            if (length != t.received.len + t.keymaps) {
                t.ordered = false;
                return;
            }
            const flags = linux.fcntl(fd, linux.F.GETFD, 0);
            t.cloexec = t.cloexec and linux.errno(flags) == .SUCCESS and flags & linux.FD_CLOEXEC != 0;
            const n = linux.pread(fd, &t.received, t.received.len, 0);
            if (linux.errno(n) == .SUCCESS) {
                t.size = n;
                t.keymaps += 1;
            }
        }
        const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = caps, .name = null };
        const keyboard_listener: c.struct_wl_keyboard_listener = .{ .keymap = keymap, .enter = null, .leave = null, .key = null, .modifiers = null, .repeat_info = null };
    };

    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    const fd = try makeBacking(4096);
    // zig-audit: acknowledge discard
    // reason: The fixture retains this original backing while the other peer owns duplicates; close the original once on exit.
    defer _ = linux.close(fd);
    try equal(@as(usize, 6), linux.pwrite(fd, "keymap", 6, 0));
    var external: External = .{ .fd = fd };
    try peer.registerGlobal(server.Global.init(13, wl.Seat, 7, &external, .{ .request = External.seat, .bound = External.bound }));
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(registry);
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(&peer, display, &trace, 1);
    try equal(@as(u32, 13), trace.seat_name);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_seat proxy for this exact interface; restore its C type after checking non-null.
    const seat: *c.struct_wl_seat = @ptrCast(c.wl_registry_bind(registry, trace.seat_name, &c.wl_seat_interface, 7) orelse return error.Seat);
    try equal(@as(c_int, 0), c.wl_seat_add_listener(seat, &External.seat_listener, &external));
    const keyboard = c.wl_seat_get_keyboard(seat) orelse return error.Keyboard;
    try equal(@as(c_int, 0), c.wl_keyboard_add_listener(keyboard, &External.keyboard_listener, &external));
    try drive(&peer, display, &trace, 2);
    try equal(@as(usize, 64), external.keymaps);
    try expect(external.ordered);
    try expect(peer.outgoing_fds.items.len == 0 and peer.outgoing_marks.items.len == 0);
    try equal(@as(usize, 6), external.size);
    try std.testing.expectEqualStrings("keymap", &external.received);
    try expect(external.cloexec);
    try equal(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    c.wl_keyboard_release(keyboard);
    c.wl_seat_release(seat);
    try drive(&peer, display, &trace, 3);
}

test "independent system data device receives and reuses an introduced server ID" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        device: ?Handle = null,
        offer: ?*c.struct_wl_data_offer = null,
        offer_id: u32 = 0,
        mime_count: usize = 0,
        selections: usize = 0,
        destroyed: usize = 0,
        listener_ok: bool = true,

        fn seat(peer: *server.Peer, id: Id, _: *@This(), request: wl.Seat.Request) !void {
            switch (request) {
                .release => try peer.retireResource(id, peer.resource(id).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
        fn manager(peer: *server.Peer, id: Id, t: *@This(), request: wl.DataDeviceManager.Request) !void {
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
        fn deviceRequest(peer: *server.Peer, id: Id, _: *@This(), request: wl.DataDevice.Request) !void {
            switch (request) {
                .release => try peer.retireResource(id, peer.resource(id).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
        fn offerRequest(peer: *server.Peer, id: Id, _: *@This(), request: wl.DataOffer.Request) !void {
            switch (request) {
                .destroy => try peer.retireResource(id, peer.resource(id).?.stamp),
                else => return error.UnexpectedRequest,
            }
        }
        fn offerDestroyed(_: *server.Peer, _: Id, _: server.Resource, t: *@This(), reason: server.DestroyReason) void {
            if (reason == .retired) t.destroyed += 1;
        }
        // zig-audit: acknowledge anyopaque
        // reason: The C data-device new-offer callback receives the exact caller-owned External context.
        fn newOffer(context: ?*anyopaque, _: ?*c.struct_wl_data_device, offer: ?*c.struct_wl_data_offer) callconv(.c) void {
            // zig-audit: acknowledge align_cast
            // reason: The original data-device offer External pointer is supplied to the C listener at its natural alignment.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore the concrete data-device offer External type of the exact context paired with this C callback.
            const t: *@This() = @ptrCast(@alignCast(context));
            t.offer = offer;
            // zig-audit: acknowledge ptr_cast
            // reason: The generic libwayland wl_proxy ID accessor receives the server-created data-offer proxy through its C base type.
            t.offer_id = c.wl_proxy_get_id(@ptrCast(offer));
            if (c.wl_data_offer_add_listener(offer, &offer_listener, t) != 0) t.listener_ok = false;
        }
        // zig-audit: acknowledge anyopaque
        // reason: The C data-offer listener is installed with the same exact External receipt context.
        fn mime(context: ?*anyopaque, _: ?*c.struct_wl_data_offer, value: [*c]const u8) callconv(.c) void {
            // zig-audit: acknowledge align_cast
            // reason: The original data-offer External pointer is supplied to the C listener at its natural alignment.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore the concrete data-offer External type of the exact context paired with this C callback.
            const t: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, std.mem.span(value), "text/plain")) t.mime_count += 1;
        }
        // zig-audit: acknowledge anyopaque
        // reason: The C data-device selection callback receives its installed External context.
        fn selection(context: ?*anyopaque, _: ?*c.struct_wl_data_device, offer: ?*c.struct_wl_data_offer) callconv(.c) void {
            // zig-audit: acknowledge align_cast
            // reason: The original data-device selection External pointer is supplied to the C listener at its natural alignment.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore the concrete data-device selection External type of the exact context paired with this C callback.
            const t: *@This() = @ptrCast(@alignCast(context));
            if (offer != null and offer == t.offer) t.selections += 1;
        }
        const offer_listener: c.struct_wl_data_offer_listener = .{ .offer = mime, .source_actions = null, .action = null };
        const device_listener: c.struct_wl_data_device_listener = .{ .data_offer = newOffer, .enter = null, .leave = null, .motion = null, .drop = null, .selection = selection };
    };

    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var external: External = .{};
    try peer.registerGlobal(server.Global.init(21, wl.Seat, 7, &external, .{ .request = External.seat }));
    try peer.registerGlobal(server.Global.init(22, wl.DataDeviceManager, 3, &external, .{ .request = External.manager }));
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var trace: Trace = .{};
    const registry = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(registry);
    try equal(@as(c_int, 0), c.wl_registry_add_listener(registry, &Trace.registry_listener, &trace));
    try drive(&peer, display, &trace, 1);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_seat proxy for this exact interface; restore its C type after checking non-null.
    const seat: *c.struct_wl_seat = @ptrCast(c.wl_registry_bind(registry, trace.seat_name, &c.wl_seat_interface, 7) orelse return error.Seat);
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_data_device_manager proxy for this exact interface; restore its C type after checking non-null.
    const manager: *c.struct_wl_data_device_manager = @ptrCast(c.wl_registry_bind(registry, trace.data_manager_name, &c.wl_data_device_manager_interface, 3) orelse return error.Manager);
    defer c.wl_data_device_manager_destroy(manager);
    const device = c.wl_data_device_manager_get_data_device(manager, seat) orelse return error.Device;
    try equal(@as(c_int, 0), c.wl_data_device_add_listener(device, &External.device_listener, &external));
    try drive(&peer, display, &trace, 2);
    const parent = external.device.?;
    var previous: ?wl.DataOffer = null;
    for (0..2) |i| {
        const offer = try (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendDataOffer(&peer, &external, .{ .request = External.offerRequest, .destroy = External.offerDestroyed });
        if (previous) |old| {
            try equal(old.id, offer.id);
            try expect(old.stamp != offer.stamp);
        }
        try offer.sendOffer(&peer, "text/plain");
        try (wl.DataDevice{ .id = parent.id, .stamp = parent.stamp }).sendSelection(&peer, offer);
        try drive(&peer, display, &trace, @intCast(3 + i * 2));
        try expect(external.listener_ok);
        try equal(@backingInt(offer.id), external.offer_id);
        try equal(i + 1, external.mime_count);
        try equal(i + 1, external.selections);
        c.wl_data_offer_destroy(external.offer);
        external.offer = null;
        try drive(&peer, display, &trace, @intCast(4 + i * 2));
        try equal(i + 1, external.destroyed);
        try expect(peer.resource(offer.id) == null);
        previous = offer;
    }
    c.wl_data_device_release(device);
    c.wl_seat_release(seat);
    try drive(&peer, display, &trace, 7);
}

test "independent registries see dynamic global withdrawal and racing bind" {
    var sequence: server.DisplaySequence = .{};
    const External = struct {
        bound_withdrawn: usize = 0,
        releases: usize = 0,

        fn request(peer: *server.Peer, object: Id, t: *@This(), value: wl.Output.Request) !void {
            switch (value) {
                .release => {
                    try peer.retireResource(object, peer.resource(object).?.stamp);
                    t.releases += 1;
                },
            }
        }

        fn bound(peer: *server.Peer, _: Id, _: u32, t: *@This()) !void {
            if (!peer.globalAvailable(41)) t.bound_withdrawn += 1;
        }
    };
    var fds: [2]i32 = undefined;
    try equal(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var external: External = .{};
    const display = c.wl_display_connect_to_fd(fds[0]) orelse return error.Display;
    defer c.wl_display_disconnect(display);
    var a: Trace = .{};
    var b: Trace = .{};
    var fresh: Trace = .{};
    const ra = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(ra);
    const rb = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(rb);
    try equal(@as(c_int, 0), c.wl_registry_add_listener(ra, &Trace.registry_listener, &a));
    try equal(@as(c_int, 0), c.wl_registry_add_listener(rb, &Trace.registry_listener, &b));
    try drive(&peer, display, &a, 1);
    try equal(@as(usize, 0), a.output_announcements);
    try peer.registerGlobal(server.Global.init(41, wl.Output, 3, &external, .{ .request = External.request, .bound = External.bound }));
    try expect(peer.globalAvailable(41));
    try std.testing.expectError(error.GlobalStillActive, peer.destroyGlobal(41));
    try drive(&peer, display, &a, 2);
    try equal(@as(usize, 1), a.output_announcements);
    try equal(@as(usize, 1), b.output_announcements);
    // The client queues a real bind before observing the withdrawal.
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland returns an erased newly bound wl_output proxy for this exact interface; restore its C type after checking non-null.
    const output: *c.struct_wl_output = @ptrCast(c.wl_registry_bind(ra, a.output_name, &c.wl_output_interface, 3) orelse return error.Output);
    try peer.withdrawGlobal(41);
    try expect(!peer.globalAvailable(41));
    try drive(&peer, display, &a, 3);
    try equal(@as(usize, 1), a.output_removals);
    try equal(@as(usize, 1), b.output_removals);
    try equal(@as(usize, 1), external.bound_withdrawn);
    c.wl_output_release(output);
    try drive(&peer, display, &a, 4);
    try equal(@as(usize, 1), external.releases);
    const rc = c.wl_display_get_registry(display) orelse return error.Registry;
    defer c.wl_registry_destroy(rc);
    try equal(@as(c_int, 0), c.wl_registry_add_listener(rc, &Trace.registry_listener, &fresh));
    try drive(&peer, display, &a, 5);
    try equal(@as(usize, 0), fresh.output_announcements);
    // The fixture knows all queued client requests have now drained.
    try peer.destroyGlobal(41);
    try std.testing.expectError(error.InvalidGlobal, peer.registerGlobal(server.Global.init(41, wl.Output, 3, &external, .{ .request = External.request })));
    try peer.registerGlobal(server.Global.init(42, wl.Output, 3, &external, .{ .request = External.request }));
    try drive(&peer, display, &a, 6);
    try equal(@as(usize, 2), a.output_announcements);
    try equal(@as(usize, 2), b.output_announcements);
    try equal(@as(usize, 1), fresh.output_announcements);
    try equal(@as(u32, 42), fresh.output_name);
}
