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
/// Create a stable fixture consuming the descriptor with default protocol limits.
pub fn fromFd(gpa: std.mem.Allocator, io: std.Io, fd: protocol.Fd) !*TestOwner {
    return fromFdWithLimits(gpa, io, fd, .{});
}
/// Create a stable fixture consuming the descriptor under the supplied protocol limits.
pub fn fromFdWithLimits(gpa: std.mem.Allocator, _: std.Io, fd: protocol.Fd, limits: protocol.Session.Limits) !*TestOwner {
    const f = create() catch |err| {
        // zig-audit: acknowledge discard
        // reason: Fixture allocation failed before adoption; retire the exact transferred descriptor once.
        if (fd >= 0) _ = linux.close(fd);
        return err;
    };
    errdefer std.testing.allocator.destroy(f);
    var source = fd;
    f.conn = try f.owner.adopt(&f.domain, gpa, &source, limits);
    return f;
}
/// Create a stable fixture using the supplied client environment.
pub fn connect(gpa: std.mem.Allocator, _: std.Io, environ: *std.process.Environ.Map) !*TestOwner {
    const f = try create();
    errdefer std.testing.allocator.destroy(f);
    f.conn = try f.owner.connect(&f.domain, gpa, environ, .{});
    return f;
}
/// Create a stable fixture connecting to the explicit compositor endpoint.
pub fn connectToPath(gpa: std.mem.Allocator, _: std.Io, path: []const u8) !*TestOwner {
    const f = try create();
    errdefer std.testing.allocator.destroy(f);
    f.conn = try f.owner.connectPath(&f.domain, gpa, path, .{});
    return f;
}
/// Retire the fixture connection, then its empty original domain and stable storage.
pub fn deinit(f: *TestOwner) void {
    // zig-audit: acknowledge catch_unreachable
    // reason: The heap fixture owns the original stable slot and deinit runs outside callback dispatch.
    f.owner.close() catch unreachable;
    // zig-audit: acknowledge catch_unreachable
    // reason: The immediately preceding owner close retires the only admitted claim in the original fixture domain.
    f.domain.deinit() catch unreachable;
    std.testing.allocator.destroy(f);
}
