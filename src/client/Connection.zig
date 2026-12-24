// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A connection to a Wayland compositor: a Unix socket, and a
//! `protocol.Session` to make sense of what goes over it.
//!
//! A stable owner allocates one opaque Connection and lends request-only
//! access. Events are dispatched to typed listeners by the caller reactor.
//!
//! Linux socket creation/adoption and one-attempt nonblocking send/recv
//! are owned here. Waiting, retries and cancellation belong to the caller.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const protocol = @import("protocol");
const Fd = protocol.Fd;
const socket = @import("socket.zig");
const wait = @import("wait.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("the Wayland client module is Linux-only");
}

const claims = @import("domain.zig");
pub const Domain = claims.Domain;
pub const OwnerError = claims.OwnerError;

/// Owns at most one stable connection. Keep this slot at its address from
/// first use through final retirement. The connection borrow and requests
/// borrow expire on close; do not retain or use them afterwards.
pub const Owner = struct {
    anchor: ?*Owner = null,
    connection: ?*Connection = null,

    fn check(o: *Owner) OwnerError!void {
        try claims.checkOwner(o);
    }

    fn available(o: *Owner, d: *Domain) OwnerError!void {
        try o.check();
        if (o.connection != null) return error.OwnerBusy;
        try d.check();
    }

    pub fn borrow(o: *Owner) OwnerError!*Connection {
        try o.check();
        return o.connection orelse error.NoConnection;
    }

    pub const Interest = claims.Interest;

    pub fn interest(o: *Owner) (OwnerError || Connection.IoError)!Interest {
        const c = try o.borrow();
        return .{ .occurrence = c.requests().display().stamp, .poll = try c.pollInterest() };
    }

    /// Only the exact live occurrence that supplied this readiness may
    /// consume it. The owner is stable even across close/reopen.
    pub fn advance(o: *Owner, ready: Interest) anyerror!Connection.Turn {
        const c = try o.borrow();
        if (ready.lease != 0 or ready.occurrence != c.requests().display().stamp or ready.poll.fd != c.inner().claim.fd)
            return error.StaleInterest;
        return c.advance(ready.poll.revents);
    }

    pub fn cancel(o: *Owner, ready: Interest) OwnerError!void {
        const c = try o.borrow();
        if (ready.lease != 0 or ready.occurrence != c.requests().display().stamp or ready.poll.fd != c.inner().claim.fd)
            return error.StaleInterest;
        // No prepared kernel read in the native transport.
    }

    pub fn connect(o: *Owner, d: *Domain, gpa: Allocator, environ: *std.process.Environ.Map, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.connect(environ), limits);
    }

    pub fn connectPath(o: *Owner, d: *Domain, gpa: Allocator, path: []const u8, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.openPath(path), limits);
    }

    pub fn adopt(o: *Owner, d: *Domain, gpa: Allocator, source: *Fd, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.adopt(source), limits);
    }

    fn admit(o: *Owner, d: *Domain, gpa: Allocator, claim: claims.Claim, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        errdefer _ = linux.close(claim.fd);
        const state = try gpa.create(State);
        errdefer gpa.destroy(state);
        var session = try protocol.Session.initWithLimits(gpa, limits);
        session.fd_ops = socket.fd_ops;
        session.fd_ops.?.protected_fd = claim.fd;
        session.fd_ops.?.claim_context = d;
        session.fd_ops.?.claimed = Domain.claimed;
        state.* = .{
            .gpa = gpa,
            .session = session,
            .domain = d,
            .owner = o,
            .claim = claim,
        };
        state.claim.context = &state.session;
        state.claim.owns_descriptor = ownsDescriptor;
        const c = state.borrow();
        d.link(&state.claim);
        o.connection = c;
        return c;
    }

    fn ownsDescriptor(context: *anyopaque, fd: Fd) bool {
        const s: *protocol.Session = @ptrCast(@alignCast(context));
        return s.ownsDescriptor(fd);
    }

    /// Idempotent for the original closed owner slot. Refuse copies and
    /// callback reentry before changing any resource or claim.
    pub fn close(o: *Owner) OwnerError!void {
        try o.check();
        const c = o.connection orelse return;
        const state = c.inner();
        if (state.owner != o) return error.InvalidOwner;
        if (state.dispatching) return error.Reentrant;
        o.connection = null;
        state.domain.unlink(&state.claim);
        const gpa = state.gpa;
        state.deinit();
        gpa.destroy(state);
    }
};

