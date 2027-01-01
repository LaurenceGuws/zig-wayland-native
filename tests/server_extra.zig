//! A real peer using the consumer's exact core and extension bindings.
const std = @import("std");
const linux = std.os.linux;
const protocol = @import("protocol");
const server = @import("server");
const client = @import("client");
const bindings = @import("wayland-protocols");
const wl = bindings.wl;
const Dmabuf = bindings.zwp.LinuxDmabufV1;

const Trace = struct {
    name: u32 = 0,
    bound_version: u32 = 0,
    destroyed: bool = false,

    fn registry(self: *Trace, _: *client.Connection, _: wl.Registry, event: wl.Registry.Event) !void {
        if (event == .global and std.mem.eql(u8, event.global.interface, Dmabuf.interface.name)) {
            self.name = event.global.name;
            try std.testing.expectEqual(@as(u32, 3), event.global.version);
        }
    }

    fn bound(peer: *server.Peer, id: protocol.ObjectId, version: u32, self: *Trace) !void {
        self.bound_version = version;
        try std.testing.expect(peer.resource(id).?.interface == &Dmabuf.interface);
    }

    fn request(peer: *server.Peer, id: protocol.ObjectId, self: *Trace, value: Dmabuf.Request) !void {
        switch (value) {
            .destroy => {
                self.destroyed = true;
                try peer.retireResource(id, peer.resource(id).?.stamp);
            },
            else => return error.UnexpectedRequest,
        }
    }
};

const pump = @import("server_fixture.zig").pump;

