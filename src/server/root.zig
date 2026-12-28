//! Experimental server transport for explicitly adopted Unix stream peers.
//! Protocol roles may register typed handlers; the caller owns the event loop.
const std = @import("std");
const linux = std.os.linux;
const protocol = @import("protocol");
const wire = protocol.wire;
const core = protocol.core;
const wl = @import("wayland-protocols").wl;
const socket = @import("socket");
const Fd = protocol.Fd;
const Id = protocol.ObjectId;
pub const Listener = @import("listener.zig").Listener;

/// A fixed per-connection bound; no sparse attacker-controlled allocation.
pub const object_limit = 256;
pub const server_object_limit = 64;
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
const Handler = *const fn (*Peer, Id, u32, u16, []const u8, []const Fd, ?*anyopaque) anyerror!void;
const Bind = *const fn (*Peer, Id, u32, ?*anyopaque) anyerror!void;
pub const DestroyReason = enum { retired, disconnected };
const Destroy = *const fn (*Peer, Id, Resource, ?*anyopaque, DestroyReason) void;
const Live = struct { resource: Resource, handler: Handler, context: ?*anyopaque, destroy: ?Destroy };
pub const global_limit = 16;
const Global = struct {
    name: u32,
    interface: *const protocol.Interface,
    version: u32,
    handler: Handler,
    context: ?*anyopaque,
    bound: ?Bind,
    destroy: ?Destroy,
};
const Slot = union(enum) { vacant, reserved: Live, live: Live, retiring };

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
    resources: [object_limit + server_object_limit]Slot = @splat(.vacant),
    resource_stamp: u64 = 0,
    globals: [global_limit]Global = undefined,
    global_count: usize = 0,
    registry_started: bool = false,
    dispatching: bool = false,
    closing: bool = false,
    close_requested: bool = false,
    incoming: [wire.max_message_size]u8 = undefined,
    incoming_len: usize = 0,
    incoming_fds: [wire.max_fds_out]Fd = undefined,
    incoming_fd_count: usize = 0,
    allow_request_fds: bool = false,
    active_fd_count: usize = 0,
    active_destructor: ?protocol.Handle = null,
    pools: [pool_limit]?Pool = @splat(null),
    buffers: [buffer_limit]?Buffer = @splat(null),
    surfaces: [surface_limit]?Surface = @splat(null),
    outgoing: [wire.max_message_size * 2]u8 = undefined,
    outgoing_len: usize = 0,
    outgoing_head: usize = 0,
    outgoing_fds: [wire.max_fds_out]Fd = undefined,
    outgoing_fd_count: usize = 0,
    serial: u32 = 0,
    terminal: bool = false,

    /// Validate and consume a caller-owned connected Unix stream.
    pub fn adopt(source: *Fd) !Peer {
        try socket.validate(source.*);
        var peer: Peer = .{ .fd = source.* };
        try peer.installResource(.display, wl.Display, 1, null, .{ .request = displayRequest });
        try peer.registerGlobal(global_name, wl.Fixes, 1, null, .{ .request = fixesRequest });
        source.* = -1;
        return peer;
    }

    /// Explicit private SHM lifetime experiment: wl_shm is otherwise absent.
    pub fn adoptShmPools(source: *Fd) !Peer {
        var peer = try adopt(source);
        errdefer peer.close();
        peer.allow_request_fds = true;
        try peer.registerGlobal(shm_name, wl.Shm, 1, null, .{ .request = shmRequest, .bound = shmBound });
        try peer.registerGlobal(compositor_name, wl.Compositor, 1, null, .{ .request = compositorRequest });
        return peer;
    }

    fn discardFds(peer: *Peer) void {
        for (peer.incoming_fds[0..peer.incoming_fd_count]) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
        peer.incoming_fd_count = 0;
    }

    pub fn close(peer: *Peer) void {
        if (peer.closing) return;
        if (peer.dispatching) {
            peer.close_requested = true;
            peer.terminal = true;
            return;
        }
        peer.closing = true;
        peer.terminal = true;
        // Make each occurrence unavailable before its cleanup callback.
        for (&peer.resources, 0..) |*slot, index| {
            const live = switch (slot.*) {
                .live => |value| value,
                else => continue,
            };
            slot.* = .retiring;
            if (live.destroy) |destroy| destroy(peer, idFor(index), live.resource, live.context, .disconnected);
        }
        peer.discardFds();
        for (peer.outgoing_fds[0..peer.outgoing_fd_count]) |fd| _ = linux.close(fd);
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

    /// Interest is level-triggered; flushing a complete batch immediately
    /// dispatches any already buffered request, so it needs no synthetic
    /// wake or timer while the socket has no new ingress.
    pub fn pollInterest(peer: *const Peer) !linux.pollfd {
        if (peer.fd < 0) return error.ConnectionClosed;
        return .{ .fd = peer.fd, .events = if (peer.writable()) linux.POLL.OUT else linux.POLL.IN };
    }

    /// One nonblocking turn. Queue and flush ordered events before admitting
    /// further ingress; a short write retains the exact unsent suffix.
    pub fn turn(peer: *Peer) !void {
        if (peer.dispatching or peer.closing) return error.Reentrant;
        if (peer.fd < 0) return error.ConnectionClosed;
        if (peer.writable()) {
            try peer.flush();
            if (peer.fd < 0 or peer.writable()) return;
            // A read may have carried several requests. Once the previous
            // batch drains, consume the buffered suffix before waiting for
            // kernel readiness again.
            peer.dispatch() catch |err| {
                peer.close();
                return err;
            };
            if (peer.close_requested) peer.close();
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
        if (peer.close_requested) {
            peer.close();
            return;
        }
        if (peer.writable() or peer.terminal) return;
        peer.receive() catch |err| {
            peer.close();
            return err;
        };
        if (!peer.terminal) peer.dispatch() catch |err| {
            peer.close();
            return err;
        };
        if (peer.close_requested) peer.close();
    }

    fn emit(peer: *Peer, id: Id, iface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg) !void {
        const size = try wire.encodedSize(iface.events[opcode].args, args);
        if (size > peer.outgoing.len - peer.outgoing_len) return error.OutputCapacity;
        wire.encode(peer.outgoing[peer.outgoing_len..][0..size], id, opcode, args);
        peer.outgoing_len += size;
    }

    fn flush(peer: *Peer) !void {
        const remaining = peer.outgoing[peer.outgoing_head..peer.outgoing_len];
        const progress = socket.send(peer.fd, remaining, peer.outgoing_fds[0..peer.outgoing_fd_count]) catch |err| {
            peer.close();
            return err;
        };
        switch (progress) {
            .transferred => |sent| {
                std.debug.assert(sent.fds == peer.outgoing_fd_count);
                for (peer.outgoing_fds[0..sent.fds]) |fd| _ = linux.close(fd);
                peer.outgoing_fd_count = 0;
                peer.outgoing_head += sent.bytes;
            },
            .blocked, .interrupted => return,
            .idle => unreachable,
        }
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
        var control: [socket.cmsgSpace(wire.max_fds_out)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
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
                    if (!peer.allow_request_fds or peer.incoming_fd_count == peer.incoming_fds.len) {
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
        const live = peer.liveResource(id) orelse return null;
        return live.resource;
    }

    fn resourceIndex(id: Id) ?usize {
        const raw = @backingInt(id);
        if (id.isServer()) {
            const index = raw - Id.server_start;
            return if (index < server_object_limit) object_limit + index else null;
        }
        return if (raw < object_limit) raw else null;
    }

    fn idFor(index: usize) Id {
        return @fromBackingInt(@as(u32, @intCast(if (index < object_limit) index else Id.server_start + index - object_limit)));
    }

    fn liveResource(peer: *const Peer, id: Id) ?Live {
        const index = resourceIndex(id) orelse return null;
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

    fn contextPointer(context: anytype) ?*anyopaque {
        return if (@TypeOf(context) == @TypeOf(null)) null else @ptrCast(context);
    }

    fn requestHandler(comptime T: type, comptime Context: type, comptime handler: anytype) Handler {
        return struct {
            fn dispatchRequest(p: *Peer, object: Id, ver: u32, opcode: u16, payload: []const u8, fds: []const Fd, raw: ?*anyopaque) anyerror!void {
                const request = T.Request.decode(opcode, ver, payload, fds) catch return p.refuse(object, 1, "invalid arguments");
                if (comptime Context == @TypeOf(null)) return handler(p, object, request);
                return handler(p, object, @as(Context, @ptrCast(@alignCast(raw.?))), request);
            }
        }.dispatchRequest;
    }

    fn bindHandler(comptime Context: type, comptime bound: anytype) ?Bind {
        if (comptime @TypeOf(bound) == @TypeOf(null)) return null;
        return struct {
            fn bind(p: *Peer, object: Id, version: u32, raw: ?*anyopaque) anyerror!void {
                if (comptime Context == @TypeOf(null)) return bound(p, object, version);
                return bound(p, object, version, @as(Context, @ptrCast(@alignCast(raw.?))));
            }
        }.bind;
    }

    fn destroyHandler(comptime Context: type, comptime callback: anytype) ?Destroy {
        if (comptime @TypeOf(callback) == @TypeOf(null)) return null;
        return struct {
            fn destroy(p: *Peer, id: Id, value: Resource, raw: ?*anyopaque, reason: DestroyReason) void {
                if (comptime Context == @TypeOf(null)) return callback(p, id, value, reason);
                callback(p, id, value, @as(Context, @ptrCast(@alignCast(raw.?))), reason);
            }
        }.destroy;
    }

    fn newLive(peer: *Peer, iface: *const protocol.Interface, version: u32, handler: Handler, context: ?*anyopaque, destroy: ?Destroy) !Live {
        std.debug.assert(version > 0 and version <= iface.version);
        peer.resource_stamp = std.math.add(u64, peer.resource_stamp, 1) catch return error.ResourceIdentityExhausted;
        return .{
            .resource = .{ .interface = iface, .version = version, .stamp = peer.resource_stamp },
            .handler = handler,
            .context = context,
            .destroy = destroy,
        };
    }

    fn install(peer: *Peer, id: Id, iface: *const protocol.Interface, version: u32, handler: Handler, context: ?*anyopaque, destroy: ?Destroy) !void {
        const slot = &peer.resources[resourceIndex(id).?];
        std.debug.assert(slot.* == .vacant);
        slot.* = .{ .live = try peer.newLive(iface, version, handler, context, destroy) };
    }

    fn installResource(peer: *Peer, id: Id, comptime T: type, version: u32, context: anytype, comptime callbacks: anytype) !void {
        const destroy = if (@hasField(@TypeOf(callbacks), "destroy")) callbacks.destroy else null;
        try peer.install(id, &T.interface, version, requestHandler(T, @TypeOf(context), callbacks.request), contextPointer(context), destroyHandler(@TypeOf(context), destroy));
    }

    /// Admit a client-created wire ID after the protocol role validates its
    /// request. A non-null context is an exclusively borrowed stable pointer.
    pub fn admitResource(peer: *Peer, id: Id, comptime T: type, version: u32, context: anytype, comptime callbacks: anytype) !bool {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (!peer.dispatching) return error.NoRequest;
        if (!try peer.validateNew(id)) return false;
        if (version == 0 or version > T.interface.version) return error.InvalidVersion;
        try peer.installResource(id, T, version, context, callbacks);
        return true;
    }

    /// Register one static global before any registry is exposed. A bind
    /// installs its exact resource before invoking the optional bound callback.
    /// The supplied context remains borrowed for the live peer.
    pub fn registerGlobal(peer: *Peer, name: u32, comptime T: type, version: u32, context: anytype, comptime callbacks: anytype) !void {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (peer.dispatching or peer.registry_started) return error.RegistryStarted;
        if (name == 0 or version == 0 or version > T.interface.version) return error.InvalidGlobal;
        for (peer.globals[0..peer.global_count]) |global| {
            if (global.name == name) return error.InvalidGlobal;
        }
        if (peer.global_count == global_limit) return error.GlobalLimit;
        const bound = if (@hasField(@TypeOf(callbacks), "bound")) callbacks.bound else null;
        const destroy = if (@hasField(@TypeOf(callbacks), "destroy")) callbacks.destroy else null;
        peer.globals[peer.global_count] = .{
            .name = name,
            .interface = &T.interface,
            .version = version,
            .handler = requestHandler(T, @TypeOf(context), callbacks.request),
            .context = contextPointer(context),
            .bound = bindHandler(@TypeOf(context), bound),
            .destroy = destroyHandler(@TypeOf(context), destroy),
        };
        peer.global_count += 1;
    }

    /// Allow descriptor-bearing client requests for a configured consumer.
    /// This is explicit because descriptors can precede their request bytes.
    pub fn permitRequestDescriptors(peer: *Peer) !void {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (peer.registry_started or peer.dispatching) return error.RegistryStarted;
        peer.allow_request_fds = true;
    }

    /// Transfer one exact descriptor from the current request to its owner.
    /// All unclaimed descriptors are retired when the request returns.
    pub fn takeFd(peer: *Peer, fd: Fd) !Fd {
        if (!peer.dispatching or fd < 0 or peer.terminal) return error.InvalidDescriptor;
        for (peer.incoming_fds[0..peer.active_fd_count]) |*slot| {
            if (slot.* != fd) continue;
            slot.* = -1;
            return fd;
        }
        return error.InvalidDescriptor;
    }

    fn finishRequestFds(peer: *Peer, count: usize) void {
        for (peer.incoming_fds[0..count]) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
        peer.incoming_fd_count -= count;
        std.mem.copyForwards(Fd, peer.incoming_fds[0..peer.incoming_fd_count], peer.incoming_fds[count..][0..peer.incoming_fd_count]);
    }

    fn claimedDescriptor(context: *anyopaque, fd: Fd) bool {
        const peer: *Peer = @ptrCast(@alignCast(context));
        if (std.mem.indexOfScalar(Fd, peer.incoming_fds[0..peer.incoming_fd_count], fd) != null or
            std.mem.indexOfScalar(Fd, peer.outgoing_fds[0..peer.outgoing_fd_count], fd) != null) return true;
        for (peer.pools) |pool| if (pool) |owned| {
            if (owned.fd == fd) return true;
        };
        return false;
    }

    /// Introduce one server-created child in the event that publishes it.
    /// No externally visible reservation, no sparse ID, and no ownership
    /// transfer if the event cannot be queued.
    pub fn introduce(peer: *Peer, parent: protocol.Handle, opcode: u16, comptime T: type, context: anytype, comptime callbacks: anytype, args: []const protocol.request.Arg) !protocol.Handle {
        const live = peer.resource(parent.id) orelse return error.InvalidResource;
        if (peer.terminal or live.stamp != parent.stamp) return error.InvalidResource;
        if (opcode >= live.interface.events.len or live.interface.events[opcode].since > live.version) return error.InvalidOpcode;
        const spec = live.interface.events[opcode];
        if (spec.args.len != args.len + 1 or spec.args.len > wire.max_args) return error.InvalidArgument;
        var position: ?usize = null;
        for (spec.args, 0..) |arg, i| {
            if (arg.kind != .new_id) continue;
            if (position != null or !protocol.request.interfaceMatches(&T.interface, arg.interface orelse return error.InvalidResource))
                return error.InvalidResource;
            position = i;
        }
        const at = position orelse return error.InvalidArgument;
        const index = for (peer.resources[object_limit..], object_limit..) |slot, i| {
            if (slot == .vacant) break i;
        } else return error.ServerObjectLimit;
        const destroy = if (@hasField(@TypeOf(callbacks), "destroy")) callbacks.destroy else null;
        const child = try peer.newLive(&T.interface, @min(live.version, T.interface.version), requestHandler(T, @TypeOf(context), callbacks.request), contextPointer(context), destroyHandler(@TypeOf(context), destroy));
        const handle: protocol.Handle = .{ .id = idFor(index), .stamp = child.resource.stamp };
        peer.resources[index] = .{ .reserved = child };
        errdefer peer.resources[index] = .vacant;
        var values: [wire.max_args]protocol.request.Arg = undefined;
        @memcpy(values[0..at], args[0..at]);
        values[at] = .{ .new_id = handle };
        @memcpy(values[at + 1 .. spec.args.len], args[at..]);
        try peer.sendEvent(parent.id, parent.stamp, opcode, values[0..spec.args.len]);
        return handle;
    }

    /// Queue an event for the exact still-live occurrence. Descriptor
    /// authority transfers only after the entire event is admitted. A new
    /// server ID is only valid when reserved by introduce for this event.
    pub fn sendEvent(peer: *Peer, id: Id, stamp: u64, opcode: u16, args: []const protocol.request.Arg) !void {
        const live = peer.resource(id) orelse return error.InvalidResource;
        if (live.stamp != stamp or peer.terminal) return error.InvalidResource;
        if (opcode >= live.interface.events.len or live.interface.events[opcode].since > live.version) return error.InvalidOpcode;
        const spec = live.interface.events[opcode];
        if (spec.args.len != args.len or args.len > wire.max_args) return error.InvalidArgument;
        const fd_count = spec.fdCount();
        if (fd_count > peer.outgoing_fds.len - peer.outgoing_fd_count) return error.OutputCapacity;
        var wire_args: [wire.max_args]protocol.Arg = undefined;
        var sources: [wire.max_fds_out]protocol.SendFd = undefined;
        var next_fd: usize = 0;
        var introduced: ?usize = null;
        for (spec.args, args, wire_args[0..args.len]) |arg_spec, arg, *value| {
            if (arg_spec.kind != std.meta.activeTag(arg)) return error.InvalidArgument;
            value.* = switch (arg) {
                .int => |v| .{ .int = v },
                .uint => |v| .{ .uint = v },
                .fixed => |v| .{ .fixed = v },
                .string => |v| .{ .string = v },
                .array => |v| .{ .array = v },
                .object => |handle| blk: {
                    if (handle.id == .null) {
                        if (handle.stamp != 0 or !arg_spec.nullable) return error.InvalidResource;
                    } else {
                        const target_resource = peer.resource(handle.id) orelse return error.InvalidResource;
                        if (target_resource.stamp != handle.stamp) return error.InvalidResource;
                        if (arg_spec.interface) |expected| if (!protocol.request.interfaceMatches(target_resource.interface, expected))
                            return error.InvalidResource;
                    }
                    break :blk .{ .object = handle.id };
                },
                .new_id => |handle| blk: {
                    if (introduced != null or !handle.id.isServer()) return error.InvalidResource;
                    const index = resourceIndex(handle.id) orelse return error.InvalidResource;
                    const child = switch (peer.resources[index]) {
                        .reserved => |reserved| reserved.resource,
                        else => return error.InvalidResource,
                    };
                    if (child.stamp != handle.stamp or
                        !protocol.request.interfaceMatches(child.interface, arg_spec.interface orelse return error.InvalidResource) or
                        child.version != @min(live.version, child.interface.version)) return error.InvalidResource;
                    introduced = index;
                    break :blk .{ .new_id = handle.id };
                },
                .fd => |source| blk: {
                    sources[next_fd] = source;
                    next_fd += 1;
                    break :blk .{ .fd = source.number() };
                },
            };
        }
        const size = try wire.encodedSize(spec.args, wire_args[0..args.len]);
        const deletion_bytes: usize = if (spec.destructor and !id.isServer()) wire.header_size + 4 else 0;
        if (@as(usize, size) + deletion_bytes > peer.outgoing.len - peer.outgoing_len) return error.OutputCapacity;
        var ops = socket.fd_ops;
        ops.protected_fd = peer.fd;
        ops.claimed = claimedDescriptor;
        ops.claim_context = peer;
        try protocol.send_fd.prepare(ops, sources[0..next_fd], peer.outgoing_fds[peer.outgoing_fd_count..][0..next_fd]);
        peer.outgoing_fd_count += next_fd;
        protocol.send_fd.commitMoves(sources[0..next_fd]);
        wire.encode(peer.outgoing[peer.outgoing_len..][0..size], id, opcode, wire_args[0..args.len]);
        peer.outgoing_len += size;
        if (introduced) |index| {
            const child = peer.resources[index].reserved;
            peer.resources[index] = .{ .live = child };
        }
        if (spec.destructor) try peer.retire(id);
    }

    pub fn retireResource(peer: *Peer, id: Id, stamp: u64) !void {
        const live = peer.resource(id) orelse return error.InvalidResource;
        if (id == .display or live.stamp != stamp or peer.terminal) return error.InvalidResource;
        // Client-visible resources retire on a destructor request/event,
        // except an explicitly cancelled wl_callback.
        const authorized = if (peer.active_destructor) |active| active.id == id and active.stamp == stamp else false;
        if (!authorized and (id.isServer() or !protocol.request.interfaceMatches(live.interface, &core.callback)))
            return error.NotDestructor;
        try peer.retire(id);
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
        try peer.installResource(id, wl.Surface, 1, null, .{ .request = surfaceRequest });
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
        try peer.installResource(new_id, wl.Buffer, 1, null, .{ .request = bufferRequest });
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
        const memory = Pool.map(fd, @intCast(size)) catch return peer.refuse(shm, 2, "invalid pool backing");
        errdefer _ = linux.munmap(memory.ptr, memory.len);
        try peer.installResource(id, wl.ShmPool, 1, null, .{ .request = poolRequest });
        // The request owns the borrowed descriptor until mapping and
        // resource admission succeed; transfer only the exact current FD.
        slot.* = .{ .id = id, .fd = try peer.takeFd(fd), .memory = memory };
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
        const live = peer.liveResource(id) orelse return error.InvalidResource;
        if (!id.isServer()) try peer.emit(.display, &core.display, core.display_event.delete_id, &.{.{ .uint = @backingInt(id) }});
        peer.resources[resourceIndex(id).?] = if (id.isServer() and !peer.writable()) .vacant else .retiring;
        if (live.destroy) |destroy| destroy(peer, id, live.resource, live.context, .retired);
    }

    /// Consume one complete request at a time. Incomplete messages retain
    /// their prefix; no request becomes an object before schema validation.
    fn dispatch(peer: *Peer) !void {
        while (!peer.writable() and !peer.terminal and peer.incoming_len >= wire.header_size) {
            const h = wire.Header.decode(peer.incoming[0..wire.header_size]);
            if (h.size < wire.header_size or h.size > wire.max_message_size or h.size % 4 != 0)
                return peer.refuse(.display, 1, "invalid message size");
            if (peer.incoming_len < h.size) return;
            const live = peer.liveResource(h.object) orelse return peer.refuse(.display, 0, "unknown object");
            const admitted = live.resource;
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
            {
                peer.dispatching = true;
                peer.active_fd_count = fd_count;
                peer.active_destructor = if (spec.destructor) .{ .id = h.object, .stamp = admitted.stamp } else null;
                defer {
                    peer.dispatching = false;
                    peer.active_fd_count = 0;
                    peer.active_destructor = null;
                }
                try live.handler(peer, h.object, admitted.version, h.opcode, payload, fds, live.context);
            }
            if (!peer.terminal) peer.finishRequestFds(fd_count);
            peer.incoming_len -= h.size;
            std.mem.copyForwards(u8, peer.incoming[0..peer.incoming_len], peer.incoming[h.size..][0..peer.incoming_len]);
        }
    }

    fn displayRequest(peer: *Peer, _: Id, request: wl.Display.Request) !void {
        switch (request) {
            .sync => |sync| {
                const id = sync.callback;
                if (try peer.admitResource(id, wl.Callback, 1, null, .{ .request = callbackRequest })) {
                    peer.serial +%= 1;
                    try peer.emit(id, &core.callback, 0, &.{.{ .uint = peer.serial }});
                    try peer.retire(id);
                }
            },
            .get_registry => |registry| {
                const id = registry.registry;
                if (try peer.admitResource(id, wl.Registry, 1, null, .{ .request = registryRequest })) {
                    peer.registry_started = true;
                    for (peer.globals[0..peer.global_count]) |global| {
                        try peer.emit(id, &core.registry, 0, &.{ .{ .uint = global.name }, .{ .string = global.interface.name }, .{ .uint = global.version } });
                    }
                }
            },
        }
    }

    fn callbackRequest(_: *Peer, _: Id, _: wl.Callback.Request) !void {
        return error.InvalidOpcode;
    }

    fn registryRequest(peer: *Peer, object: Id, request: wl.Registry.Request) !void {
        const bind = request.bind;
        const global = for (peer.globals[0..peer.global_count]) |candidate| {
            if (candidate.name == bind.name and std.mem.eql(u8, candidate.interface.name, bind.id.interface)) break candidate;
        } else return peer.refuse(object, 0, "unknown global or version");
        if (bind.id.version == 0 or bind.id.version > global.version) return peer.refuse(object, 0, "unknown global or version");
        const id = bind.id.id;
        if (!try peer.validateNew(id)) return;
        try peer.install(id, global.interface, bind.id.version, global.handler, global.context, global.destroy);
        if (global.bound) |bound| try bound(peer, id, bind.id.version, global.context);
    }

    fn shmBound(peer: *Peer, id: Id, _: u32) !void {
        try peer.emit(id, &wl.Shm.interface, 0, &.{.{ .uint = @backingInt(wl.Shm.Format.argb8888) }});
        try peer.emit(id, &wl.Shm.interface, 0, &.{.{ .uint = @backingInt(wl.Shm.Format.xrgb8888) }});
    }

    fn fixesRequest(peer: *Peer, object: Id, request: wl.Fixes.Request) !void {
        switch (request) {
            .destroy => try peer.retire(object),
            .destroy_registry => |destroy| {
                const registry = peer.resource(destroy.registry) orelse return peer.refuse(object, 0, "unknown registry");
                if (registry.interface != &wl.Registry.interface) return peer.refuse(object, 0, "unknown registry");
                try peer.retire(destroy.registry);
            },
            else => unreachable,
        }
    }

    fn shmRequest(peer: *Peer, object: Id, request: wl.Shm.Request) !void {
        const pool = request.create_pool;
        try peer.createPool(object, pool.id, pool.fd, pool.size);
    }

    fn poolRequest(peer: *Peer, object: Id, request: wl.ShmPool.Request) !void {
        switch (request) {
            .create_buffer => |buffer| try peer.createBuffer(object, buffer.id, buffer.offset, buffer.width, buffer.height, buffer.stride, buffer.format),
            .destroy => try peer.destroyPool(object),
            .resize => |resize| try peer.resizePool(object, resize.size),
        }
    }

    fn bufferRequest(peer: *Peer, object: Id, _: wl.Buffer.Request) !void {
        try peer.destroyBuffer(object);
    }

    fn compositorRequest(peer: *Peer, _: Id, request: wl.Compositor.Request) !void {
        switch (request) {
            .create_surface => |surface| try peer.createSurface(surface.id),
            else => return peer.refuse(.display, 1, "region unsupported"),
        }
    }

    fn surfaceRequest(peer: *Peer, object: Id, request: wl.Surface.Request) !void {
        switch (request) {
            .destroy => try peer.destroySurface(object),
            .attach => |attachment| try peer.attach(object, attachment.buffer, attachment.x, attachment.y),
            .commit => try peer.commitSurface(object),
            else => return peer.refuse(.display, 1, "surface request unsupported"),
        }
    }
};
