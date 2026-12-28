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

fn pump(peer: *server.Peer, conn: *client.Connection) !void {
    try conn.flush();
    for (0..16) |_| {
        try peer.turn();
        _ = try conn.readSome();
        _ = try conn.dispatchPending();
    }
}

test "consumer bindings identify actual core and extension resources on one peer" {
    var sequence: server.ResourceSequence = .{};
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
    var sequence: server.ResourceSequence = .{};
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