test "consumer bindings identify actual core and extension resources on one peer" {
    var sequence: server.DisplaySequence = .{};
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    try std.testing.expect(peer.resource(.display).?.interface == &wl.Display.interface);
    var trace: Trace = .{};
    try peer.registerGlobal(server.Global.init(9, Dmabuf, 3, &trace, .{ .request = Trace.request, .bound = Trace.bound }));
    const owner = try client.TestOwner.fromFd(std.testing.allocator, std.testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    try conn.setListener(registry, &trace, Trace.registry);
    try pump(&peer, conn);
    try std.testing.expect(peer.resource(registry.id).?.interface == &wl.Registry.interface);
    try std.testing.expectEqual(@as(u32, 9), trace.name);
    const dma = try registry.bind(s, trace.name, Dmabuf, 2);
    try pump(&peer, conn);
    try std.testing.expectEqual(@as(u32, 2), trace.bound_version);
    try std.testing.expect(peer.resource(dma.id).?.interface == &Dmabuf.interface);
    try dma.destroy(s);
    try pump(&peer, conn);
    try std.testing.expect(trace.destroyed);
    try std.testing.expect(peer.resource(dma.id) == null);
}

const Binding = struct {
    var key: server.ContextKey(Binding) = .{};
    var foreign_key: server.ContextKey(Binding) = .{};
    requests: usize = 0,
    destroyed: bool = false,

    fn request(peer: *server.Peer, id: protocol.ObjectId, self: *Binding, value: Dmabuf.Request) !void {
        if (value != .destroy) return error.UnexpectedRequest;
        self.requests += 1;
        const live = peer.resolve(id, Dmabuf) orelse return error.InvalidResource;
        try peer.retireResource(id, live.stamp);
    }

    fn destroy(_: *server.Peer, _: protocol.ObjectId, _: server.Resource, self: *Binding, reason: server.DestroyReason) void {
        std.debug.assert(reason == .retired and self.requests == 1);
        self.destroyed = true;
    }
};

const Factory = struct {
    bindings: [2]Binding = @splat(.{}),
    count: usize = 0,

    fn request(_: *server.Peer, _: protocol.ObjectId, _: *Factory, _: Dmabuf.Request) !void {
        return error.FactoryUsedAsBinding;
    }

    fn bound(peer: *server.Peer, id: protocol.ObjectId, _: u32, self: *Factory) !void {
        if (self.count == self.bindings.len) return error.UnexpectedBind;
        const live = peer.resolve(id, Dmabuf) orelse return error.InvalidResource;
        const binding = &self.bindings[self.count];
        self.count += 1;
        try peer.replaceImplementation(protocol.handle(live), Dmabuf, binding, .{
            .key = &Binding.key,
            .request = Binding.request,
            .destroy = Binding.destroy,
        });
    }
};

fn inertRequest(peer: *server.Peer, id: protocol.ObjectId, value: Dmabuf.Request) !void {
    if (value != .destroy) return;
    const live = peer.resolve(id, Dmabuf) orelse return error.InvalidResource;
    try peer.retireResource(id, live.stamp);
}

test "per-bind context identity and an inert resource preserve the wire occurrence" {
    var sequence: server.DisplaySequence = .{};
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var factory: Factory = .{};
    try peer.registerGlobal(server.Global.init(9, Dmabuf, 3, &factory, .{ .request = Factory.request, .bound = Factory.bound }));
    const owner = try client.TestOwner.fromFd(std.testing.allocator, std.testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    var trace: Trace = .{};
    try conn.setListener(registry, &trace, Trace.registry);
    try pump(&peer, conn);
    const first = try registry.bind(s, trace.name, Dmabuf, 2);
    const second = try registry.bind(s, trace.name, Dmabuf, 2);
    try pump(&peer, conn);
    const one = peer.resolve(first.id, Dmabuf).?;
    const two = peer.resolve(second.id, Dmabuf).?;
    try std.testing.expectEqual(@as(usize, 2), factory.count);
    try std.testing.expect(peer.resourceContext(protocol.handle(one), Dmabuf, &Binding.key) == &factory.bindings[0]);
    try std.testing.expect(peer.resourceContext(protocol.handle(two), Dmabuf, &Binding.key) == &factory.bindings[1]);
    try std.testing.expect(peer.resourceContext(protocol.handle(one), Dmabuf, &Binding.foreign_key) == null);
    try std.testing.expect(peer.resourceContext(protocol.handle(one), wl.Callback, &Binding.key) == null);
    try std.testing.expectError(error.InvalidResource, peer.replaceImplementation(.{ .id = one.id, .stamp = two.stamp }, Dmabuf, null, .{ .request = inertRequest }));
    // The role owner retires its own context, not the client's wire ID.
    try peer.replaceImplementation(protocol.handle(one), Dmabuf, null, .{ .request = inertRequest });
    try std.testing.expect(peer.resourceContext(protocol.handle(one), Dmabuf, &Binding.key) == null);
    try std.testing.expectEqual(one.stamp, peer.resolve(one.id, Dmabuf).?.stamp);
    try first.destroy(s);
    try pump(&peer, conn);
    try std.testing.expect(peer.resolve(one.id, Dmabuf) == null);
    try std.testing.expect(!factory.bindings[0].destroyed and factory.bindings[0].requests == 0);
    try second.destroy(s);
    try pump(&peer, conn);
    try std.testing.expect(factory.bindings[1].destroyed and factory.bindings[1].requests == 1);
}

test "revoked global bind and peer-close notification precede actual resource retirement" {
    const Policy = struct {
        visible: bool = true,
        bindings: usize = 0,
        closes: usize = 0,
        disconnected_before_resources: bool = false,
        retired_after_close: bool = false,

        // zig-audit: acknowledge anyopaque
        // reason: The test installs this exact policy context with its paired visibility callback.
        fn filter(_: *const server.Peer, _: u32, iface: *const protocol.Interface, raw: *anyopaque) bool {
            // zig-audit: acknowledge align_cast
            // reason: The visibility policy installation lends the naturally aligned original concrete fixture pointer.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore only the concrete type of the exact visibility policy context paired at installation.
            const self: *@This() = @ptrCast(@alignCast(raw));
            return iface != &Dmabuf.interface or self.visible;
        }

        // zig-audit: acknowledge anyopaque
        // reason: The test installs this exact policy context with the peer close callback.
        fn onClose(peer: *server.Peer, raw: *anyopaque) void {
            // zig-audit: acknowledge align_cast
            // reason: The visibility policy installation lends the naturally aligned original concrete fixture pointer.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore only the concrete type of the exact visibility policy context paired at installation.
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.closes += 1;
            self.disconnected_before_resources = !peer.connected() and self.bindings == 1;
        }

        fn bound(_: *server.Peer, _: protocol.ObjectId, _: u32, self: *@This()) !void {
            self.bindings += 1;
        }

        fn request(_: *server.Peer, _: protocol.ObjectId, _: *@This(), _: Dmabuf.Request) !void {
            return error.UnexpectedRequest;
        }

        fn destroy(_: *server.Peer, _: protocol.ObjectId, _: server.Resource, self: *@This(), reason: server.DestroyReason) void {
            self.retired_after_close = reason == .disconnected and self.closes == 1 and self.disconnected_before_resources;
        }
    };
    var sequence: server.DisplaySequence = .{};
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var policy: Policy = .{};
    try peer.setGlobalFilter(.{ .context = &policy, .visible = Policy.filter });
    try peer.observeClose(.{ .context = &policy, .notify = Policy.onClose });
    const global = server.Global.init(9, Dmabuf, 3, &policy, .{ .request = Policy.request, .bound = Policy.bound, .destroy = Policy.destroy });
    try peer.registerGlobal(global);
    const owner = try client.TestOwner.fromFd(std.testing.allocator, std.testing.io, fds[0]);
    defer owner.deinit();
    const conn = owner.conn;
    const s = conn.requests();
    const display: wl.Display = .{ .id = .display, .stamp = s.display().stamp };
    const registry = try display.getRegistry(s);
    var trace: Trace = .{};
    try conn.setListener(registry, &trace, Trace.registry);
    try pump(&peer, conn);
    const admitted = try registry.bind(s, trace.name, Dmabuf, 2);
    try pump(&peer, conn);
    try std.testing.expectEqual(@as(usize, 1), policy.bindings);
    try std.testing.expectEqual(&Dmabuf.interface, peer.resource(admitted.id).?.interface);
    try std.testing.expectEqual(@as(u32, 2), peer.resource(admitted.id).?.version);
    policy.visible = false;
    const later = try display.getRegistry(s);
    var later_trace: Trace = .{};
    try conn.setListener(later, &later_trace, Trace.registry);
    try pump(&peer, conn);
    try std.testing.expectEqual(@as(u32, 0), later_trace.name);
    // The client legitimately remembers its original advertisement, but the
    // display has withdrawn authorization in the meantime.
    // zig-audit: acknowledge discard
    // reason: After withdrawal, this preexisting bind witness expects a terminal refusal and no additional bound resource; the client reservation is not used again.
    _ = try registry.bind(s, trace.name, Dmabuf, 2);
    try conn.flush();
    try peer.turn();
    try peer.turn();
    try std.testing.expect(try conn.readSome() == .transferred);
    try std.testing.expectError(error.ProtocolError, conn.dispatchPending());
    try std.testing.expectEqual(@as(usize, 1), policy.bindings);
    try std.testing.expectEqual(@as(usize, 1), policy.closes);
    try std.testing.expect(policy.disconnected_before_resources and policy.retired_after_close);
}

test "deferred transport failure fences authority before retiring caller-owned state" {
    const Observer = struct {
        closes: usize = 0,
        // zig-audit: acknowledge anyopaque
        // reason: The test close observer receives the original Observer context supplied at installation.
        fn close(peer: *server.Peer, raw: *anyopaque) void {
            // zig-audit: acknowledge align_cast
            // reason: The peer close observer installation lends the naturally aligned original concrete fixture pointer.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore only the concrete type of the exact peer close observer context paired at installation.
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(!peer.connected());
            self.closes += 1;
        }
    };
    var sequence: server.DisplaySequence = .{};
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
    defer _ = linux.close(fds[0]);
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var observer: Observer = .{};
    try peer.observeClose(.{ .context = &observer, .notify = Observer.close });
    peer.requestClose();
    try std.testing.expect(!peer.connected());
    try std.testing.expect(peer.fd >= 0 and peer.resource(.display) != null);
    try std.testing.expectEqual(@as(usize, 0), observer.closes);
    try peer.turn();
    try std.testing.expectEqual(@as(i32, -1), peer.fd);
    try std.testing.expectEqual(@as(usize, 1), observer.closes);
    peer.close();
    try std.testing.expectEqual(@as(usize, 1), observer.closes);
}

test "exact native admission fault observes real no-memory and disconnects only its peer" {
    const Observation = struct {
        called: bool = false,
        // zig-audit: acknowledge anyopaque
        // reason: The private no-memory callback receives the original Observation context supplied by the fixture.
        fn notify(peer: *server.Peer, context: *anyopaque) void {
            // zig-audit: acknowledge align_cast
            // reason: The no-memory observer installation lends the naturally aligned original concrete fixture pointer.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore only the concrete type of the exact no-memory observer context paired at installation.
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(peer.connected());
            self.called = true;
        }
    };
    const Survivor = struct {
        done: usize = 0,
        fn sync(self: *@This(), _: *client.Connection, _: wl.Callback, _: wl.Callback.Event) !void {
            self.done += 1;
        }
    };
    var sequence: server.DisplaySequence = .{};
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
    defer _ = linux.close(fds[0]);
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var other: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &other));
    var survivor = try server.Peer.adopt(&other[1], std.testing.allocator, &sequence, .{});
    defer survivor.close();
    const owner = try client.TestOwner.fromFd(std.testing.allocator, std.testing.io, other[0]);
    defer owner.deinit();

    var observation: Observation = .{};
    peer.failAdmissionForTest(&wl.Registry.interface, 1);
    peer.observeNoMemoryForTest(&observation, Observation.notify);
    var request: [12]u8 = undefined;
    protocol.wire.encode(&request, .display, 1, &.{.{ .new_id = @fromBackingInt(2) }});
    try std.testing.expectEqual(@as(usize, request.len), linux.write(fds[0], &request, request.len));
    try peer.turn();
    try std.testing.expect(observation.called and !peer.connected() and peer.writable());
    try std.testing.expect(peer.resource(@fromBackingInt(2)) == null);
    try peer.flushOutgoing();
    try std.testing.expectEqual(@as(i32, -1), peer.fd);

    // The surviving peer must complete a new round trip on the same display.
    const requests = owner.conn.requests();
    const display: wl.Display = .{ .id = .display, .stamp = requests.display().stamp };
    const callback = try display.sync(requests);
    var receipt: Survivor = .{};
    try owner.conn.setListener(callback, &receipt, Survivor.sync);
    try pump(&survivor, owner.conn);
    try std.testing.expectEqual(@as(usize, 1), receipt.done);
    try std.testing.expect(survivor.connected());
}

