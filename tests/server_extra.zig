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
