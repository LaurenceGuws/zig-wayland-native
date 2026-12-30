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
const socket = @import("socket");
const wait = @import("wait.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("the Wayland client module is Linux-only");
}

const claims = @import("domain.zig");
/// Shared domain that owns descriptor custody and connection claims.
pub const Domain = claims.Domain;
/// Errors from owner admission, stable-slot checks and retirement.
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

    /// Borrow the live connection until this owner retires it.
    pub fn borrow(o: *Owner) OwnerError!*Connection {
        try o.check();
        return o.connection orelse error.NoConnection;
    }

    /// Readiness interest tied to the exact borrowed connection occurrence.
    pub const Interest = claims.Interest;

    /// Observe readiness for the current connection without beginning a read.
    pub fn interest(o: *Owner) (OwnerError || Connection.IoError)!Interest {
        const c = try o.borrow();
        return .{ .occurrence = c.requests().display().stamp, .poll = try c.pollInterest() };
    }

    /// Only the exact live occurrence that supplied this readiness may
    /// consume it. The owner is stable even across close/reopen.
    // zig-audit: acknowledge anyerror
    // reason: The exact live occurrence may deliver arbitrary typed listener errors from Connection.advance.
    pub fn advance(o: *Owner, ready: Interest) anyerror!Connection.Turn {
        const c = try o.borrow();
        if (ready.lease != 0 or ready.occurrence != c.requests().display().stamp or ready.poll.fd != c.inner().claim.fd)
            return error.StaleInterest;
        return c.advance(ready.poll.revents);
    }

    /// Validate and retire readiness for the exact live occurrence; no kernel read was prepared.
    pub fn cancel(o: *Owner, ready: Interest) OwnerError!void {
        const c = try o.borrow();
        if (ready.lease != 0 or ready.occurrence != c.requests().display().stamp or ready.poll.fd != c.inner().claim.fd)
            return error.StaleInterest;
        // No prepared kernel read in the native transport.
    }

    /// Claim the compositor endpoint from the supplied environment.
    pub fn connect(o: *Owner, d: *Domain, gpa: Allocator, environ: *std.process.Environ.Map, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.connect(environ), limits);
    }

    /// Open and claim the named compositor endpoint.
    pub fn connectPath(o: *Owner, d: *Domain, gpa: Allocator, path: []const u8, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.openPath(path), limits);
    }

    /// Consume the caller-owned descriptor through the domain and admit a stable connection.
    pub fn adopt(o: *Owner, d: *Domain, gpa: Allocator, source: *Fd, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        try o.available(d);
        return o.admit(d, gpa, try d.adopt(source), limits);
    }

    fn admit(o: *Owner, d: *Domain, gpa: Allocator, claim: claims.Claim, limits: protocol.Session.Limits) Connection.ConnectError!*Connection {
        // zig-audit: acknowledge discard
        // reason: Admission failed before publishing the claim; close its exact consumed descriptor once.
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

    // zig-audit: acknowledge anyopaque
    // reason: Domain.Claim stores the exact stable Session address and its type-specific ownership callback.
    fn ownsDescriptor(context: *anyopaque, fd: Fd) bool {
        // zig-audit: acknowledge align_cast
        // reason: Admission installs the naturally aligned stable Session address.
        // zig-audit: acknowledge ptr_cast
        // reason: Only the callback paired with that exact Session claim reconstructs its concrete type.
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
// zig-audit: acknowledge opaque_type
// reason: A borrow must not expose the Session layout, allow by-value copies or confer Owner destruction authority.
pub const Connection = opaque {
    inline fn inner(c: *Connection) *State {
        // zig-audit: acknowledge align_cast
        // reason: Only State.borrow constructs Connection pointers from the allocated stable State.
        // zig-audit: acknowledge ptr_cast
        // reason: This is the inverse of State.borrow, within the same owner implementation.
        return @ptrCast(@alignCast(c));
    }
    /// Errors from connection admission, transport setup and session allocation.
    pub const ConnectError = State.ConnectError;
    /// Bounded transport operation failures.
    pub const IoError = State.IoError;
    /// Result of one nonblocking transport attempt.
    pub const Progress = State.Progress;
    /// Send, receive and listener progress from one readiness turn.
    pub const Turn = State.Turn;

    /// Abandon a compound application transaction that could have queued
    /// a prefix. No more I/O or requests; the canonical owner retires it.
    // zig-audit: acknowledge anyerror
    // reason: Consumer compound transactions may report their own precise failure; abandonment retains it.
    pub fn abandon(c: *Connection, cause: anyerror) void {
        c.inner().poison(cause);
    }

    /// Borrow the exact protocol request owner; event dispatch remains separate.
    pub inline fn requests(c: *Connection) *protocol.Requests {
        return c.inner().session.requests();
    }
    /// Return the first stored transport or listener failure, if present.
    // zig-audit: acknowledge anyerror
    // reason: Returns the original optional failure without replacing a typed application listener diagnostic.
    pub fn failure(c: *Connection) ?anyerror {
        return c.inner().failure;
    }
    /// Read the protocol error retained by the session, if present.
    pub fn protocolError(c: *Connection) ?protocol.Session.ProtocolError {
        return c.inner().session.protocol_error;
    }
    /// Bind a typed listener and caller-owned context to this exact object occurrence.
    // zig-audit: acknowledge anytype
    // reason: Generated object types determine their own interface and event union.
    // zig-audit: acknowledge anytype
    // reason: Caller context is its concrete pointer or void, not a transport-defined type.
    // zig-audit: acknowledge anytype
    // reason: The handler signature is checked against the concrete object, event and context types.
    pub inline fn setListener(c: *Connection, object: anytype, context: anytype, comptime handler: anytype) error{InvalidObject}!void {
        return c.inner().setListener(object, context, handler);
    }
    /// Remove the listener for this exact object occurrence.
    // zig-audit: acknowledge anytype
    // reason: Generated object types carry their exact interface and occurrence stamp.
    pub inline fn clearListener(c: *Connection, object: anytype) error{InvalidObject}!void {
        return c.inner().clearListener(object);
    }
    /// Destroy a parent while explicitly admitting retirement of any
    /// independent server child introduced by its in-flight events.
    // zig-audit: acknowledge anytype
    // reason: The generated object type supplies the exact parent interface for the existing request transaction.
    pub fn retireWithLateChild(c: *Connection, object: anytype, comptime release_opcode: u16, comptime event_opcode: u16, comptime child_destroy_opcode: u16) protocol.Session.RequestError!void {
        const T = @TypeOf(object);
        try c.inner().session.retireWithLateChild(protocol.handle(object), &T.interface, release_opcode, event_opcode, child_destroy_opcode);
    }
    /// Retire the exact callback while preserving ordered protocol cleanup.
    // zig-audit: acknowledge anytype
    // reason: Generated callback handle is converted by the protocol handle accessor, retaining its stamp.
    pub inline fn retireCallback(c: *Connection, object: anytype) error{InvalidObject}!void {
        return c.inner().session.retireCallback(protocol.handle(object));
    }
    /// Size of the next outgoing batch, without lending its bytes or FDs.
    /// Observe queue admission/retirement without granting session authority.
    pub fn pendingCounts(c: *Connection) struct { bytes: usize, fds: usize } {
        const batch = c.inner().session.pending();
        return .{ .bytes = batch.bytes.len, .fds = batch.fds.len };
    }

    /// Attempt one nonblocking send of queued requests.
    pub inline fn flushSome(c: *Connection) IoError!Progress {
        return c.inner().flushSome();
    }
    /// Attempt one nonblocking receive into bounded session storage.
    pub inline fn readSome(c: *Connection) IoError!Progress {
        return c.inner().readSome();
    }
    /// Dispatch already received events without waiting for new input.
    // zig-audit: acknowledge anyerror
    // reason: Dispatch preserves each concrete listener error across the erased callback boundary.
    pub inline fn dispatchPending(c: *Connection) anyerror!usize {
        return c.inner().dispatchPending(null);
    }
    /// Deliver only the listed live occurrences, retaining all other decoded
    /// events for the ordinary reactor. Retained storage and FDs are bounded
    /// by the incoming budgets; a refused retention fails the connection.
    /// This is not a nested dispatch API: callbacks still cannot read or pump.
    // zig-audit: acknowledge anyerror
    // reason: Selected dispatch invokes the same typed listeners and must propagate their exact errors.
    pub fn dispatchSelected(c: *Connection, objects: []const protocol.Handle) anyerror!usize {
        if (objects.len == 0) return error.EmptySelection;
        return c.inner().dispatchPending(objects);
    }
    /// Pull one frame on a connection without listeners. A message borrows
    /// input until the next pull or read and transfers its FDs to the caller.
    // zig-audit: acknowledge anyerror
    // reason: Retained public pull API exposes exact session decode failures without error translation.
    pub fn nextFrame(c: *Connection) anyerror!?protocol.Session.Frame {
        const state = c.inner();
        try state.healthy();
        if (state.dispatching) return error.Reentrant;
        if (state.session.deferred.items.len != 0) return error.ListenerOnPullConnection;
        const decoded = state.session.nextFrame();
        state.closeDiscarded();
        const frame = decoded catch |err| {
            state.poison(err);
            return err;
        } orelse return null;
        if (frame == .message and frame.message.user_fn != null) {
            State.discard(frame.message);
            state.poison(error.ListenerOnPullConnection);
            return error.ListenerOnPullConnection;
        }
        return frame;
    }

    /// Observe the borrowed descriptor and current readiness mask.
    pub inline fn pollInterest(c: *Connection) IoError!linux.pollfd {
        return c.inner().pollInterest();
    }
    /// Advance the supplied readiness without waiting or retrying.
    // zig-audit: acknowledge anyerror
    // reason: A readiness turn may dispatch a typed listener, whose precise error must escape.
    pub inline fn advance(c: *Connection, revents: i16) anyerror!Turn {
        return c.inner().advance(revents);
    }

    // Old bounded diagnostic adapters, still used by original fixture
    // presentation code. They are not the final reactor API.
    /// Flush queued requests within one bounded deadline.
    pub inline fn flush(c: *Connection) IoError!void {
        return c.inner().flush();
    }
    /// Wait for one receive within one bounded deadline.
    pub inline fn read(c: *Connection) IoError!void {
        return c.inner().read();
    }
    /// Wait for and dispatch available events within one bounded deadline.
    // zig-audit: acknowledge anyerror
    // reason: Bounded compatibility adapter propagates the selected actual listener failure.
    pub inline fn dispatch(c: *Connection) anyerror!usize {
        return c.inner().dispatch();
    }
    /// Dispatch available events before the caller-supplied absolute deadline.
    // zig-audit: acknowledge anyerror
    // reason: Deadline does not narrow the error set of delivered application listeners.
    pub inline fn dispatchUntil(c: *Connection, deadline: u64) anyerror!usize {
        return c.inner().dispatchUntil(deadline);
    }
    /// Wait within one bounded deadline for the exact display sync callback.
    // zig-audit: acknowledge anyerror
    // reason: Roundtrip may deliver unrelated typed listeners before its exact callback completes.
    pub inline fn roundtrip(c: *Connection) anyerror!void {
        return c.inner().roundtrip();
    }

    // Exact wire/allocator oracle access, compiled only when used in tests.
    /// Borrow the underlying session only in test builds for exact ownership witnesses.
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
    // zig-audit: acknowledge anyerror
    // reason: Keep the first exact failure from the caller or transport, even when its error set is not known to this module.
    failure: ?anyerror = null,
    dispatching: bool = false,

    /// What a listener looks like once its types have been erased. `setListener`
    /// makes one of these from a typed handler.
    // zig-audit: acknowledge anyerror
    // reason: The concrete generated-handler error set is caller-defined and must be preserved.
    // zig-audit: acknowledge anyopaque
    // reason: Transport stores an erased caller context paired with its typed trampoline.
    pub const Listener = fn (data: ?*anyopaque, connection: *Connection, msg: protocol.Message) anyerror!void;

    /// Admission errors shared by the public connection owner.
    pub const ConnectError = protocol.Session.InitError || socket.Error || OwnerError || error{
        NoRuntimeDir,
        InvalidWaylandSocket,
    };

    /// Transport and bounded session-storage errors shared by the public borrow.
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
        // zig-audit: acknowledge ptr_cast
        // reason: The allocated State is lent only as an opaque Connection; no layout is exposed to the borrower.
        return @ptrCast(c);
    }

    /// Closes the socket and every file descriptor received and not handed out.
    /// Nothing is flushed: call `flush` first if it matters.
    fn deinit(c: *State) void {
        // No allocation or fallible transfer during teardown.
        // zig-audit: acknowledge discard
        // reason: On teardown each unread descriptor remains session-owned; retire it exactly once with no retry.
        for (c.session.unreadFds()) |fd| _ = linux.close(fd);
        c.closeDiscarded();
        c.session.deinit();
        // zig-audit: acknowledge discard
        // reason: The stable owner already unlinked this exact socket claim; teardown cannot transfer or retry it.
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
    // zig-audit: acknowledge anytype
    // reason: Generated object type supplies its exact interface and Event decoder.
    // zig-audit: acknowledge anytype
    // reason: Concrete context type determines the paired erasure and reconstruction.
    // zig-audit: acknowledge anytype
    // reason: Comptime handler type binds the object, decoded event and context without an untyped public callback.
    fn setListener(c: *State, object: anytype, context: anytype, comptime handler: anytype) error{InvalidObject}!void {
        const T = @TypeOf(object);
        const Ctx = @TypeOf(context);
        const Trampoline = struct {
            // zig-audit: acknowledge anyerror
            // reason: Conversion failure or the concrete handler error escapes unchanged.
            // zig-audit: acknowledge anyopaque
            // reason: The trampoline receives the exact erased context installed alongside its own function pointer.
            fn call(data: ?*anyopaque, connection: *Connection, msg: protocol.Message) anyerror!void {
                const ctx: Ctx = fromOpaque(Ctx, data);
                const event = T.Event.decode(msg) catch |err| {
                    // A failed conversion never transferred ownership to the handler.
                    discard(msg);
                    return err;
                };
                const result = handler(ctx, connection, T{ .id = msg.object, .stamp = msg.stamp }, event);
                if (@typeInfo(@TypeOf(result)) == .error_union) try result;
            }
        };
        const f: *const Listener = &Trampoline.call;
        // zig-audit: acknowledge ptr_cast
        // reason: Stores the erased function pointer only after checking the exact generated object interface.
        try c.session.setUserData(protocol.handle(object), &T.interface, toOpaque(context), @ptrCast(f));
    }

    /// Stops calling whatever listener `object` has. Its events are still
    /// decoded, and any file descriptors in them closed.
    // zig-audit: acknowledge anytype
    // reason: Use the generated object interface with its exact handle to remove only that listener.
    fn clearListener(c: *State, object: anytype) error{InvalidObject}!void {
        try c.session.setUserData(protocol.handle(object), &@TypeOf(object).interface, null, null);
    }

    // zig-audit: acknowledge anyopaque
    // reason: Store the caller context with its type-specific trampoline without owning the pointee.
    // zig-audit: acknowledge anytype
    // reason: Accepts a typed pointer, optional pointer or void; other context types are rejected at compile time.
    fn toOpaque(context: anytype) ?*anyopaque {
        const Ctx = @TypeOf(context);
        return switch (@typeInfo(Ctx)) {
            .void => null,
            // zig-audit: acknowledge const_cast
            // reason: The paired reconstruction restores the original pointer type and constness; this storage never mutates the pointee.
            // zig-audit: acknowledge ptr_cast
            // reason: Erase the concrete pointer only for the paired listener storage slot.
            .pointer => @ptrCast(@constCast(context)),
            // zig-audit: acknowledge const_cast
            // reason: As with the nonoptional pointer, only the matching listener reconstructs the original constness.
            // zig-audit: acknowledge ptr_cast
            // reason: Optional context retains either the exact erased pointer or null.
            .optional => if (context) |p| @ptrCast(@constCast(p)) else null,
            else => @compileError("a listener's context is a pointer or {}, not " ++ @typeName(Ctx)),
        };
    }

    // zig-audit: acknowledge anyopaque
    // reason: This inverse is used only by the trampoline paired with the original typed context.
    fn fromOpaque(comptime Ctx: type, data: ?*anyopaque) Ctx {
        return switch (@typeInfo(Ctx)) {
            .void => {},
            // zig-audit: acknowledge align_cast
            // reason: The nonoptional caller pointer retains its original concrete alignment across erasure.
            // zig-audit: acknowledge ptr_cast
            // reason: The paired typed trampoline restores precisely the original nonoptional pointer type.
            .pointer => @ptrCast(@alignCast(data.?)),
            // zig-audit: acknowledge align_cast
            // reason: An optional nonnull context retains the alignment of the original pointer.
            // zig-audit: acknowledge ptr_cast
            // reason: Restore the optional caller pointer using the same captured Ctx; null stays null.
            .optional => if (data) |p| @ptrCast(@alignCast(p)) else null,
            // zig-audit: acknowledge unreachable
            // reason: toOpaque rejects unsupported context types at compile time before this paired trampoline can be installed.
            else => unreachable,
        };
    }

    // -- sending -----------------------------------------------------------------

    /// One nonblocking syscall's progress. A positive transfer retires exactly
    /// the byte prefix and all SCM_RIGHTS delivered by that syscall.
    const Progress = socket.Progress;

    fn healthy(c: *const State) IoError!void {
        if (c.failure != null or c.session.failure != null) return error.ConnectionFailed;
    }

    // zig-audit: acknowledge anyerror
    // reason: Preserves the exact first caller, decoder, listener or I/O error as the connection becomes unusable.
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
        const result = socket.send(c.claim.fd, batch.bytes, batch.fds) catch |err| {
            c.poison(err);
            return err;
        };
        if (result == .transferred) c.session.consumed(result.transferred.bytes, result.transferred.fds);
        return result;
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
        var control: [socket.cmsgSpace(protocol.wire.max_fds_out)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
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
            // zig-audit: acknowledge ptr_cast
            // reason: Read the Linux ancillary ABI record from the populated control buffer after the complete header extent check.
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
                            // zig-audit: acknowledge discard
                            // reason: Descriptor admission failed; this received descriptor never became session-owned and must be retired once.
                            _ = linux.close(fd);
                        };
                        if (failed == null) accepted_fds += 1;
                        // zig-audit: acknowledge discard
                        // reason: A prior admission failure leaves each subsequent received descriptor unowned; close it once instead of publishing it.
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

    /// Dispatches already received events, optionally restricted to selected
    /// occurrences, within the same borrow and failure boundary.
    // zig-audit: acknowledge anyerror
    // reason: One shared dispatch borrow propagates the exact typed listener and decoded event failures to its owner.
    fn dispatchPending(c: *State, objects: ?[]const protocol.Handle) anyerror!usize {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        c.dispatching = true;
        defer c.dispatching = false;
        return c.dispatchEvents(objects) catch |err| {
            c.poison(err);
            return err;
        };
    }

    fn discard(msg: protocol.Message) void {
        for (msg.args) |arg| switch (arg) {
            // zig-audit: acknowledge discard
            // reason: This decoded message has no receiving listener or its conversion failed; every transferred descriptor retires here.
            .fd => |fd| _ = linux.close(fd),
            else => {},
        };
    }

    // zig-audit: acknowledge anyerror
    // reason: The underlying typed listener may fail with an application-defined error.
    fn deliver(c: *State, msg: protocol.Message) anyerror!void {
        if (msg.user_fn) |f| {
            // zig-audit: acknowledge align_cast
            // reason: Listener storage contains the exact function pointer installed for this occurrence.
            // zig-audit: acknowledge ptr_cast
            // reason: Recover the erased callback signature used by setListener, not an arbitrary wire-supplied function.
            const listener: *const Listener = @ptrCast(@alignCast(f));
            try listener(msg.user_data, c.borrow(), msg);
        } else discard(msg);
    }

    // zig-audit: acknowledge anyerror
    // reason: Deferred and newly decoded events share the same application callback error channel.
    fn dispatchEvents(c: *State, objects: ?[]const protocol.Handle) anyerror!usize {
        var count: usize = 0;
        while (c.session.takeDeferred(objects)) |event| {
            defer event.deinit(&c.session, true);
            try c.deliver(event.message);
            count += 1;
            try c.healthy();
        }
        while (true) {
            const next = c.session.nextEvent();
            c.closeDiscarded();
            const msg = try next orelse return count;
            if (msg.selected(objects)) {
                try c.deliver(msg);
                count += 1;
            } else c.session.deferEvent(msg) catch |err| {
                discard(msg);
                return err;
            };
            try c.healthy();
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
    // zig-audit: acknowledge anyerror
    // reason: This bounded readiness turn can fail in actual typed listener dispatch as well as transport operations.
    fn advance(c: *State, revents: i16) anyerror!Turn {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        if (revents & linux.POLL.NVAL != 0) {
            c.poison(error.ConnectionClosed);
            return error.ConnectionClosed;
        }
        var turn: Turn = .{ .events = try c.dispatchPending(null) };
        if (revents & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP) != 0) {
            turn.received = try c.readSome();
            if (turn.received == .transferred) turn.events += try c.dispatchPending(null);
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
                    // zig-audit: acknowledge discard
                    // reason: A successful wait only permits retry; exact readiness is consumed by the next nonblocking send attempt.
                    _ = c.waitReady(linux.POLL.OUT, deadline) catch |err| {
                        c.poison(err);
                        return err;
                    };
                },
                .interrupted, .transferred => {},
                // zig-audit: acknowledge unreachable
                // reason: flushSome can report idle only for an empty queue, but the outer loop checks queued bytes and no dispatch intervenes.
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
                    // zig-audit: acknowledge discard
                    // reason: A successful wait only permits retry; the receive result remains authoritative.
                    _ = c.waitReady(linux.POLL.IN, deadline) catch |err| {
                        c.poison(err);
                        return err;
                    };
                },
                .interrupted => {},
                // zig-audit: acknowledge unreachable
                // reason: readSome only delegates to receive, whose outcomes are interrupted, blocked, transferred, or error.
                .idle => unreachable,
            }
        }
    }

    // zig-audit: acknowledge anyerror
    // reason: The compatibility driver shares the underlying arbitrary listener error contract.
    fn dispatch(c: *State) anyerror!usize {
        if (c.dispatching) return error.Reentrant;
        return c.dispatchUntil(try nowNs() + diagnostic_timeout_ns);
    }

    // zig-audit: acknowledge anyerror
    // reason: Both existing pending events and subsequent receives may invoke concrete fallible listeners.
    fn dispatchUntil(c: *State, deadline: u64) anyerror!usize {
        try c.healthy();
        if (c.dispatching) return error.Reentrant;
        while (true) {
            if (try nowNs() >= deadline) {
                c.poison(error.Timeout);
                return error.Timeout;
            }
            // zig-audit: acknowledge discard
            // reason: This turn only needs send errors; subsequent readiness derives from the actual remaining queue state.
            _ = try c.flushSome();
            const already = try c.dispatchPending(null);
            if (already > 0) return already;
            // Wait directly instead of speculatively reading an empty socket.
            // Readiness is advisory; readSome and flushSome remain nonblocking.
            const interest = try c.pollInterest();
            const ready = c.waitReady(interest.events, deadline) catch |err| {
                c.poison(err);
                return err;
            };
            if (ready & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP) != 0) {
                if (try c.readSome() == .transferred) return c.dispatchPending(null);
            }
            // The next bounded turn retries the queued write, if any.
        }
    }

    /// Blocks until the compositor has handled every request sent so far, and
    /// every event it sent in reply has been dispatched.
    // zig-audit: acknowledge anyerror
    // reason: Sync waits may deliver any other pending typed listener before the exact done marker.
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
        // zig-audit: acknowledge catch_unreachable
        // reason: The preceding request admitted this exact callback and no dispatch occurred before setUserData.
        // zig-audit: acknowledge ptr_cast
        // reason: Store the known Listener callback with the exact stack bool in the freshly admitted callback occurrence.
        c.session.setUserData(callback, &protocol.core.callback, &done, @ptrCast(f)) catch unreachable;
        // Should dispatching fail first, the callback outlives this frame, and
        // must not be left pointing into it.
        // zig-audit: acknowledge empty_catch
        // reason: InvalidObject means the exact callback is already absent; its stack borrow cannot survive this frame.
        errdefer c.session.setUserData(callback, &protocol.core.callback, null, null) catch {};
        const deadline = try nowNs() + diagnostic_timeout_ns;
        // zig-audit: acknowledge discard
        // reason: Only the exact display callback changes done; unrelated event counts are immaterial.
        while (!done) _ = try c.dispatchUntil(deadline);
    }

    // zig-audit: acknowledge anyerror
    // reason: The erased Listener ABI is shared with fallible typed callbacks even though this callback cannot fail.
    // zig-audit: acknowledge anyopaque
    // reason: The exact bool address is installed by roundtrip for this one callback.
    fn roundtripDone(data: ?*anyopaque, _: *Connection, _: protocol.Message) anyerror!void {
        // zig-audit: acknowledge ptr_cast
        // reason: The listener context belongs to roundtrip’s exact stack bool, whose lifetime is fenced by listener cleanup.
        const done: *bool = @ptrCast(data.?);
        done.* = true;
    }

    fn closeDiscarded(c: *State) void {
        // zig-audit: acknowledge discard
        // reason: Discarded descriptors have been removed from decoded messages; close each once before clearing the session list.
        for (c.session.discardedFds()) |fd| _ = linux.close(fd);
        c.session.clearDiscardedFds();
    }
};