test "native transport trace records queued done before exact retirement and delete" {
    const Observer = struct {
        sequence: [3]u8 = .{ 0, 0, 0 },
        count: usize = 0,
        // zig-audit: acknowledge anyopaque
        // reason: The private transport trace receives the original Observer context supplied at installation.
        fn trace(_: *server.Peer, raw: *anyopaque, value: server.Trace) void {
            // zig-audit: acknowledge align_cast
            // reason: The transport trace observer installation lends the naturally aligned original concrete fixture pointer.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore only the concrete type of the exact transport trace observer context paired at installation.
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count >= self.sequence.len) return;
            switch (value) {
                .event => |event| {
                    if (event.receiver == @as(protocol.ObjectId, @fromBackingInt(2)) and event.opcode == 0) self.sequence[self.count] = 1 else if (event.receiver == .display and event.opcode == 1 and event.args[0].uint == 2) self.sequence[self.count] = 2 else return;
                },
                .retired => |retired| {
                    if (@backingInt(retired.handle.id) != 2 or retired.reason != .retired) return;
                    self.sequence[self.count] = 3;
                },
            }
            self.count += 1;
        }
    };
    var sequence: server.DisplaySequence = .{};
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    // zig-audit: acknowledge discard
    // reason: The fixture retains this raw peer endpoint, never adopted by the tested server; close it once on exit.
    defer _ = linux.close(fds[0]);
    var peer = try server.Peer.adopt(&fds[1], std.testing.allocator, &sequence, .{});
    defer peer.close();
    var observer: Observer = .{};
    peer.setTraceObserverForTest(&observer, Observer.trace);
    defer peer.clearTraceObserverForTest();
    var request: [12]u8 = undefined;
    protocol.wire.encode(&request, .display, 0, &.{.{ .new_id = @fromBackingInt(2) }});
    try std.testing.expectEqual(@as(usize, request.len), linux.write(fds[0], &request, request.len));
    try peer.turn();
    try std.testing.expectEqual(@as(usize, 3), observer.count);
    try std.testing.expectEqual([3]u8{ 1, 3, 2 }, observer.sequence);
    try std.testing.expect(peer.resource(@fromBackingInt(2)) == null);
}