/// Non-owning, non-copyable-by-value view of a live connection. Copying a
/// borrowed pointer does not grant close authority. The Owner is the sole
/// destruction API. No raw Session pointer is exposed by ordinary clients.
pub const Connection = opaque {
    inline fn inner(c: *Connection) *State {
        return @ptrCast(@alignCast(c));
    }
    pub const ConnectError = State.ConnectError;
    pub const IoError = State.IoError;
    pub const Progress = State.Progress;
    pub const Turn = State.Turn;

    /// Abandon a compound application transaction that could have queued
    /// a prefix. No more I/O or requests; the canonical owner retires it.
    pub fn abandon(c: *Connection, cause: anyerror) void {
        c.inner().poison(cause);
    }

    pub inline fn requests(c: *Connection) *protocol.Requests {
        return c.inner().session.requests();
    }
    pub fn failure(c: *Connection) ?anyerror {
        return c.inner().failure;
    }
    pub fn protocolError(c: *Connection) ?protocol.Session.ProtocolError {
        return c.inner().session.protocol_error;
    }
    pub inline fn setListener(c: *Connection, object: anytype, context: anytype, comptime handler: anytype) error{InvalidObject}!void {
        return c.inner().setListener(object, context, handler);
    }
    pub inline fn clearListener(c: *Connection, object: anytype) error{InvalidObject}!void {
        return c.inner().clearListener(object);
    }
    /// Destroy a parent while explicitly admitting retirement of any
    /// independent server child introduced by its in-flight events.
    pub fn retireWithLateChild(c: *Connection, object: anytype, comptime release_opcode: u16, comptime event_opcode: u16, comptime child_destroy_opcode: u16) protocol.Session.RequestError!void {
        const T = @TypeOf(object);
        try c.inner().session.retireWithLateChild(protocol.handle(object), &T.interface, release_opcode, event_opcode, child_destroy_opcode);
    }
    pub inline fn retireCallback(c: *Connection, object: anytype) error{InvalidObject}!void {
        return c.inner().session.retireCallback(protocol.handle(object));
    }
    /// Size of the next outgoing batch, without lending its bytes or FDs.
    /// Observe queue admission/retirement without granting session authority.
    pub fn pendingCounts(c: *Connection) struct { bytes: usize, fds: usize } {
        const batch = c.inner().session.pending();
        return .{ .bytes = batch.bytes.len, .fds = batch.fds.len };
    }

    pub inline fn flushSome(c: *Connection) IoError!Progress {
        return c.inner().flushSome();
    }
    pub inline fn readSome(c: *Connection) IoError!Progress {
        return c.inner().readSome();
    }
    pub inline fn dispatchPending(c: *Connection) anyerror!usize {
        return c.inner().dispatchPending();
    }
    /// Pull one frame on a connection without listeners. A message borrows
    /// input until the next pull or read and transfers its FDs to the caller.
    pub fn nextFrame(c: *Connection) anyerror!?protocol.Session.Frame {
        const state = c.inner();
        try state.healthy();
        if (state.dispatching) return error.Reentrant;
        const decoded = state.session.nextFrame();
        state.closeDiscarded();
        const frame = decoded catch |err| {
            state.poison(err);
            return err;
        } orelse return null;
        if (frame == .message and frame.message.user_fn != null) {
            for (frame.message.args) |arg| switch (arg) {
                .fd => |fd| _ = linux.close(fd),
                else => {},
            };
            state.poison(error.ListenerOnPullConnection);
            return error.ListenerOnPullConnection;
        }
        return frame;
    }

    pub inline fn pollInterest(c: *Connection) IoError!linux.pollfd {
        return c.inner().pollInterest();
    }
    pub inline fn advance(c: *Connection, revents: i16) anyerror!Turn {
        return c.inner().advance(revents);
    }

    // Old bounded diagnostic adapters, still used by original fixture
    // presentation code. They are not the final reactor API.
    pub inline fn flush(c: *Connection) IoError!void {
        return c.inner().flush();
    }
    pub inline fn read(c: *Connection) IoError!void {
        return c.inner().read();
    }
    pub inline fn dispatch(c: *Connection) anyerror!usize {
        return c.inner().dispatch();
    }
    pub inline fn dispatchUntil(c: *Connection, deadline: u64) anyerror!usize {
        return c.inner().dispatchUntil(deadline);
    }
    pub inline fn roundtrip(c: *Connection) anyerror!void {
        return c.inner().roundtrip();
    }

    // Exact wire/allocator oracle access, compiled only when used in tests.
    pub fn testSession(c: *Connection) *protocol.Session {
        if (!builtin.is_test) @compileError("raw session access is test-only");
        return &c.inner().session;
    }
};

