// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A compositor for tests to play: a `Connection` at one end of a
//! socketpair, and the other end for the test to write events into and read
//! requests out of.
//!
//! Nothing here needs a second thread: a socket buffers in both directions,
//! and object ids are allocated deterministically, so a test can write the
//! compositor's replies before the client asks for them, and read the
//! client's requests after it has sent them.

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const protocol = @import("protocol");
const Connection = @import("client").Connection;

const Fd = protocol.Fd;

/// One request the client sent, as the compositor sees it.
pub const Request = struct {
    object: protocol.ObjectId,
    opcode: u16,
    /// The arguments, a word at a time.
    words: []const u32,
};

/// Both stable fixture endpoints: the actual client owner and the test-owned peer socket.
pub const Pair = struct {
    conn: *Connection,
    owner: *@import("client").TestOwner,
    server: Fd,

    /// Create the socketpair fixture with ordinary session limits.
    pub fn init() !Pair {
        return initWithLimits(.{});
    }

    /// Use a small explicit queue budget for local admission refusal tests.
    pub fn initWithLimits(limits: protocol.Session.Limits) !Pair {
        var fds: [2]i32 = undefined;
        try testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
        // zig-audit: acknowledge discard
        // reason: If client fixture admission fails, the fake peer socket is still fixture-owned and must retire once.
        errdefer _ = linux.close(fds[1]);
        const owner = try @import("client").TestOwner.fromFdWithLimits(testing.allocator, testing.io, fds[0], limits);
        return .{ .conn = owner.conn, .owner = owner, .server = fds[1] };
    }

    /// Retire the actual client owner and any remaining fake peer endpoint.
    pub fn deinit(p: *Pair) void {
        p.owner.deinit();
        // zig-audit: acknowledge discard
        // reason: The fixture retires the retained fake compositor endpoint unless the test already consumed it.
        if (p.server >= 0) _ = linux.close(p.server);
    }

    /// Sends an event from the compositor's end, with `fds` beside it.
    pub fn send(p: *Pair, object: protocol.ObjectId, interface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg, fds: []const Fd) !void {
        var buf: [protocol.wire.max_message_size]u8 = undefined;
        const size = try protocol.wire.encodedSize(interface.events[opcode].args, args);
        protocol.wire.encode(buf[0..size], object, opcode, args);

        var control: [64]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        // zig-audit: acknowledge ptr_cast
        // reason: Construct the Linux ancillary record in the explicitly aligned local send buffer.
        const header: *linux.cmsghdr = @ptrCast(&control);
        header.* = .{ .len = @sizeOf(linux.cmsghdr) + fds.len * @sizeOf(Fd), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
        @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. fds.len * @sizeOf(Fd)], std.mem.sliceAsBytes(fds));
        const iov: [1]std.posix.iovec_const = .{.{ .base = &buf, .len = size }};
        const msg: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = if (fds.len == 0) null else &control,
            .controllen = if (fds.len == 0) 0 else std.mem.alignForward(usize, header.len, 8),
            .flags = 0,
        };
        try testing.expectEqual(size, linux.sendmsg(p.server, &msg, 0));
    }

    /// Reads exactly `bytes.len` bytes the client sent, and whatever file
    /// descriptors came with them. Transferred descriptors remain caller-owned
    /// if a later receive fails; an unappended batch is retired here.
    pub fn receive(p: *Pair, bytes: []u8, fds: *std.ArrayList(Fd)) !void {
        var got: usize = 0;
        while (got < bytes.len) {
            var iov: [1]std.posix.iovec = .{.{ .base = bytes[got..].ptr, .len = bytes.len - got }};
            var control: [256]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            var msg: linux.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = &control,
                .controllen = control.len,
                .flags = 0,
            };
            const rc = linux.recvmsg(p.server, &msg, linux.MSG.CMSG_CLOEXEC);
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
            if (rc == 0) return error.EndOfStream;
            got += rc;
            if (msg.controllen >= @sizeOf(linux.cmsghdr)) {
                // zig-audit: acknowledge ptr_cast
                // reason: The fake peer reads the populated Linux ancillary header from its explicitly aligned receive buffer.
                const header: *const linux.cmsghdr = @ptrCast(&control);
                const n = (header.len - @sizeOf(linux.cmsghdr)) / @sizeOf(Fd);
                // zig-audit: acknowledge align_cast
                // reason: The receive buffer is cmsghdr-aligned and the Linux header size aligns the following descriptor array.
                // zig-audit: acknowledge ptr_cast
                // reason: The fixture views the kernel-supplied SCM_RIGHTS payload as descriptor words for this exact receive.
                const data: [*]const Fd = @ptrCast(@alignCast(control[@sizeOf(linux.cmsghdr)..].ptr));
                fds.appendSlice(testing.allocator, data[0..n]) catch |err| {
                    // zig-audit: acknowledge discard
                    // reason: A refused append leaves the entire received batch fixture-owned.
                    for (data[0..n]) |fd| _ = linux.close(fd);
                    return err;
                };
            }
        }
    }

    /// Reads and discards everything the client has sent so far.
    pub fn drain(p: *Pair) !void {
        var buf: [4096]u8 = undefined;
        var iov: [1]std.posix.iovec = .{.{ .base = &buf, .len = buf.len }};
        var msg: linux.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        while (true) {
            const rc = linux.recvmsg(p.server, &msg, linux.MSG.DONTWAIT);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        }
    }

    /// Every request the client has sent and not yet been read, parsed.
    /// File descriptors that came with them go in `fds`, or are closed if it
    /// is null. Previously transferred descriptors remain caller-owned even
    /// if a later receive or allocation fails. Free with `freeRequests`.
    pub fn requests(p: *Pair, fds: ?*std.ArrayList(Fd)) ![]Request {
        return p.requestsAlloc(fds, testing.allocator);
    }

    fn requestsAlloc(p: *Pair, fds: ?*std.ArrayList(Fd), allocator: std.mem.Allocator) ![]Request {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        var buf: [4096]u8 align(4) = undefined;
        while (true) {
            var iov: [1]std.posix.iovec = .{.{ .base = &buf, .len = buf.len }};
            var control: [256]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            var msg: linux.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = &control,
                .controllen = control.len,
                .flags = 0,
            };
            const rc = linux.recvmsg(p.server, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            if (msg.controllen >= @sizeOf(linux.cmsghdr)) {
                // zig-audit: acknowledge ptr_cast
                // reason: The fake peer reads the populated Linux ancillary header from its explicitly aligned receive buffer.
                const header: *const linux.cmsghdr = @ptrCast(&control);
                const n = (header.len - @sizeOf(linux.cmsghdr)) / @sizeOf(Fd);
                // zig-audit: acknowledge align_cast
                // reason: The receive buffer is cmsghdr-aligned and the Linux header size aligns the following descriptor array.
                // zig-audit: acknowledge ptr_cast
                // reason: The fixture views the kernel-supplied SCM_RIGHTS payload as descriptor words for this exact receive.
                const data: [*]const Fd = @ptrCast(@alignCast(control[@sizeOf(linux.cmsghdr)..].ptr));
                if (fds) |list| {
                    list.appendSlice(testing.allocator, data[0..n]) catch |err| {
                        // zig-audit: acknowledge discard
                        // reason: A refused append leaves the entire received batch fixture-owned.
                        for (data[0..n]) |fd| _ = linux.close(fd);
                        return err;
                    };
                } else {
                    // zig-audit: acknowledge discard
                    // reason: The caller declined descriptors, so retire the complete received batch here.
                    for (data[0..n]) |fd| _ = linux.close(fd);
                }
            }
            try bytes.appendSlice(allocator, buf[0..rc]);
        }

        var list: std.ArrayList(Request) = .empty;
        errdefer {
            for (list.items) |request| allocator.free(request.words);
            list.deinit(allocator);
        }
        var offset: usize = 0;
        while (offset < bytes.items.len) {
            const header = protocol.wire.Header.decode(bytes.items[offset..][0..8]);
            const payload = bytes.items[offset + 8 .. offset + header.size];
            const words = try allocator.alloc(u32, payload.len / 4);
            errdefer allocator.free(words);
            for (words, 0..) |*w, i| w.* = std.mem.readInt(u32, payload[i * 4 ..][0..4], @import("builtin").cpu.arch.endian());
            try list.append(allocator, .{ .object = header.object, .opcode = header.opcode, .words = words });
            offset += header.size;
        }
        return list.toOwnedSlice(allocator);
    }
};

/// Release every copied request payload and the owned request list.
pub fn freeRequests(list: []const Request) void {
    for (list) |r| testing.allocator.free(r.words);
    testing.allocator.free(list);
}

test "request collection allocation refusal releases partial request storage" {
    const wl = @import("wayland-protocols").wl;
    for (0..3) |fail_index| {
        var p: Pair = try .init();
        defer p.deinit();
        const display: wl.Display = .{ .id = .display, .stamp = p.conn.requests().display().stamp };
        const registry = try display.getRegistry(p.conn.requests());
        try testing.expectEqual(@as(u32, 2), @backingInt(registry.id));
        try p.conn.flush();
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        try testing.expectError(error.OutOfMemory, p.requestsAlloc(null, failing.allocator()));
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
