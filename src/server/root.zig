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
const Object = enum { vacant, display, registry, fixes, retiring };

/// One exclusively transferred peer. The owner must keep this value stable and
/// close it exactly once. No other thread or descriptor alias may access it.
pub const Peer = struct {
    fd: Fd = -1,
    objects: [object_limit]Object = @splat(.vacant),
    incoming: [wire.max_message_size]u8 = undefined,
    incoming_len: usize = 0,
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

    pub fn close(peer: *Peer) void {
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
    }

    /// No fd-bearing protocol is advertised yet. Every kernel-delivered
    /// descriptor is nevertheless closed, including on ancillary truncation.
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
        var received_fds = false;
        while (offset + @sizeOf(linux.cmsghdr) <= msg.controllen) {
            const header: *align(1) const linux.cmsghdr = @ptrCast(control[offset..].ptr);
            if (header.len < @sizeOf(linux.cmsghdr) or header.len > msg.controllen - offset) break;
            if (header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS) {
                const data = control[offset + @sizeOf(linux.cmsghdr) .. offset + header.len];
                var n: usize = 0;
                while (n + @sizeOf(Fd) <= data.len) : (n += @sizeOf(Fd)) {
                    const fd = std.mem.readInt(Fd, data[n..][0..@sizeOf(Fd)], @import("builtin").cpu.arch.endian());
                    _ = linux.close(fd);
                    received_fds = true;
                }
            }
            offset += std.mem.alignForward(usize, header.len, @alignOf(linux.cmsghdr));
        }
        if (received_fds or msg.flags & linux.MSG.CTRUNC != 0) return peer.refuse(.display, 1, "descriptors unsupported");
        if (rc == 0) return error.ConnectionClosed;
        peer.incoming_len += rc;
    }

    fn object(peer: *const Peer, id: Id) Object {
        const index = @backingInt(id);
        if (index >= object_limit) return .vacant;
        return peer.objects[index];
    }

    fn admit(peer: *Peer, id: Id, kind: Object) !bool {
        const index = @backingInt(id);
        if (index <= 1 or id.isServer() or peer.object(id) != .vacant) {
            try peer.refuse(.display, 0, "invalid new object");
            return false;
        }
        if (index >= object_limit) {
            try peer.refuse(.display, 2, "object limit");
            return false;
        }
        peer.objects[index] = kind;
        return true;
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
                else => return peer.refuse(.display, 0, "unknown object"),
            };
            if (h.opcode >= iface.requests.len or iface.requests[h.opcode].since > 1)
                return peer.refuse(h.object, 1, "unsupported request");
            const spec = iface.requests[h.opcode];
            var args: [wire.max_args]protocol.Arg = undefined;
            wire.decodeArgs(peer.incoming[wire.header_size..h.size], spec.args, &.{}, args[0..spec.args.len]) catch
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
                        if (try peer.admit(id, .registry))
                            try peer.emit(id, &core.registry, 0, &.{ .{ .uint = global_name }, .{ .string = wl.Fixes.interface.name }, .{ .uint = 1 } });
                    },
                    else => unreachable,
                },
                .registry => {
                    if (args[0].uint != global_name or !std.mem.eql(u8, args[1].string.?, wl.Fixes.interface.name) or args[2].uint != 1)
                        return peer.refuse(h.object, 0, "unknown global or version");
                    _ = try peer.admit(args[3].new_id, .fixes);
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
                else => unreachable,
            }
            peer.incoming_len -= h.size;
            std.mem.copyForwards(u8, peer.incoming[0..peer.incoming_len], peer.incoming[h.size..][0..peer.incoming_len]);
        }
    }
};
