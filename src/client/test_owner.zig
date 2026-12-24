//! Stable heap fixture for existing socket and presentation tests only.
const std = @import("std");
const linux = std.os.linux;
const module = @import("Connection.zig");
const protocol = @import("protocol");
const TestOwner = @This();

domain: module.Domain,
owner: module.Owner = .{},
conn: *module.Connection = undefined,

fn create() !*TestOwner {
    const f = try std.testing.allocator.create(TestOwner);
    f.* = .{ .domain = module.Domain.init(1) };
    return f;
}
pub fn fromFd(gpa: std.mem.Allocator, io: std.Io, fd: protocol.Fd) !*TestOwner {
    return fromFdWithLimits(gpa, io, fd, .{});
}
pub fn fromFdWithLimits(gpa: std.mem.Allocator, _: std.Io, fd: protocol.Fd, limits: protocol.Session.Limits) !*TestOwner {
    const f = create() catch |err| {
        if (fd >= 0) _ = linux.close(fd);
        return err;
    };
    errdefer std.testing.allocator.destroy(f);
    var source = fd;
    f.conn = try f.owner.adopt(&f.domain, gpa, &source, limits);
    return f;
}
pub fn connect(gpa: std.mem.Allocator, _: std.Io, environ: *std.process.Environ.Map) !*TestOwner {
    const f = try create();
    errdefer std.testing.allocator.destroy(f);
    f.conn = try f.owner.connect(&f.domain, gpa, environ, .{});
    return f;
}
pub fn connectToPath(gpa: std.mem.Allocator, _: std.Io, path: []const u8) !*TestOwner {
    const f = try create();
    errdefer std.testing.allocator.destroy(f);
    f.conn = try f.owner.connectPath(&f.domain, gpa, path, .{});
    return f;
}
pub fn deinit(f: *TestOwner) void {
    f.owner.close() catch unreachable;
    f.domain.deinit() catch unreachable;
    std.testing.allocator.destroy(f);
}