const State = struct {
    gpa: Allocator,
    session: protocol.Session,
    domain: *Domain,
    owner: *Owner,
    claim: claims.Claim,
    failure: ?anyerror = null,
    dispatching: bool = false,

    /// What a listener looks like once its types have been erased. `setListener`
    /// makes one of these from a typed handler.
    pub const Listener = fn (data: ?*anyopaque, connection: *Connection, msg: protocol.Message) anyerror!void;

    pub const ConnectError = protocol.Session.InitError || socket.Error || OwnerError || error{
        NoRuntimeDir,
        InvalidWaylandSocket,
    };

    pub const IoError = Allocator.Error || error{
        CapacityExceeded,
        ConnectionFailed,
        Reentrant,
        Timeout,
        /// The compositor closed the connection.
        ConnectionClosed,
        /// The compositor sent more file descriptors than there was room to
        /// receive, and the rest were lost.
        FileDescriptorsTruncated,
        Unexpected,
    };

    inline fn borrow(c: *State) *Connection {
        return @ptrCast(c);
    }

    /// Closes the socket and every file descriptor received and not handed out.
    /// Nothing is flushed: call `flush` first if it matters.
    fn deinit(c: *State) void {
        // No allocation or fallible transfer during teardown.
        for (c.session.unreadFds()) |fd| _ = linux.close(fd);
        c.closeDiscarded();
        c.session.deinit();
        _ = linux.close(c.claim.fd);
    }

    // -- listeners ---------------------------------------------------------------

    /// Calls `handler` for every event `object` receives, until the object is
    /// destroyed or another listener replaces this one.
    ///
    /// `handler` is `fn (@TypeOf(context), *Connection, @TypeOf(object),
    /// @TypeOf(object).Event) void`, or the same returning an error union, whose
    /// errors come out of `dispatch`. `context` is a pointer, or `{}` for none.
    ///
    /// Strings and arrays in the event borrow from the connection's input
    /// buffer and are valid only until the handler returns. File descriptors in
    /// it belong to the handler, which must close them.
    ///
    /// A handler may send requests, but must not dispatch.
    fn setListener(c: *State, object: anytype, context: anytype, comptime handler: anytype) error{InvalidObject}!void {
        const T = @TypeOf(object);
        const Ctx = @TypeOf(context);
        const Trampoline = struct {
            fn call(data: ?*anyopaque, connection: *Connection, msg: protocol.Message) anyerror!void {
                const ctx: Ctx = fromOpaque(Ctx, data);
                const event = T.Event.decode(msg) catch |err| {
                    // A failed conversion never transferred ownership to the handler.
                    for (msg.args) |arg| switch (arg) {
                        .fd => |fd| _ = linux.close(fd),
                        else => {},
                    };
                    return err;
                };
                const result = handler(ctx, connection, T{ .id = msg.object, .stamp = msg.stamp }, event);
                if (@typeInfo(@TypeOf(result)) == .error_union) try result;
            }
        };
        const f: *const Listener = &Trampoline.call;
        try c.session.setUserData(protocol.handle(object), &T.interface, toOpaque(context), @ptrCast(f));
    }

    /// Stops calling whatever listener `object` has. Its events are still
    /// decoded, and any file descriptors in them closed.
    fn clearListener(c: *State, object: anytype) error{InvalidObject}!void {
        try c.session.setUserData(protocol.handle(object), &@TypeOf(object).interface, null, null);
    }

    fn toOpaque(context: anytype) ?*anyopaque {
        const Ctx = @TypeOf(context);
        return switch (@typeInfo(Ctx)) {
            .void => null,
            .pointer => @ptrCast(@constCast(context)),
            .optional => if (context) |p| @ptrCast(@constCast(p)) else null,
            else => @compileError("a listener's context is a pointer or {}, not " ++ @typeName(Ctx)),
        };
    }

    fn fromOpaque(comptime Ctx: type, data: ?*anyopaque) Ctx {
        return switch (@typeInfo(Ctx)) {
            .void => {},
            .pointer => @ptrCast(@alignCast(data.?)),
            .optional => if (data) |p| @ptrCast(@alignCast(p)) else null,
            else => unreachable,
        };
    }

    // -- sending -----------------------------------------------------------------

    /// One nonblocking syscall's progress. A positive transfer retires exactly
    /// the byte prefix and all SCM_RIGHTS delivered by that syscall.
    const Progress = union(enum) {
        idle,
        blocked,
        interrupted,
        transferred: struct { bytes: usize, fds: usize },
    };

    fn healthy(c: *const State) IoError!void {
        if (c.failure != null or c.session.failure != null) return error.ConnectionFailed;
    }

    fn poison(c: *State, cause: anyerror) void {
        if (c.failure == null) c.failure = cause;
        if (c.session.failure == null) c.session.failure = error.TransportFailed;
    }

    /// Attempt at most one sendmsg. EAGAIN and EINTR consume nothing.
    /// Outgoing descriptors remain queue-owned until positive transfer or teardown.
    fn flushSome(c: *State) IoError!Progress {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        const batch = c.session.pending();
        if (batch.bytes.len == 0) return .idle;
        const result = c.send(batch.bytes, batch.fds) catch |err| {
            c.poison(err);
            return err;
        };
        if (result == .transferred) c.session.consumed(result.transferred.bytes, result.transferred.fds);
        return result;
    }

    fn send(c: *State, bytes: []const u8, fds: []const Fd) IoError!Progress {
        var control: [cmsgSpace(protocol.wire.max_fds_out)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var controllen: usize = 0;
        if (fds.len > 0) {
            std.debug.assert(fds.len <= protocol.wire.max_fds_out);
            const header: *linux.cmsghdr = @ptrCast(&control);
            header.* = .{
                .len = @sizeOf(linux.cmsghdr) + fds.len * @sizeOf(Fd),
                .level = linux.SOL.SOCKET,
                .type = linux.SCM.RIGHTS,
            };
            @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. fds.len * @sizeOf(Fd)], std.mem.sliceAsBytes(fds));
            controllen = cmsgSpace(fds.len);
        }
        const iov: [1]std.posix.iovec_const = .{.{ .base = bytes.ptr, .len = bytes.len }};
        const msg: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = if (controllen == 0) null else &control,
            .controllen = controllen,
            .flags = 0,
        };
        const rc = linux.sendmsg(c.claim.fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        return switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) error.ConnectionClosed else .{ .transferred = .{ .bytes = rc, .fds = fds.len } },
            .INTR => .interrupted,
            .AGAIN => .blocked,
            .PIPE, .CONNRESET => error.ConnectionClosed,
            .NOMEM, .NOBUFS => error.OutOfMemory,
            else => error.Unexpected,
        };
    }

    // -- receiving ---------------------------------------------------------------

    /// Receive at most one batch. A readiness race cannot block this call.
    /// No read or nested dispatch is permitted while a callback borrows input.
    fn readSome(c: *State) IoError!Progress {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        return c.receive() catch |err| {
            c.poison(err);
            return err;
        };
    }

    fn receive(c: *State) IoError!Progress {
        const remaining = c.session.limits.incoming_bytes - (c.session.in.items.len - c.session.in_head);
        if (remaining == 0) return error.CapacityExceeded;
        const buf = try c.session.readable(@min(4096, remaining));
        var iov: [1]std.posix.iovec = .{.{ .base = buf.ptr, .len = buf.len }};
        var control: [cmsgSpace(protocol.wire.max_fds_out)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var msg: linux.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const received = linux.recvmsg(c.claim.fd, &msg, linux.MSG.CMSG_CLOEXEC | linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        switch (linux.errno(received)) {
            .SUCCESS => {},
            .INTR => return .interrupted,
            .AGAIN => return .blocked,
            .CONNRESET => return error.ConnectionClosed,
            .NOMEM, .NOBUFS => return error.OutOfMemory,
            else => return error.Unexpected,
        }

        // The descriptors are in this process now, whatever else happens, so
        // they are taken before anything can fail.
        var offset: usize = 0;
        var failed: ?IoError = null;
        var accepted_fds: usize = 0;
        while (offset + @sizeOf(linux.cmsghdr) <= msg.controllen) {
            const header: *align(1) const linux.cmsghdr = @ptrCast(control[offset..].ptr);
            if (header.len < @sizeOf(linux.cmsghdr) or offset + header.len > msg.controllen) break;
            if (header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS) {
                const data = control[offset + @sizeOf(linux.cmsghdr) .. offset + header.len];
                var n: usize = 0;
                while (n + @sizeOf(Fd) <= data.len) : (n += @sizeOf(Fd)) {
                    const fd = std.mem.readInt(Fd, data[n..][0..@sizeOf(Fd)], builtin.cpu.arch.endian());
                    if (failed == null) {
                        c.session.receivedFd(fd) catch |e| {
                            failed = e;
                            _ = linux.close(fd);
                        };
                        if (failed == null) accepted_fds += 1;
                    } else _ = linux.close(fd);
                }
            }
            offset += std.mem.alignForward(usize, header.len, @alignOf(linux.cmsghdr));
        }
        if (failed) |e| return e;
        if (msg.flags & linux.MSG.CTRUNC != 0) return error.FileDescriptorsTruncated;
        if (received == 0) return error.ConnectionClosed;
        c.session.received(received);
        return .{ .transferred = .{ .bytes = received, .fds = accepted_fds } };
    }

    /// Dispatches every event already read, without reading more. Returns how
    /// many there were.
    fn dispatchPending(c: *State) anyerror!usize {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        c.dispatching = true;
        defer c.dispatching = false;
        return c.dispatchEvents() catch |err| {
            c.poison(err);
            return err;
        };
    }

    fn dispatchEvents(c: *State) anyerror!usize {
        var count: usize = 0;
        while (true) {
            const next = c.session.nextEvent();
            c.closeDiscarded();
            const msg = try next orelse return count;
            count += 1;
            if (msg.user_fn) |f| {
                const listener: *const Listener = @ptrCast(@alignCast(f));
                try listener(msg.user_data, c.borrow(), msg);
            } else {
                for (msg.args) |arg| switch (arg) {
                    .fd => |fd| _ = linux.close(fd),
                    else => {},
                };
            }
        }
    }

    /// Borrow the descriptor and current external-loop interest. Raw transport
    /// has no prepared-read lease: other readiness sources may win the wait.
    fn pollInterest(c: *const State) IoError!linux.pollfd {
        try c.healthy();
        return .{ .fd = c.claim.fd, .events = linux.POLL.IN | (if (c.session.queuedBytes() > 0) @as(i16, linux.POLL.OUT) else 0), .revents = 0 };
    }

    const Turn = struct {
        received: Progress = .idle,
        sent: Progress = .idle,
        events: usize = 0,
    };

    /// Advance only the supplied readiness, with at most one send and receive.
    /// Callers own the poll set, deadline, and cancellation. No sleeping here.
    fn advance(c: *State, revents: i16) anyerror!Turn {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        if (revents & linux.POLL.NVAL != 0) {
            c.poison(error.ConnectionClosed);
            return error.ConnectionClosed;
        }
        var turn: Turn = .{ .events = try c.dispatchPending() };
        if (revents & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP) != 0) {
            turn.received = try c.readSome();
            if (turn.received == .transferred) turn.events += try c.dispatchPending();
        }
        if (revents & linux.POLL.OUT != 0) turn.sent = try c.flushSome();
        return turn;
    }

    // Compatibility drivers for upstream fixture and presentation tests only.
    // The proposed application-facing API is the nonblocking primitives above.
    // These adapters share the same I/O lane, with one absolute wait budget.
    const diagnostic_timeout_ns = 2 * std.time.ns_per_s;

    const nowNs = wait.nowNs;

    fn waitReady(c: *State, events: i16, deadline: u64) IoError!i16 {
        var pfd = [_]linux.pollfd{.{ .fd = c.claim.fd, .events = events, .revents = 0 }};
        while (true) {
            switch (try wait.until(&pfd, deadline)) {
                .timeout => return error.Timeout,
                .interrupted => continue,
                .ready => {
                    if (pfd[0].revents & linux.POLL.NVAL != 0) return error.ConnectionClosed;
                    return pfd[0].revents;
                },
            }
        }
    }

    fn flush(c: *State) IoError!void {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        const deadline = try nowNs() + diagnostic_timeout_ns;
        while (c.session.queuedBytes() > 0) {
            if (try nowNs() >= deadline) {
                c.poison(error.Timeout);
                return error.Timeout;
            }
            switch (try c.flushSome()) {
                .blocked => {
                    _ = c.waitReady(linux.POLL.OUT, deadline) catch |err| {
                        c.poison(err);
                        return err;
                    };
                },
                .interrupted, .transferred => {},
                .idle => unreachable,
            }
        }
    }

    fn read(c: *State) IoError!void {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        const deadline = try nowNs() + diagnostic_timeout_ns;
        while (true) {
            if (try nowNs() >= deadline) {
                c.poison(error.Timeout);
                return error.Timeout;
            }
            switch (try c.readSome()) {
                .transferred => return,
                .blocked => {
                    _ = c.waitReady(linux.POLL.IN, deadline) catch |err| {
                        c.poison(err);
                        return err;
                    };
                },
                .interrupted => {},
                .idle => unreachable,
            }
        }
    }

    fn dispatch(c: *State) anyerror!usize {
        if (c.dispatching) return error.Reentrant;
        return c.dispatchUntil(try nowNs() + diagnostic_timeout_ns);
    }

    fn dispatchUntil(c: *State, deadline: u64) anyerror!usize {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        while (true) {
            if (try nowNs() >= deadline) {
                c.poison(error.Timeout);
                return error.Timeout;
            }
            _ = try c.flushSome();
            const already = try c.dispatchPending();
            if (already > 0) return already;
            // Wait directly instead of speculatively reading an empty socket.
            // Readiness is advisory; readSome and flushSome remain nonblocking.
            const interest = try c.pollInterest();
            const ready = c.waitReady(interest.events, deadline) catch |err| {
                c.poison(err);
                return err;
            };
            if (ready & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP) != 0) {
                if (try c.readSome() == .transferred) return c.dispatchPending();
            }
            // The next bounded turn retries the queued write, if any.
        }
    }

    /// Blocks until the compositor has handled every request sent so far, and
    /// every event it sent in reply has been dispatched.
    fn roundtrip(c: *State) anyerror!void {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        var done = false;
        const display = c.session.display();
        const callback = try c.session.reserveChild(display, &protocol.core.callback);
        c.session.requestKnown(display, &protocol.core.display, protocol.core.display_request.sync, &.{.{ .new_id = callback }}) catch |e| {
            c.session.abortReservation(callback);
            return e;
        };
        const f: *const Listener = &roundtripDone;
        c.session.setUserData(callback, &protocol.core.callback, &done, @ptrCast(f)) catch unreachable;
        // Should dispatching fail first, the callback outlives this frame, and
        // must not be left pointing into it.
        errdefer c.session.setUserData(callback, &protocol.core.callback, null, null) catch {};
        const deadline = try nowNs() + diagnostic_timeout_ns;
        while (!done) _ = try c.dispatchUntil(deadline);
    }

    fn roundtripDone(data: ?*anyopaque, _: *Connection, _: protocol.Message) anyerror!void {
        const done: *bool = @ptrCast(data.?);
        done.* = true;
    }

    fn closeDiscarded(c: *State) void {
        for (c.session.discardedFds()) |fd| _ = linux.close(fd);
        c.session.clearDiscardedFds();
    }

    fn cmsgSpace(fds: usize) usize {
        return @sizeOf(linux.cmsghdr) + std.mem.alignForward(usize, fds * @sizeOf(Fd), @alignOf(linux.cmsghdr));
    }
};
