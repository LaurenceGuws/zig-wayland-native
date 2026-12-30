// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The client's half of a Wayland conversation, with the conversation itself
//! left to somebody else.
//!
//! A `Session` turns requests into bytes and file descriptors waiting to be
//! sent, and bytes and file descriptors that have arrived into events. It
//! knows which object each id names, when an id may be reused, and what the
//! compositor meant by a protocol error. It never touches a socket, a clock or
//! the environment -- it cannot even close a file descriptor -- so the whole of
//! the protocol can be driven from a test with nothing but byte slices, and
//! the `client` module is left with only the I/O.
//!
//! Sending:
//!
//! 1. Requests queue up through `request` (the generated bindings call it).
//! 2. `pending` says what to send: bytes, and the file descriptors that must
//!    travel with the first of those bytes.
//! 3. `consumed` retires however much of that actually went.
//!
//! Receiving:
//!
//! 1. `readable` hands out space to receive bytes into, and `received` says
//!    how much arrived; `feed` does both from a slice. File descriptors that
//!    arrived alongside go in through `receivedFd`.
//! 2. `nextEvent` returns the next event addressed to a live object, or null
//!    when it needs more input.
//! 3. File descriptors that belonged to events nobody will see -- sent to an
//!    object already destroyed -- accumulate in `discardedFds`, for the caller
//!    to close.
//!
//! Outgoing descriptors are owned by the live queue after admission.
//! Socketless tests may use synthetic numbers; received event descriptors
//! belong to whoever receives the event.

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");
// zig-audit: acknowledge vague_name
// reason: Core is Wayland core protocol bootstrap metadata, not an unspecified implementation layer.
const core = @import("core.zig");
const Interface = @import("Interface.zig");
const ObjectMap = @import("ObjectMap.zig");
const Arg = wire.Arg;
const Fd = wire.Fd;
const ObjectId = wire.ObjectId;

const Session = @This();
const bounded = @import("bounded.zig");
const Handle = @import("Handle.zig");
const send_fd = @import("send_fd.zig");
const request_admission = @import("request.zig");

// One atomic reservation per connection, not per protocol object.
// Checked saturation prevents even theoretical wraparound ABA.
var last_owner: u32 = 0;
fn allocateOwner(counter: *u32) error{IdentityExhausted}!u32 {
    var old = @atomicLoad(u32, counter, .monotonic);
    while (true) {
        if (old == std.math.maxInt(u32)) return error.IdentityExhausted;
        const next = old + 1;
        old = @cmpxchgWeak(u32, counter, old, next, .monotonic, .monotonic) orelse return next;
    }
}

/// Reserve a never-reused process-local owner prefix for occurrence stamps.
pub fn allocateOwnerPrefix() error{IdentityExhausted}!u64 {
    return @as(u64, try allocateOwner(&last_owner)) << 32;
}

/// Diagnostic admission defaults, not fixed product requirements.
pub const Limits = struct {
    incoming_bytes: usize = 64 * 1024,
    outgoing_bytes: usize = 64 * 1024,
    incoming_fds: usize = 256,
    outgoing_fds: usize = 256,
    client_slots: usize = 4096,
    server_slots: usize = 1024,
};

/// Session limit validation, owner identity or bootstrap allocation failure.
pub const InitError = bounded.Error || error{ InvalidLimits, IdentityExhausted };

gpa: Allocator,
owner_prefix: u64,
serial: u32 = 0,
limits: Limits = .{},
objects: ObjectMap = .{},
// Explicitly admitted retirement policies for client parents which can
// create independently owned server children in already in-flight events.
// No per-object metadata cost; storage is bounded by client_slots and
// needed only when a caller actually retires such a parent.
late_children: std.ArrayList(LateChild) = .empty,

/// Received bytes. Everything before `in_head` has been decoded.
in: std.ArrayList(u8) = .empty,
in_head: usize = 0,
/// Received file descriptors, in the order they arrived. Everything before
/// `in_fds_head` has been handed out.
in_fds: std.ArrayList(Fd) = .empty,
in_fds_head: usize = 0,

/// Encoded requests waiting to be sent.
out: std.ArrayList(u8) = .empty,
out_head: usize = 0,
/// Owned outgoing descriptors for live connections; synthetic numbers only
/// in socketless fixtures. The byte and descriptor heads retire separately.
out_fds: std.ArrayList(Fd) = .empty,
out_fds_head: usize = 0,
fd_ops: ?send_fd.Ops = null,
/// One per queued message that carries file descriptors: the offset in `out`
/// just past it, and how many of `out_fds` have been queued up to and
/// including it. `pending` needs these to split a batch at a message boundary
/// when more descriptors are queued than one `sendmsg` may carry.
out_marks: std.ArrayList(Mark) = .empty,
out_marks_head: usize = 0,

discarded_fds: std.ArrayList(Fd) = .empty,

// Only selective client dispatch admits retained events. Copies and their
// descriptors are bounded by the connection's existing incoming budgets.
deferred: std.ArrayList(DeferredEvent) = .empty,
deferred_bytes: usize = 0,
deferred_fds: usize = 0,

/// Where the arguments of the event most recently returned by `nextEvent`
/// live.
args: [wire.max_args]Arg = undefined,
arg_stamps: [wire.max_args]u64 = undefined,

/// Set once the session has failed. Every later `nextEvent` returns it.
failure: ?EventError = null,
/// What the compositor said, if the failure was a `wl_display.error`.
protocol_error: ?ProtocolError = null,
error_message: std.ArrayList(u8) = .empty,

const Mark = struct { end: usize, fds: usize };
const LateChild = struct { parent: Handle, event: u16, destroy: u16 };

/// An event, decoded as far as the wire format goes. The generated
/// `Event.decode` of the object's interface turns it into a typed value.
///
/// `args` lives in the session and strings and arrays in it borrow from the
/// input buffer. All of it is valid until the next call to `nextEvent`,
/// `readable` or `feed`.
pub const Message = struct {
    object: ObjectId,
    stamp: u64,
    interface: *const Interface,
    opcode: u16,
    args: []const Arg,
    arg_stamps: []const u64,
    /// Whatever was set with `setUserData` on the object, as it was when the
    /// event was decoded.
    // zig-audit: acknowledge anyopaque
    // reason: The decoded event carries the exact consumer context stored with its object listener.
    user_data: ?*anyopaque,
    // zig-audit: acknowledge anyopaque
    // reason: The decoded event carries the consumer callback paired with that context; the protocol never invokes it.
    user_fn: ?*const anyopaque,

    /// Compare the decoded event interface against the requested interface identity.
    pub fn matches(msg: Message, expected: *const Interface) bool {
        return interfaceMatches(msg.interface, expected);
    }

    /// Compare occurrences, never a numeric id alone.
    pub fn selected(msg: Message, handles: ?[]const Handle) bool {
        const wanted = handles orelse return true;
        for (wanted) |handle| if (msg.object == handle.id and msg.stamp == handle.stamp) return true;
        return false;
    }

    /// Borrow the signature of this already validated decoded event.
    pub fn signature(msg: Message) Interface.Signature {
        return msg.interface.events[msg.opcode];
    }
};

/// A retained decoded event. It owns argument storage and received FDs
/// until selected for delivery or cancelled by exact local retirement.
pub const DeferredEvent = struct {
    message: Message,
    args: []Arg,
    stamps: []u64,
    storage: []u8,
    charge: usize,
    fds: usize,

    /// Retire retained event storage and close undelivered owned descriptors.
    pub fn deinit(retained: DeferredEvent, s: *Session, delivered: bool) void {
        if (!delivered) if (s.fd_ops) |ops| {
            for (retained.args) |arg| if (arg == .fd) ops.close(arg.fd);
        };
        s.gpa.free(retained.args);
        s.gpa.free(retained.stamps);
        s.gpa.free(retained.storage);
    }
};

/// Retain an event before another decoding or read invalidates its borrow.
/// On refusal, its descriptor ownership remains with the original caller.
pub fn deferEvent(s: *Session, msg: Message) bounded.Error!void {
    var storage_size: usize = 0;
    var fds: usize = 0;
    for (msg.args) |arg| switch (arg) {
        .array => |bytes| storage_size += bytes.len,
        .string => |str| if (str) |value| {
            storage_size += value.len + 1;
        },
        .fd => fds += 1,
        else => {},
    };
    const charge = @sizeOf(DeferredEvent) + msg.args.len * (@sizeOf(Arg) + @sizeOf(u64)) + storage_size;
    if (charge > s.limits.incoming_bytes - s.deferred_bytes or
        fds > s.limits.incoming_fds - s.deferred_fds) return error.CapacityExceeded;
    try bounded.reserve(&s.deferred, s.gpa, 1, s.limits.incoming_bytes / @sizeOf(DeferredEvent));
    const args = try s.gpa.dupe(Arg, msg.args);
    errdefer s.gpa.free(args);
    const stamps = try s.gpa.dupe(u64, msg.arg_stamps);
    errdefer s.gpa.free(stamps);
    const storage = try s.gpa.alloc(u8, storage_size);
    var at: usize = 0;
    for (args) |*arg| switch (arg.*) {
        .array => |bytes| {
            @memcpy(storage[at..][0..bytes.len], bytes);
            arg.* = .{ .array = storage[at..][0..bytes.len] };
            at += bytes.len;
        },
        .string => |str| if (str) |value| {
            const end = at + value.len;
            @memcpy(storage[at..end], value);
            storage[end] = 0;
            arg.* = .{ .string = storage[at..end :0] };
            at = end + 1;
        },
        else => {},
    };
    var retained = msg;
    retained.args = args;
    retained.arg_stamps = stamps;
    s.deferred.appendAssumeCapacity(.{ .message = retained, .args = args, .stamps = stamps, .storage = storage, .charge = charge, .fds = fds });
    s.deferred_bytes += charge;
    s.deferred_fds += fds;
}

fn removeDeferred(s: *Session, index: usize) DeferredEvent {
    const retained = s.deferred.orderedRemove(index);
    s.deferred_bytes -= retained.charge;
    s.deferred_fds -= retained.fds;
    return retained;
}

/// Pop the oldest retained event for an exact occurrence, or all in order
/// when handles is null. The caller delivers or drops the returned ownership.
pub fn takeDeferred(s: *Session, handles: ?[]const Handle) ?DeferredEvent {
    for (s.deferred.items, 0..) |retained, i| {
        if (retained.message.selected(handles)) return s.removeDeferred(i);
    }
    return null;
}

// A deferred server-created object's first events can precede the
// application installing its listener when its introducing event is delivered.
// zig-audit: acknowledge anyopaque
// reason: The consumer installs its own typed context on matching deferred occurrences.
// zig-audit: acknowledge anyopaque
// reason: The paired consumer callback is retained unchanged; this protocol owner does not dispatch it.
fn bindDeferred(s: *Session, handle: Handle, expected: *const Interface, data: ?*anyopaque, func: ?*const anyopaque) bool {
    var bound = false;
    for (s.deferred.items) |*retained| {
        if (retained.message.object != handle.id or retained.message.stamp != handle.stamp or
            retained.message.user_fn != null or !retained.message.matches(expected)) continue;
        retained.message.user_data = data;
        retained.message.user_fn = func;
        bound = true;
    }
    return bound;
}

/// Local listener retirement must cancel already decoded callback contexts.
/// A deferred independent server child cannot silently lose its owner; fail
/// the connection rather than allow an unowned live object to escape.
fn cancelDeferred(s: *Session, handle: Handle, expected: ?*const Interface) bool {
    var cancelled = false;
    var i: usize = 0;
    while (i < s.deferred.items.len) {
        const msg = s.deferred.items[i].message;
        if (msg.object != handle.id or msg.stamp != handle.stamp or (if (expected) |iface| !msg.matches(iface) else false)) {
            i += 1;
            continue;
        }
        const retained = s.removeDeferred(i);
        for (retained.args) |arg| if (arg == .new_id) {
            s.failure = error.LateChildRetirement;
        };
        retained.deinit(s, false);
        cancelled = true;
    }
    return cancelled;
}

/// What the compositor said when it sent `wl_display.error`.
pub const ProtocolError = struct {
    object: ObjectId,
    /// The interface of `object`, if this side still knew it.
    interface: ?*const Interface,
    /// An error code from the enum of `interface`, or one of `wl_display`'s
    /// own.
    code: u32,
    /// Human-readable, and meant for a log rather than for a program.
    message: []const u8,

    /// Write the exact protocol failure diagnostic for logs.
    pub fn format(e: ProtocolError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const name = if (e.interface) |i| i.name else "unknown";
        try w.print("{s}#{f}: error {d}: {s}", .{ name, e.object, e.code, e.message });
    }
};

/// Checked request admission and queue preparation failures.
pub const RequestError = request_admission.Error;

/// Terminal session event decoding, occurrence admission and transport failures.
pub const EventError = bounded.Error || wire.DecodeError || error{
    TransportFailed,
    IdentityExhausted,
    /// The compositor sent `wl_display.error`; `protocol_error` says what it
    /// was. The compositor disconnects after sending it.
    ProtocolError,
    /// An event with an opcode the object's interface does not have.
    InvalidOpcode,
    /// An event created an object with an id that is not the server's to use,
    /// or is already in use.
    InvalidNewId,
    LateChildRetirement,
};

/// Create a socket-independent session with default bounded storage limits.
pub fn init(gpa: Allocator) InitError!Session {
    return initWithLimits(gpa, .{});
}

/// Validate limits and admit the initial display occurrence with a fresh owner prefix.
pub fn initWithLimits(gpa: Allocator, limits: Limits) InitError!Session {
    if (limits.incoming_bytes < wire.header_size or limits.outgoing_bytes < wire.header_size or
        limits.client_slots < 2 or limits.client_slots > @as(usize, ObjectMap.client_max) + 1 or
        limits.server_slots > @as(usize, std.math.maxInt(u32) - ObjectId.server_start) + 1)
        return error.InvalidLimits;
    var s: Session = .{ .gpa = gpa, .owner_prefix = try allocateOwnerPrefix(), .limits = limits, .objects = .{
        .client_limit = limits.client_slots,
        .server_limit = limits.server_slots,
    } };
    const stamp = try s.nextStamp();
    try s.objects.insertClient(gpa, .display, .{ .interface = &core.display, .info = .{ .version = 1 }, .serial = @truncate(stamp) });
    return s;
}

/// Frees everything the session holds. It cannot close the file descriptors
/// that arrived and were never handed out, so a caller that owns a socket
/// must close `unreadFds` and `discardedFds` first.
pub fn deinit(s: *Session) void {
    const gpa = s.gpa;
    for (s.deferred.items) |retained| retained.deinit(s, false);
    s.deferred.deinit(gpa);
    s.objects.deinit(gpa);
    s.late_children.deinit(gpa);
    s.in.deinit(gpa);
    s.in_fds.deinit(gpa);
    s.out.deinit(gpa);
    if (s.fd_ops) |ops| for (s.out_fds.items[s.out_fds_head..]) |fd| ops.close(fd);
    s.out_fds.deinit(gpa);
    s.out_marks.deinit(gpa);
    s.discarded_fds.deinit(gpa);
    s.error_message.deinit(gpa);
    s.* = undefined;
}

/// A request-only borrow. Generated protocol methods cannot change socket
/// ownership, feed/consume input, retire queued FDs, or destroy the session.
/// The connection owner must remain alive for the lifetime of the borrow.
// zig-audit: acknowledge opaque_type
// reason: Generated bindings need request authority only; an opaque borrow prevents session storage or transport lifecycle access.
pub const Requests = opaque {
    inline fn inner(r: *Requests) *Session {
        // zig-audit: acknowledge align_cast
        // reason: Only Session.requests lends this borrow from the naturally aligned session address.
        // zig-audit: acknowledge ptr_cast
        // reason: Recover the original session inside the request-only wrapper, not a wire-supplied pointer.
        return @ptrCast(@alignCast(r));
    }

    /// Borrow the initial display handle tied to this exact session.
    pub inline fn display(r: *Requests) Handle {
        return r.inner().display();
    }
    /// Reserve an unannounced occurrence for a typed outgoing constructor.
    pub inline fn reserve(r: *Requests, iface: *const Interface, version: u32) RequestError!Handle {
        return r.inner().reserve(iface, version);
    }
    /// Reserve a child using the exact parent and negotiated interface version.
    pub inline fn reserveChild(r: *Requests, parent: Handle, iface: *const Interface) RequestError!Handle {
        return r.inner().reserveChild(parent, iface);
    }
    /// Release only this exact still-unannounced client reservation.
    pub inline fn abortReservation(r: *Requests, object: Handle) void {
        r.inner().abortReservation(object);
    }
    /// Validate and queue a typed request on exact stamped objects.
    pub inline fn requestKnown(r: *Requests, object: Handle, comptime iface: *const Interface, comptime opcode: u16, args: []const RequestArg) RequestError!void {
        return r.inner().requestKnown(object, iface, opcode, args);
    }
    /// Observe a live exact object’s negotiated version, or null.
    pub inline fn versionOf(r: *Requests, object: Handle) ?u32 {
        return r.inner().versionOf(object);
    }
    /// Observe a live exact object’s interface, or null.
    pub inline fn interfaceOf(r: *Requests, object: Handle) ?*const Interface {
        return r.inner().interfaceOf(object);
    }
};

/// Lend request-only authority while this session remains alive at its original address.
pub inline fn requests(s: *Session) *Requests {
    // zig-audit: acknowledge ptr_cast
    // reason: Lend the original session address as an opaque request-only pointer without exposing its storage.
    return @ptrCast(s);
}

// -- objects -----------------------------------------------------------------

fn nextStamp(s: *Session) error{IdentityExhausted}!u64 {
    if (s.serial == std.math.maxInt(u32)) return error.IdentityExhausted;
    s.serial += 1;
    return s.owner_prefix | s.serial;
}

/// The only bootstrap handle. Copies remain tied to this connection.
pub fn display(s: *const Session) Handle {
    return .{ .id = .display, .stamp = s.stampFor(s.objects.getLive(.display).?) };
}

inline fn stampFor(s: *const Session, entry: *const ObjectMap.Entry) u64 {
    return s.owner_prefix | entry.serial;
}

const interfaceMatches = request_admission.interfaceMatches;

fn lookup(s: *const Session, object: Handle, expected: ?*const Interface) error{InvalidObject}!*ObjectMap.Entry {
    const entry = s.objects.getLive(object.id) orelse return error.InvalidObject;
    if (s.stampFor(entry) != object.stamp) return error.InvalidObject;
    if (expected) |iface| if (!interfaceMatches(entry.interface, iface)) return error.InvalidObject;
    return entry;
}

/// Reserve an unannounced occurrence. No peer may address it yet.
pub fn reserve(s: *Session, iface: *const Interface, version: u32) RequestError!Handle {
    if (s.failure != null) return error.SessionFailed;
    if (version == 0 or version > iface.version or version > std.math.maxInt(u30)) return error.UnsupportedVersion;
    const stamp = try s.nextStamp();
    const id = try s.objects.allocate(s.gpa, .{ .interface = iface, .info = .{ .version = @intCast(version), .state = .reserved }, .serial = @truncate(stamp) });
    return .{ .id = id, .stamp = stamp };
}

/// Reserve a child using the exact live parent’s negotiated version.
pub fn reserveChild(s: *Session, parent: Handle, iface: *const Interface) RequestError!Handle {
    const entry = try s.lookup(parent, null);
    return s.reserve(iface, @min(entry.info.version, iface.version));
}

/// Retire only this exact unannounced reservation. Cannot free live,
/// announced, zombie, reused or foreign IDs.
pub fn abortReservation(s: *Session, object: Handle) void {
    const entry = s.objects.get(object.id) orelse return;
    if (entry.info.state != .reserved or s.stampFor(entry) != object.stamp or object.id.isServer()) return;
    s.objects.release(object.id);
}

/// Retire a client-created parent and explicitly dispose of the single
/// independent server child introduced by the selected late event.
/// Only zero-argument destructor requests and a single-new-id event
/// are admitted. No arbitrary callback context survives parent retirement.
/// The policy ends at the exact parent's ordered delete_id.
pub fn retireWithLateChild(s: *Session, parent: Handle, comptime iface: *const Interface, comptime release_opcode: u16, comptime event_opcode: u16, comptime child_destroy_opcode: u16) RequestError!void {
    const release = comptime iface.requests[release_opcode];
    const introduced = comptime iface.events[event_opcode];
    comptime {
        if (!release.destructor or release.args.len != 0 or introduced.destructor or introduced.args.len != 1 or
            introduced.args[0].kind != .new_id or introduced.args[0].interface == null)
            @compileError("late-child retirement requires exact destructor and single-new-id event metadata");
        const destroy = introduced.args[0].interface.?.requests[child_destroy_opcode];
        if (!destroy.destructor or destroy.args.len != 0)
            @compileError("late-child retirement requires an argument-free child destructor");
    }
    if (s.failure != null) return error.SessionFailed;
    if (parent.id.isServer()) return error.InvalidObject;
    const entry = try s.lookup(parent, iface);
    const child_iface = comptime introduced.args[0].interface.?;
    if (entry.info.version < introduced.since or
        @min(entry.info.version, child_iface.version) < child_iface.requests[child_destroy_opcode].since)
        return error.UnsupportedVersion;
    try bounded.reserve(&s.late_children, s.gpa, 1, s.limits.client_slots);
    // No fallible operation after the parent destructor is queued.
    try s.requestKnown(parent, iface, release_opcode, &.{});
    s.late_children.appendAssumeCapacity(.{ .parent = parent, .event = event_opcode, .destroy = child_destroy_opcode });
}

/// A callback has no wire destructor request. Locally abandoning it
/// removes handler authority but keeps its event signature until the
/// server's delete_id (which need not be preceded by done).
pub fn retireCallback(s: *Session, object: Handle) error{InvalidObject}!void {
    if (s.failure != null) return error.InvalidObject;
    if (s.lookup(object, &core.callback)) |_| {
        // zig-audit: acknowledge discard
        // reason: The live callback has already been resolved exactly; local listener retirement is required whether or not retained events exist.
        _ = s.cancelDeferred(object, &core.callback);
        s.objects.destroy(object.id);
    } else |_| {
        if (!s.cancelDeferred(object, &core.callback)) return error.InvalidObject;
    }
}

/// Observe the negotiated version of the exact live occurrence.
pub fn versionOf(s: *const Session, object: Handle) ?u32 {
    const entry = s.lookup(object, null) catch return null;
    return entry.info.version;
}

/// Observe the interface of the exact live occurrence.
pub fn interfaceOf(s: *const Session, object: Handle) ?*const Interface {
    const entry = s.lookup(object, null) catch return null;
    return entry.interface;
}

/// Bind or retire consumer listener data for the exact object occurrence and interface.
// zig-audit: acknowledge anyopaque
// reason: The consumer owns the callback context; this owner keeps it only for an exact stamped object.
// zig-audit: acknowledge anyopaque
// reason: The consumer supplies the matching erased callback, retained without dispatch by this socket-independent owner.
pub fn setUserData(s: *Session, object: Handle, expected: *const Interface, data: ?*anyopaque, func: ?*const anyopaque) error{InvalidObject}!void {
    if (s.failure != null) return error.InvalidObject;
    const entry = s.lookup(object, expected) catch |err| {
        if (data == null and func == null and s.cancelDeferred(object, expected)) return;
        // A server-created occurrence can have queued its terminal event
        // before the deferred introduction is delivered to its owner.
        if (func != null and s.bindDeferred(object, expected, data, func)) return;
        return err;
    };
    if (func == null or entry.user_fn != null) {
        // zig-audit: acknowledge discard
        // reason: The live exact object is already admitted; replacing or removing its listener invalidates any queued occurrences regardless of count.
        _ = s.cancelDeferred(object, expected);
    } else {
        // zig-audit: acknowledge discard
        // reason: The exact live object may have no retained events yet; binding its listener is still valid.
        _ = s.bindDeferred(object, expected, data, func);
    }
    entry.user_data = data;
    entry.user_fn = func;
}

/// Arguments at the checked request boundary. Only the private encoder
/// reduces object references to numeric wire IDs.
pub const RequestArg = request_admission.Arg;

// Numeric-only helpers are deliberately confined to socketless protocol
// fixtures. They do not constitute the generated/runtime object API.
fn newId(s: *Session, iface: *const Interface, version: u32) RequestError!ObjectId {
    const object = try s.reserve(iface, version);
    s.objects.get(object.id).?.info.state = .live;
    return object.id;
}
fn newChild(s: *Session, parent: ObjectId, iface: *const Interface) RequestError!ObjectId {
    const entry = s.objects.getLive(parent) orelse return error.InvalidObject;
    return s.newId(iface, @min(entry.info.version, iface.version));
}
fn forget(s: *Session, id: ObjectId) void {
    s.objects.release(id);
}
fn fixtureVersion(s: *const Session, id: ObjectId) ?u32 {
    return if (s.objects.getLive(id)) |entry| entry.info.version else null;
}
// zig-audit: acknowledge anyopaque
// reason: The private socketless fixture stores its own test context to witness listener retention.
// zig-audit: acknowledge anyopaque
// reason: The paired erased callback is fixture data, never called by the wire session.
fn fixtureUserData(s: *Session, id: ObjectId, data: ?*anyopaque, func: ?*const anyopaque) error{InvalidObject}!void {
    const entry = s.objects.getLive(id) orelse return error.InvalidObject;
    entry.user_data = data;
    entry.user_fn = func;
}

// -- sending -----------------------------------------------------------------

/// Queues request `opcode` on `object`. `args` must match the request's
/// signature, with a bare `new_id` given as the three values it expands to.
/// If the request is a destructor, the object is dead once this returns.
fn request(s: *Session, object: ObjectId, opcode: u16, args: []const Arg) RequestError!void {
    if (s.failure != null) return error.SessionFailed;
    const entry = s.objects.getLive(object) orelse return error.InvalidObject;
    if (opcode >= entry.interface.requests.len) return error.InvalidOpcode;
    const sig = entry.interface.requests[opcode];
    if (entry.info.version < sig.since) return error.UnsupportedVersion;

    try s.queueRequest(object, opcode, sig, args, null);
}

const RequestResolver = struct {
    session: *Session,
    /// Borrow a resolved entry for this checked request transaction.
    pub const Ref = *ObjectMap.Entry;
    /// Native queue publication needs wire values and the admitted child, not a retained reference array.
    pub const needs_refs = false;

    /// Resolve an exact live or reserved stamped occurrence for this checked request.
    pub inline fn resolve(r: RequestResolver, object: Handle, reserved: bool) RequestError!Ref {
        const s = r.session;
        const entry = s.objects.get(object.id) orelse return error.InvalidObject;
        if (entry.info.state != (if (reserved) ObjectMap.Entry.State.reserved else .live) or
            s.stampFor(entry) != object.stamp) return error.InvalidObject;
        return entry;
    }

    /// Borrow interface and negotiated version from the resolved entry.
    pub inline fn metadata(_: RequestResolver, entry: Ref) request_admission.Metadata {
        return .{ .interface = entry.interface, .version = entry.info.version };
    }
};

/// Validate, prepare and publish a typed request before mutating admitted object lifetimes.
pub inline fn requestKnown(s: *Session, object: Handle, comptime iface: *const Interface, comptime opcode: u16, args: []const RequestArg) RequestError!void {
    if (s.failure != null) return error.SessionFailed;
    const sig = comptime iface.requests[opcode];
    var checked: request_admission.Checked(sig, RequestResolver) = undefined;
    try request_admission.check(RequestResolver{ .session = s }, object, iface, opcode, args, &checked);
    try s.publishRequest(object.id, opcode, sig, &checked.wire_args, &checked.sources, checked.size);
    if (checked.child) |reserved| reserved.info.state = .live;
    // wl_fixes.destroy_registry is a core protocol exception: its object
    // argument, not the receiver, is retired by the successful request.
    // The checked admission proved the exact live registry occurrence.
    // Keep the zombie until the ordered wl_display.delete_id; no mutation
    // occurs on queue refusal, and strict live delete_id stays invalid.
    if (comptime std.mem.eql(u8, iface.name, "wl_fixes") and
        std.mem.eql(u8, sig.name, "destroy_registry") and
        sig.args.len == 1 and sig.args[0].kind == .object and
        sig.args[0].interface != null and
        std.mem.eql(u8, sig.args[0].interface.?.name, "wl_registry"))
    {
        const id = checked.wire_args[0].object;
        const entry = s.objects.getLive(id).?;
        // zig-audit: acknowledge discard
        // reason: The queued wl_fixes request retires the exact already-resolved registry; existence of retained events does not alter retirement.
        _ = s.cancelDeferred(.{ .id = id, .stamp = s.stampFor(entry) }, null);
        s.objects.destroy(id);
    }
}

inline fn queueRequest(s: *Session, object: ObjectId, opcode: u16, sig: Interface.Signature, args: []const Arg, sources: ?[]const send_fd.SendFd) RequestError!void {
    const size = try wire.encodedSize(sig.args, args);
    const fd_count = sig.fdCount();
    if (fd_count > wire.max_fds_out) return error.MessageTooLarge;

    return s.publishRequest(object, opcode, sig, args, sources, size);
}

inline fn publishRequest(s: *Session, object: ObjectId, opcode: u16, sig: Interface.Signature, args: []const Arg, sources: ?[]const send_fd.SendFd, size: u16) RequestError!void {
    const fd_count = sig.fdCount();
    try s.reserveRequest(size, fd_count);

    if (fd_count > 0) {
        if (sources) |list| {
            if (list.len != fd_count) return error.InvalidArgument;
            try s.prepareOutgoing(list);
        } else {
            // Private socketless numeric wire fixtures only.
            if (s.fd_ops != null) return error.DescriptorPolicy;
            for (args) |arg| switch (arg) {
                .fd => |fd| s.out_fds.appendAssumeCapacity(fd),
                else => {},
            };
        }
    }
    // No fallible operation after descriptor authority is committed.
    wire.encode(s.out.addManyAsSliceAssumeCapacity(size), object, opcode, args);
    if (fd_count > 0) s.out_marks.appendAssumeCapacity(.{ .end = s.out.items.len, .fds = s.out_fds.items.len });

    if (sig.destructor) {
        const entry = s.objects.getLive(object).?;
        // zig-audit: acknowledge discard
        // reason: The destructor request has been published; cancel retained callbacks for this exact retiring occurrence even if none exist.
        _ = s.cancelDeferred(.{ .id = object, .stamp = s.stampFor(entry) }, null);
        s.objects.destroy(object);
    }
}

/// Internal claim query: includes only descriptors still owned here.
pub fn ownsDescriptor(s: *const Session, fd: Fd) bool {
    if (s.fd_ops == null) return false;
    for (s.deferred.items) |retained| for (retained.args) |arg| {
        if (arg == .fd and arg.fd == fd) return true;
    };
    return std.mem.indexOfScalar(Fd, s.out_fds.items[s.out_fds_head..], fd) != null or
        std.mem.indexOfScalar(Fd, s.unreadFds(), fd) != null or
        std.mem.indexOfScalar(Fd, s.discardedFds(), fd) != null;
}

// zig-audit: acknowledge anyopaque
// reason: Descriptor preparation supplies the exact session context paired with this custody predicate.
fn claimedDescriptor(context: *anyopaque, fd: Fd) bool {
    // zig-audit: acknowledge align_cast
    // reason: The descriptor operation installation supplies the original naturally aligned Session address.
    // zig-audit: acknowledge ptr_cast
    // reason: Only the matching custody callback reconstructs the Session type from that context.
    const s: *Session = @ptrCast(@alignCast(context));
    return s.ownsDescriptor(fd);
}

noinline fn prepareOutgoing(s: *Session, sources: []const send_fd.SendFd) send_fd.Error!void {
    if (s.fd_ops == null) {
        for (sources) |source| if (source != .fixture) return error.DescriptorPolicy;
        for (sources) |source| s.out_fds.appendAssumeCapacity(source.fixture);
        return;
    }
    var ops = s.fd_ops.?;
    if (ops.claimed == null) {
        ops.claim_context = s;
        ops.claimed = claimedDescriptor;
    }
    var prepared: [wire.max_fds_out]Fd = undefined;
    try send_fd.prepare(ops, sources, prepared[0..sources.len]);
    s.out_fds.appendSliceAssumeCapacity(prepared[0..sources.len]);
    send_fd.commitMoves(sources);
}

inline fn reserveRequest(s: *Session, size: usize, fd_count: usize) RequestError!void {
    if (size > s.limits.outgoing_bytes - s.queuedBytes() or
        fd_count > s.limits.outgoing_fds - (s.out_fds.items.len - s.out_fds_head))
        return error.CapacityExceeded;
    if (size <= s.out.capacity - s.out.items.len and
        fd_count <= s.out_fds.capacity - s.out_fds.items.len and
        (fd_count == 0 or s.out_marks.items.len < s.out_marks.capacity))
        return;
    try s.reserveRequestSlow(size, fd_count);
}

noinline fn reserveRequestSlow(s: *Session, size: usize, fd_count: usize) RequestError!void {
    if (s.out_head > 0 and size > s.out.capacity - s.out.items.len) {
        const live = s.queuedBytes();
        std.mem.copyForwards(u8, s.out.items[0..live], s.out.items[s.out_head..]);
        s.out.shrinkRetainingCapacity(live);
        for (s.out_marks.items[s.out_marks_head..]) |*mark| mark.end -= s.out_head;
        s.out_head = 0;
    }
    if (s.out_fds_head > 0 and fd_count > s.out_fds.capacity - s.out_fds.items.len) {
        const live = s.out_fds.items.len - s.out_fds_head;
        std.mem.copyForwards(Fd, s.out_fds.items[0..live], s.out_fds.items[s.out_fds_head..]);
        s.out_fds.shrinkRetainingCapacity(live);
        for (s.out_marks.items[s.out_marks_head..]) |*mark| mark.fds -= s.out_fds_head;
        s.out_fds_head = 0;
    }
    if (fd_count > 0 and s.out_marks_head > 0 and s.out_marks.items.len == s.out_marks.capacity) {
        const live = s.out_marks.items.len - s.out_marks_head;
        std.mem.copyForwards(Mark, s.out_marks.items[0..live], s.out_marks.items[s.out_marks_head..]);
        s.out_marks.shrinkRetainingCapacity(live);
        s.out_marks_head = 0;
    }
    try bounded.reserve(&s.out, s.gpa, size, s.limits.outgoing_bytes);
    try bounded.reserve(&s.out_fds, s.gpa, fd_count, s.limits.outgoing_fds);
    if (fd_count > 0) try bounded.reserve(&s.out_marks, s.gpa, 1, s.limits.outgoing_fds);
}

/// Observe the unsent byte count without retiring any part of the queue.
pub fn queuedBytes(s: *const Session) usize {
    return s.out.items.len - s.out_head;
}

/// Borrowed next send batch; valid until queue mutation or retirement.
pub const Pending = struct {
    bytes: []const u8,
    /// To be sent with the first of `bytes`, as `SCM_RIGHTS` ancillary data.
    fds: []const Fd,
};

/// What to send next. Empty when there is nothing queued.
///
/// When more file descriptors are queued than one `sendmsg` may carry, this
/// is only as many whole messages as fit, and the rest comes on the next call
/// after `consumed`.
pub fn pending(s: *const Session) Pending {
    const live_fds = s.out_fds.items[s.out_fds_head..];
    if (live_fds.len <= wire.max_fds_out)
        return .{ .bytes = s.out.items[s.out_head..], .fds = live_fds };
    var end: usize = 0;
    var fds: usize = 0;
    for (s.out_marks.items[s.out_marks_head..]) |mark| {
        const count = mark.fds - s.out_fds_head;
        if (count > wire.max_fds_out) break;
        end = mark.end;
        fds = count;
    }
    std.debug.assert(end > s.out_head);
    return .{ .bytes = s.out.items[s.out_head..end], .fds = live_fds[0..fds] };
}

/// Retire the exact byte and descriptor prefixes reported by the caller's
/// successful send. SCM_RIGHTS travel with its first positive byte, regardless
/// of a later message boundary. Both counts must be within the borrowed batch.
pub fn consumed(s: *Session, bytes: usize, fds: usize) void {
    std.debug.assert(bytes <= s.queuedBytes() and fds <= s.out_fds.items.len - s.out_fds_head);
    if (s.fd_ops) |ops| {
        for (s.out_fds.items[s.out_fds_head..][0..fds]) |fd| ops.close(fd);
    }
    s.out_head += bytes;
    s.out_fds_head += fds;
    while (s.out_marks_head < s.out_marks.items.len and
        s.out_marks.items[s.out_marks_head].fds <= s.out_fds_head)
        s.out_marks_head += 1;

    if (s.out_marks_head == s.out_marks.items.len) {
        s.out_marks.clearRetainingCapacity();
        s.out_marks_head = 0;
    }
    if (s.out_fds_head == s.out_fds.items.len) {
        std.debug.assert(s.out_marks.items.len == 0);
        s.out_fds.clearRetainingCapacity();
        s.out_fds_head = 0;
    }
    if (s.out_head == s.out.items.len) {
        std.debug.assert(s.out_fds.items.len == 0);
        s.out.clearRetainingCapacity();
        s.out_head = 0;
    }
}

// -- receiving ---------------------------------------------------------------

/// Space for at least `min` more bytes of input, to be followed by
/// `received`. Invalidates every `Message` already returned.
pub fn readable(s: *Session, min: usize) bounded.Error![]u8 {
    if (s.in_head > 0) {
        const rest = s.in.items.len - s.in_head;
        std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[s.in_head..]);
        s.in.shrinkRetainingCapacity(rest);
        s.in_head = 0;
    }
    try bounded.reserve(&s.in, s.gpa, min, s.limits.incoming_bytes);
    return s.in.unusedCapacitySlice();
}

/// Publish exactly the bytes written into the preceding readable borrow;
/// n must not exceed that returned slice capacity.
pub fn received(s: *Session, n: usize) void {
    std.debug.assert(n <= s.in.capacity - s.in.items.len);
    s.in.items.len += n;
}

/// Copies `bytes` in as received input.
pub fn feed(s: *Session, bytes: []const u8) bounded.Error!void {
    const buf = try s.readable(bytes.len);
    @memcpy(buf[0..bytes.len], bytes);
    s.received(bytes.len);
}

/// A file descriptor arrived. The session owns it until it is handed out in
/// an event or put in `discardedFds`.
pub fn receivedFd(s: *Session, fd: Fd) bounded.Error!void {
    const unread = s.in_fds.items.len - s.in_fds_head;
    if (unread >= s.limits.incoming_fds - s.discarded_fds.items.len - s.deferred_fds) return error.CapacityExceeded;
    if (s.in_fds_head > 0 and s.in_fds.items.len == s.in_fds.capacity) {
        std.mem.copyForwards(Fd, s.in_fds.items[0..unread], s.in_fds.items[s.in_fds_head..]);
        s.in_fds.shrinkRetainingCapacity(unread);
        s.in_fds_head = 0;
    }
    try bounded.reserve(&s.in_fds, s.gpa, 1, s.limits.incoming_fds);
    s.in_fds.appendAssumeCapacity(fd);
}

/// File descriptors that arrived for events nobody will see. The caller
/// closes them and then calls `clearDiscardedFds`.
pub fn discardedFds(s: *const Session) []const Fd {
    return s.discarded_fds.items;
}

/// Clear the discarded list only after the caller has retired its exact descriptors.
pub fn clearDiscardedFds(s: *Session) void {
    s.discarded_fds.clearRetainingCapacity();
}

/// Borrows descriptors still owned by this session, including after failure.
pub fn unreadFds(s: *const Session) []const Fd {
    return s.in_fds.items[s.in_fds_head..];
}

/// The next event addressed to a live object, or null if a whole one has not
/// arrived yet.
///
/// `wl_display`'s own events never come out of here: `delete_id` frees the id
/// it names, and `error` fails the session with `error.ProtocolError`. Events
/// addressed to an object this side has already destroyed are skipped, and
/// unknown object events fail closed because their FD count is unknown.
///
/// Once this has returned an error, the session is finished and every later
/// call returns the same one.
pub fn nextEvent(s: *Session) EventError!?Message {
    if (s.failure) |e| return e;
    while (try s.nextFrame()) |frame| switch (frame) {
        .internal => {},
        .message => |message| return message,
    };
    return null;
}

/// One decoded protocol occurrence, either internal housekeeping or a delivered event.
pub const Frame = union(enum) { internal, message: Message };

/// Consume at most one frame, including protocol housekeeping, so a caller
/// can charge its event budget for traffic that never reaches a listener.
pub fn nextFrame(s: *Session) EventError!?Frame {
    if (s.failure) |e| return e;
    return s.decodeFrame() catch |e| {
        s.failure = e;
        return e;
    };
}

fn decodeFrame(s: *Session) EventError!?Frame {
    const available = s.in.items[s.in_head..];
    if (available.len < wire.header_size) return null;
    const header = wire.Header.decode(available[0..wire.header_size]);
    if (header.size < wire.header_size or header.size > wire.max_message_size or header.size % 4 != 0) return error.InvalidMessage;
    if (available.len < header.size) return null;
    const payload = available[wire.header_size..header.size];

    // A copy: registering an object below can move the entry.
    const entry = (s.objects.get(header.object) orelse return error.InvalidMessage).*;
    if (entry.info.state == .reserved) return error.InvalidMessage;
    if (header.opcode >= entry.interface.events.len) return error.InvalidOpcode;
    const sig = entry.interface.events[header.opcode];
    if (sig.since > entry.info.version or sig.args.len > wire.max_args) return error.InvalidMessage;

    const fd_count = sig.fdCount();
    const fds_available = s.in_fds.items[s.in_fds_head..];
    // The descriptors travel with the first byte of the send that carried
    // the message, so they may not have been read yet.
    if (fds_available.len < fd_count) return null;

    const args = s.args[0..sig.args.len];
    try wire.decodeArgs(payload, sig.args, fds_available[0..fd_count], args);
    // Keep descriptor ownership until all fallible event bookkeeping
    // succeeds. On failure, connection teardown still owns every fd.

    // Preserve occurrence stamps for object arguments before any
    // callback sees them. Unknown references are invalid, except the
    // diagnostic offending object in wl_display.error.
    const stamps = s.arg_stamps[0..sig.args.len];
    for (sig.args, args, stamps) |spec, arg, *stamp| {
        stamp.* = 0;
        if (spec.kind != .object or arg.object == .null) continue;
        if (header.object == .display and header.opcode == core.display_event.@"error") continue;
        const target = s.objects.get(arg.object) orelse return error.InvalidMessage;
        if (target.info.state == .reserved) return error.InvalidMessage;
        if (spec.interface) |expected| if (!interfaceMatches(target.interface, expected)) return error.InvalidMessage;
        stamp.* = s.stampFor(target);
    }
    // Ordered server new_id may replace a retired server slot, never
    // a live occurrence. Preserve signatures even for dead parents.
    for (sig.args, args, stamps) |spec, arg, *stamp| {
        if (spec.kind != .new_id) continue;
        const iface = spec.interface orelse return error.InvalidNewId;
        const identity = try s.nextStamp();
        const late: ?LateChild = if (entry.info.state == .zombie) for (s.late_children.items) |policy| {
            if (policy.parent.id == header.object and policy.parent.stamp == s.stampFor(&entry) and policy.event == header.opcode)
                break policy;
        } else null else null;
        try s.objects.insertServer(s.gpa, arg.new_id, .{
            .interface = iface,
            .info = .{ .version = @intCast(@min(entry.info.version, iface.version)), .state = if (late != null) .live else entry.info.state },
            .serial = @truncate(identity),
        });
        stamp.* = identity;
        if (late) |policy| {
            // The exact freshly introduced child is independent of
            // its dead parent. Queue its admitted destructor before
            // discarding the parent event; no listener or FD escapes.
            s.request(arg.new_id, policy.destroy, &.{}) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.CapacityExceeded => error.CapacityExceeded,
                else => error.LateChildRetirement,
            };
        }
    }

    if (entry.info.state == .zombie) {
        try bounded.reserve(&s.discarded_fds, s.gpa, fd_count, s.limits.incoming_fds);
        s.discarded_fds.appendSliceAssumeCapacity(fds_available[0..fd_count]);
        s.in_head += header.size;
        s.in_fds_head += fd_count;
        if (sig.destructor) s.objects.destroy(header.object);
        return .internal;
    }

    if (header.object == .display) {
        switch (header.opcode) {
            core.display_event.@"error" => {
                const object = args[0].object;
                s.error_message.clearRetainingCapacity();
                try bounded.reserve(&s.error_message, s.gpa, args[2].string.?.len, wire.max_message_size);
                s.error_message.appendSliceAssumeCapacity(args[2].string.?);
                s.protocol_error = .{
                    .object = object,
                    .interface = if (s.objects.get(object)) |e| e.interface else null,
                    .code = args[1].uint,
                    .message = s.error_message.items,
                };
                return error.ProtocolError;
            },
            core.display_event.delete_id => {
                const id: ObjectId = @fromBackingInt(args[0].uint);
                if (id == .null or id == .display or id.isServer()) return error.InvalidMessage;
                const dead = s.objects.get(id) orelse return error.InvalidMessage;
                // A compositor can cancel a pending wl_callback when its
                // owning surface is destroyed, without sending done.
                // No other live object may be retired by delete_id alone.
                const cancelled_callback = dead.info.state == .live and
                    interfaceMatches(dead.interface, &core.callback);
                if (dead.info.state != .zombie and !cancelled_callback)
                    return error.InvalidMessage;
                for (s.late_children.items, 0..) |policy, index| {
                    if (policy.parent.id != id or policy.parent.stamp != s.stampFor(dead)) continue;
                    // zig-audit: acknowledge discard
                    // reason: The exact parent delete_id retires this one in-flight child disposal policy; its copied value is no longer needed.
                    _ = s.late_children.swapRemove(index);
                    break;
                }
                s.objects.release(id);
            },
            // zig-audit: acknowledge unreachable
            // reason: The bootstrap display event metadata has only error and delete_id; opcode range was checked before this switch.
            else => unreachable,
        }
        s.in_head += header.size;
        s.in_fds_head += fd_count;
        return .internal;
    }

    s.in_head += header.size;
    s.in_fds_head += fd_count;
    if (sig.destructor) s.objects.destroy(header.object);
    return .{ .message = .{
        .object = header.object,
        .stamp = s.stampFor(&entry),
        .interface = entry.interface,
        .opcode = header.opcode,
        .args = args,
        .arg_stamps = stamps,
        .user_data = entry.user_data,
        .user_fn = entry.user_fn,
    } };
}

// -- tests -------------------------------------------------------------------

const testing = std.testing;

/// Encodes a server event for a test to feed in.
fn event(buf: []u8, object: ObjectId, interface: *const Interface, opcode: u16, args: []const Arg) ![]u8 {
    const size = try wire.encodedSize(interface.events[opcode].args, args);
    wire.encode(buf[0..size], object, opcode, args);
    return buf[0..size];
}

const test_iface: Interface = .{
    .name = "test_object",
    .version = 3,
    .requests = &.{
        .{ .name = "attach_fd", .args = &.{ .{ .kind = .fd }, .{ .kind = .uint } } },
        .{ .name = "make_child", .args = &.{.{ .kind = .new_id, .interface = &test_iface }} },
        .{ .name = "destroy", .destructor = true },
        .{ .name = "newer", .since = 3 },
    },
    .events = &.{
        .{ .name = "fd", .args = &.{ .{ .kind = .string }, .{ .kind = .fd } } },
        .{ .name = "child", .args = &.{.{ .kind = .new_id, .interface = &test_iface }} },
        .{ .name = "gone", .destructor = true },
    },
};

test "a request is queued as the bytes the wire expects" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();

    const registry = try s.newChild(.display, &core.registry);
    try s.request(.display, core.display_request.get_registry, &.{.{ .new_id = registry }});
    const words: [3]u32 = @bitCast(s.pending().bytes[0..12].*);
    try testing.expectEqualSlices(u32, &.{ 1, 12 << 16 | 1, 2 }, &words);
    try testing.expectEqual(@as(usize, 0), s.pending().fds.len);

    s.consumed(5, 0);
    try testing.expectEqual(@as(usize, 7), s.pending().bytes.len);
    s.consumed(7, 0);
    try testing.expectEqual(@as(usize, 0), s.pending().bytes.len);
}

test "requests are checked against the object and its version" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();

    const old = try s.newId(&test_iface, 2);
    try testing.expectError(error.UnsupportedVersion, s.request(old, 3, &.{}));
    try testing.expectError(error.InvalidOpcode, s.request(old, 9, &.{}));
    try testing.expectError(error.InvalidArgument, s.request(old, 0, &.{.{ .uint = 1 }}));
    try testing.expectError(error.UnsupportedVersion, s.newId(&test_iface, 4));

    try s.request(old, 2, &.{});
    try testing.expectError(error.InvalidObject, s.request(old, 2, &.{}));
    try testing.expectEqual(@as(?u32, null), s.fixtureVersion(old));

    // A child takes its parent's version.
    const parent = try s.newId(&test_iface, 3);
    try testing.expectEqual(@as(?u32, 3), s.fixtureVersion(try s.newChild(parent, &test_iface)));
    try testing.expectError(error.InvalidObject, s.newChild(old, &test_iface));
}

test "too many file descriptors are split at a message boundary" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    for (0..wire.max_fds_out + 5) |i| {
        try s.request(obj, 0, &.{ .{ .fd = @intCast(100 + i) }, .{ .uint = @intCast(i) } });
    }
    const message_size = 12;

    var batch = s.pending();
    try testing.expectEqual(@as(usize, wire.max_fds_out), batch.fds.len);
    try testing.expectEqual(@as(usize, wire.max_fds_out * message_size), batch.bytes.len);
    try testing.expectEqual(@as(Fd, 100), batch.fds[0]);

    // Half a message goes, and all the descriptors go with it.
    s.consumed(wire.max_fds_out * message_size - 6, wire.max_fds_out);
    batch = s.pending();
    try testing.expectEqual(@as(usize, 5), batch.fds.len);
    try testing.expectEqual(@as(Fd, 100 + wire.max_fds_out), batch.fds[0]);
    try testing.expectEqual(@as(usize, 6 + 5 * message_size), batch.bytes.len);
    s.consumed(batch.bytes.len, batch.fds.len);
    try testing.expectEqual(@as(usize, 0), s.pending().bytes.len);
    try testing.expectEqual(@as(usize, 0), s.out_marks.items.len);
}

test "events come out whole however the bytes are split" {
    var buf: [256]u8 = undefined;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    try stream.appendSlice(testing.allocator, try event(&buf, @fromBackingInt(2), &core.registry, 0, &.{
        .{ .uint = 7 }, .{ .string = "wl_compositor" }, .{ .uint = 6 },
    }));
    try stream.appendSlice(testing.allocator, try event(&buf, @fromBackingInt(2), &core.registry, 1, &.{.{ .uint = 7 }}));

    for (0..stream.items.len + 1) |split| {
        var s: Session = try .init(testing.allocator);
        defer s.deinit();
        const registry = try s.newChild(.display, &core.registry);
        try testing.expectEqual(@as(u32, 2), @backingInt(registry));

        try s.feed(stream.items[0..split]);
        var seen: usize = 0;
        while (try s.nextEvent()) |_| seen += 1;
        try s.feed(stream.items[split..]);
        while (try s.nextEvent()) |msg| {
            seen += 1;
            if (msg.opcode == 0) {
                try testing.expectEqualStrings("wl_compositor", msg.args[1].string.?);
                try testing.expectEqual(@as(u32, 6), msg.args[2].uint);
            }
        }
        try testing.expectEqual(@as(usize, 2), seen);
    }
}

test "an event waits for its file descriptor" {
    var buf: [64]u8 = undefined;
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);

    try s.feed(try event(&buf, obj, &test_iface, 0, &.{ .{ .string = "x" }, .{ .fd = 0 } }));
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
    try s.receivedFd(42);
    const msg = (try s.nextEvent()).?;
    try testing.expectEqual(@as(Fd, 42), msg.args[1].fd);
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
}

test "events for a destroyed object are skipped, and their descriptors kept to close" {
    var buf: [64]u8 = undefined;
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    try s.request(obj, 2, &.{});

    try s.feed(try event(&buf, obj, &test_iface, 0, &.{ .{ .string = "x" }, .{ .fd = 0 } }));
    try s.receivedFd(42);
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
    try testing.expectEqualSlices(Fd, &.{42}, s.discardedFds());
    s.clearDiscardedFds();

    // The id is still taken until the server lets go of it.
    try testing.expect(obj != try s.newId(&test_iface, 1));
    try s.feed(try event(&buf, .display, &core.display, core.display_event.delete_id, &.{.{ .uint = @backingInt(obj) }}));
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
    try testing.expectEqual(obj, try s.newId(&test_iface, 1));
}

test "an id the client never heard of fails the stream" {
    var buf: [64]u8 = undefined;
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    try s.feed(try event(&buf, @fromBackingInt(99), &core.registry, 1, &.{.{ .uint = 1 }}));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
    try testing.expectEqual(@as(usize, 12), s.in.items.len - s.in_head);
}

test "objects the server creates are recorded, even for a zombie" {
    var buf: [64]u8 = undefined;
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const obj = try s.newId(&test_iface, 2);
    const first: ObjectId = @fromBackingInt(ObjectId.server_start);
    const second: ObjectId = @fromBackingInt(ObjectId.server_start + 1);

    try s.feed(try event(&buf, obj, &test_iface, 1, &.{.{ .new_id = first }}));
    const msg = (try s.nextEvent()).?;
    try testing.expectEqual(first, msg.args[0].new_id);
    try testing.expectEqual(@as(?u32, 2), s.fixtureVersion(first));

    try s.request(obj, 2, &.{});
    try s.feed(try event(&buf, obj, &test_iface, 1, &.{.{ .new_id = second }}));
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
    try testing.expect(s.objects.get(second) != null);
    try testing.expectEqual(@as(?u32, null), s.fixtureVersion(second));

    // A destructor event kills a server object at once.
    try s.feed(try event(&buf, first, &test_iface, 2, &.{}));
    const destroyed = (try s.nextEvent()).?;
    try testing.expectEqual(first, destroyed.object);
    try testing.expectEqual(@as(u16, 2), destroyed.opcode);
    try testing.expect(s.objects.getLive(first) == null);
    try testing.expectEqual(ObjectMap.Entry.State.zombie, s.objects.get(first).?.info.state);
}

test "a server id out of sequence fails the session" {
    var buf: [64]u8 = undefined;
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    try s.feed(try event(&buf, obj, &test_iface, 1, &.{.{ .new_id = @fromBackingInt(0xffff_ffff) }}));
    try testing.expectError(error.InvalidNewId, s.nextEvent());
    try testing.expectError(error.InvalidNewId, s.nextEvent());
    try testing.expectError(error.SessionFailed, s.request(obj, 2, &.{}));
}

test "wl_display.error fails the session and says why" {
    var buf: [128]u8 = undefined;
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    try s.feed(try event(&buf, .display, &core.display, core.display_event.@"error", &.{
        .{ .object = obj }, .{ .uint = 3 }, .{ .string = "invalid thing" },
    }));
    try testing.expectError(error.ProtocolError, s.nextEvent());
    const e = s.protocol_error.?;
    try testing.expectEqual(obj, e.object);
    try testing.expectEqual(@as(u32, 3), e.code);
    try testing.expectEqualStrings("invalid thing", e.message);
    try testing.expectEqualStrings("test_object", e.interface.?.name);

    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("test_object#2: error 3: invalid thing", try std.fmt.bufPrint(&out, "{f}", .{e}));
}

test "malformed headers fail the session" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const words = [_]u32{ 1, 6 << 16 };
    try s.feed(std.mem.asBytes(&words));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
}

test "an opcode past the end of the interface fails the session" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const words = [_]u32{ 1, 8 << 16 | 9 };
    try s.feed(std.mem.asBytes(&words));
    try testing.expectError(error.InvalidOpcode, s.nextEvent());
}

test "user data travels with the object and goes when it does" {
    var buf: [64]u8 = undefined;
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    var marker: u8 = 0;
    const obj = try s.newId(&test_iface, 1);
    try s.fixtureUserData(obj, &marker, null);
    try s.feed(try event(&buf, obj, &test_iface, 2, &.{}));
    const msg = (try s.nextEvent()).?;
    // zig-audit: acknowledge anyopaque
    // reason: The witness compares the exact erased pointer stored by the socketless fixture, without dereferencing it.
    try testing.expectEqual(@as(?*anyopaque, &marker), msg.user_data);
    try testing.expectError(error.InvalidObject, s.fixtureUserData(obj, &marker, null));
}

test "R4 partial positive send retires descriptors before all marked bytes" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    for (0..wire.max_fds_out + 5) |i| {
        try s.request(obj, 0, &.{ .{ .fd = @intCast(100 + i) }, .{ .uint = @intCast(i) } });
    }
    const original = try testing.allocator.dupe(u8, s.out.items);
    defer testing.allocator.free(original);
    const first = s.pending();
    try testing.expectEqual(@as(usize, 28), first.fds.len);
    s.consumed(1, first.fds.len);
    const second = s.pending();
    try testing.expectEqualSlices(u8, original[1..], second.bytes);
    try testing.expectEqualSlices(Fd, &.{ 128, 129, 130, 131, 132 }, second.fds);
    s.consumed(1, second.fds.len);
    try testing.expectEqual(@as(usize, 0), s.pending().fds.len);
    try testing.expectEqualSlices(u8, original[2..], s.pending().bytes);
    s.consumed(s.pending().bytes.len, 0);
    try testing.expectEqual(@as(usize, 0), s.pending().bytes.len);
}

test "R4 failed zombie descriptor retirement leaves ownership recoverable" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var s: Session = try .init(failing.allocator());
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    try s.request(obj, 2, &.{});
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, obj, &test_iface, 0, &.{ .{ .string = "x" }, .{ .fd = 0 } }));
    try s.receivedFd(42);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, s.nextEvent());
    try testing.expectEqualSlices(Fd, &.{42}, s.in_fds.items[s.in_fds_head..]);
    try testing.expectEqual(@as(usize, 0), s.discardedFds().len);
}

test "R4 delete_id may not retire a live object" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const id = try s.newId(&test_iface, 1);
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, .display, &core.display, core.display_event.delete_id, &.{.{ .uint = @backingInt(id) }}));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
    try testing.expect(s.objects.getLive(id) != null);
}

test "R4 reject oversized incoming header without waiting for payload" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const words = [_]u32{ 1, (wire.max_message_size + 4) << 16 };
    try s.feed(std.mem.asBytes(&words));
    try testing.expectError(error.InvalidMessage, s.nextEvent());
}

test "R4 admitted byte descriptor and object budgets refuse without mutating queued work" {
    const limits: Limits = .{
        .incoming_bytes = 32,
        .outgoing_bytes = 24,
        .incoming_fds = 2,
        .outgoing_fds = 1,
        .client_slots = 4,
        .server_slots = 1,
    };
    var s = try initWithLimits(testing.allocator, limits);
    defer s.deinit();
    const a = try s.newId(&test_iface, 1);
    const b = try s.newId(&test_iface, 1);
    try testing.expectError(error.CapacityExceeded, s.newId(&test_iface, 1));
    try s.request(a, 0, &.{ .{ .fd = 42 }, .{ .uint = 1 } });
    var first: [12]u8 = undefined;
    @memcpy(&first, s.pending().bytes);
    try testing.expectError(error.CapacityExceeded, s.request(b, 0, &.{ .{ .fd = 43 }, .{ .uint = 2 } }));
    try testing.expectEqualSlices(u8, &first, s.pending().bytes);
    try testing.expectEqualSlices(Fd, &.{42}, s.pending().fds);
    try s.request(a, 2, &.{});
    try testing.expectError(error.CapacityExceeded, s.request(b, 2, &.{}));
    try testing.expect(s.objects.getLive(b) != null);
    s.forget(b);
    try testing.expectEqual(b, try s.newId(&test_iface, 1));
    try testing.expect(s.objects.client.capacity <= limits.client_slots);
    try testing.expect(s.out.capacity <= limits.outgoing_bytes);
    try testing.expect(s.out_fds.capacity <= limits.outgoing_fds);
    try testing.expect(s.out_marks.capacity <= limits.outgoing_fds);

    var bytes: [32]u8 = @splat(0);
    try s.feed(&bytes);
    try testing.expectError(error.CapacityExceeded, s.feed(&.{0}));
    try testing.expectEqual(@as(usize, 32), s.in.items.len);
    try testing.expect(s.in.capacity <= limits.incoming_bytes);
    try s.receivedFd(1);
    try s.receivedFd(2);
    try testing.expectError(error.CapacityExceeded, s.receivedFd(3));
    try testing.expectEqualSlices(Fd, &.{ 1, 2 }, s.unreadFds());
}

test "R4 received descriptor head compacts without exceeding capacity" {
    var s = try initWithLimits(testing.allocator, .{ .incoming_fds = 2 });
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    try s.receivedFd(100);
    try s.receivedFd(101);
    var buf: [64]u8 = undefined;
    for (100..120) |i| {
        try s.feed(try event(&buf, obj, &test_iface, 0, &.{ .{ .string = "x" }, .{ .fd = 0 } }));
        const msg = (try s.nextEvent()).?;
        try testing.expectEqual(@as(Fd, @intCast(i)), msg.args[1].fd);
        try s.receivedFd(@intCast(i + 2));
        try testing.expect(s.in_fds.capacity <= 2);
        try testing.expectEqual(@as(usize, 2), s.unreadFds().len);
    }
    try testing.expectEqualSlices(Fd, &.{ 120, 121 }, s.unreadFds());
}

test "R4 server object admission refuses growth and poisons session" {
    var s = try initWithLimits(testing.allocator, .{ .server_slots = 1 });
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    var buf: [64]u8 = undefined;
    const first: ObjectId = @fromBackingInt(ObjectId.server_start);
    try s.feed(try event(&buf, obj, &test_iface, 1, &.{.{ .new_id = first }}));
    const admitted = (try s.nextEvent()).?;
    try testing.expectEqual(obj, admitted.object);
    try testing.expectEqual(first, admitted.args[0].new_id);
    try s.feed(try event(&buf, obj, &test_iface, 1, &.{.{ .new_id = @fromBackingInt(ObjectId.server_start + 1) }}));
    try testing.expectError(error.CapacityExceeded, s.nextEvent());
    try testing.expect(s.objects.server.capacity <= 1);
    try testing.expectError(error.SessionFailed, s.newId(&test_iface, 1));
}

test "R4 append during partial sends preserves bytes descriptor order and limits" {
    var s = try initWithLimits(testing.allocator, .{ .outgoing_bytes = 864, .outgoing_fds = 40 });
    defer s.deinit();
    const obj = try s.newId(&test_iface, 1);
    var expected: [68 * 12]u8 = undefined;
    for (0..68) |i| {
        const args: []const Arg = &.{ .{ .fd = @intCast(100 + i) }, .{ .uint = @intCast(i) } };
        wire.encode(expected[i * 12 ..][0..12], obj, 0, args);
        if (i < 40) try s.request(obj, 0, args);
    }
    const initial = s.pending();
    try testing.expectEqual(@as(usize, 28), initial.fds.len);
    try testing.expectEqualSlices(u8, expected[0..5], initial.bytes[0..5]);
    s.consumed(5, initial.fds.len);
    for (40..68) |i| try s.request(obj, 0, &.{ .{ .fd = @intCast(100 + i) }, .{ .uint = @intCast(i) } });
    try testing.expectError(error.CapacityExceeded, s.request(obj, 0, &.{ .{ .fd = 168 }, .{ .uint = 68 } }));
    try testing.expectEqual(expected.len - 5, s.queuedBytes());
    try testing.expect(s.out.capacity <= 864 and s.out_fds.capacity <= 40 and s.out_marks.capacity <= 40);
    var pos: usize = 5;
    var next_fd: usize = 128;
    while (s.queuedBytes() > 0) {
        const batch = s.pending();
        const count = @min(batch.bytes.len, 17);
        try testing.expectEqualSlices(u8, expected[pos..][0..count], batch.bytes[0..count]);
        for (batch.fds) |fd| {
            try testing.expectEqual(@as(Fd, @intCast(next_fd)), fd);
            next_fd += 1;
        }
        pos += count;
        s.consumed(count, batch.fds.len);
    }
    try testing.expectEqual(expected.len, pos);
    try testing.expectEqual(@as(usize, 168), next_fd);
    try testing.expectEqual(@as(usize, 0), s.pending().fds.len);
    try testing.expectEqual(@as(usize, 0), s.out_marks.items.len);
}

test "R4 failed FD queue reservation does not publish a destructor" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var s = try init(failing.allocator());
    defer s.deinit();
    const iface: Interface = .{
        .name = "test_destructor_fd",
        .version = 1,
        .requests = &.{.{ .name = "destroy", .destructor = true, .args = &.{.{ .kind = .fd }} }},
        .events = &.{},
    };
    const obj = try s.newId(&iface, 1);
    // First reserve succeeds for bytes, second (FD storage) fails.
    failing.fail_index = failing.alloc_index + 1;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, s.request(obj, 0, &.{.{ .fd = 42 }}));
    try testing.expectEqual(@as(usize, 0), s.queuedBytes());
    try testing.expectEqual(@as(usize, 0), s.pending().fds.len);
    try testing.expect(s.objects.getLive(obj) != null);
}

test "R4 owner and occurrence serial refuse exhaustion without wrap" {
    var counter: u32 = std.math.maxInt(u32) - 1;
    try testing.expectEqual(std.math.maxInt(u32), try allocateOwner(&counter));
    try testing.expectError(error.IdentityExhausted, allocateOwner(&counter));
    var s = try init(testing.allocator);
    const old_display = s.display();
    s.deinit();
    s = try init(testing.allocator);
    defer s.deinit();
    try testing.expect(old_display.stamp != s.display().stamp);
    try testing.expectError(error.InvalidObject, s.requestKnown(old_display, &core.display, core.display_request.sync, &.{.{ .new_id = s.display() }}));
    s.serial = std.math.maxInt(u32) - 1;
    const last = try s.reserve(&test_iface, 1);
    s.abortReservation(last);
    try testing.expectError(error.IdentityExhausted, s.reserve(&test_iface, 1));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), s.serial);
}

test "R4 late server tombstone event retires descriptors and ordered reuse changes stamp" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const parent = try s.newId(&test_iface, 2);
    const server: ObjectId = @fromBackingInt(ObjectId.server_start);
    var buf: [64]u8 = undefined;
    try s.feed(try event(&buf, parent, &test_iface, 1, &.{.{ .new_id = server }}));
    const first = (try s.nextEvent()).?;
    const old: Handle = .{ .id = server, .stamp = first.arg_stamps[0] };
    try s.requestKnown(old, &test_iface, 2, &.{});
    try s.feed(try event(&buf, server, &test_iface, 0, &.{ .{ .string = "late" }, .{ .fd = 0 } }));
    try s.receivedFd(42);
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
    try testing.expectEqualSlices(Fd, &.{42}, s.discardedFds());
    s.clearDiscardedFds();
    try s.feed(try event(&buf, parent, &test_iface, 1, &.{.{ .new_id = server }}));
    const second = (try s.nextEvent()).?;
    const fresh: Handle = .{ .id = server, .stamp = second.arg_stamps[0] };
    try testing.expect(old.stamp != fresh.stamp);
    try testing.expectError(error.InvalidObject, s.requestKnown(old, &test_iface, 2, &.{}));
    try s.requestKnown(fresh, &test_iface, 2, &.{});
}

test "R4 compact entry rejects an unrepresentable interface version" {
    const iface: Interface = .{ .name = "oversized-version", .version = std.math.maxInt(u32), .requests = &.{}, .events = &.{} };
    var s = try init(testing.allocator);
    defer s.deinit();
    const before = s.serial;
    try testing.expectError(error.UnsupportedVersion, s.reserve(&iface, @as(u32, std.math.maxInt(u30)) + 1));
    try testing.expectEqual(before, s.serial);
}

test "R4 multi descriptor transaction closes staged copies and preserves moved authority on later failure" {
    const Fixture = struct {
        var closed: [2]Fd = @splat(-1);
        var count: usize = 0;
        fn duplicate(fd: Fd) send_fd.Error!Fd {
            if (fd == 12) return error.DescriptorResources;
            return fd + 100;
        }
        fn validate(fd: Fd, _: bool) send_fd.Error!void {
            if (fd < 0) return error.InvalidDescriptor;
        }
        fn close(fd: Fd) void {
            closed[count] = fd;
            count += 1;
        }
    };
    Fixture.closed = @splat(-1);
    Fixture.count = 0;
    const iface: Interface = .{
        .name = "multi-fd-proof",
        .version = 1,
        .requests = &.{.{ .name = "send", .args = &.{ .{ .kind = .fd }, .{ .kind = .fd }, .{ .kind = .fd } } }},
        .events = &.{},
    };
    var s = try init(testing.allocator);
    defer s.deinit();
    const id = try s.newId(&iface, 1);
    const h: Handle = .{ .id = id, .stamp = s.stampFor(s.objects.getLive(id).?) };
    s.fd_ops = .{ .duplicate = Fixture.duplicate, .validate = Fixture.validate, .close = Fixture.close };
    var moved: Fd = 11;
    try testing.expectError(error.DescriptorResources, s.requestKnown(h, &iface, 0, &.{
        .{ .fd = .{ .duplicate = 10 } }, .{ .fd = .{ .move = &moved } }, .{ .fd = .{ .duplicate = 12 } },
    }));
    try testing.expectEqual(@as(Fd, 11), moved);
    try testing.expectEqual(@as(usize, 1), Fixture.count);
    try testing.expectEqual(@as(Fd, 110), Fixture.closed[0]);
    try testing.expectEqual(@as(usize, 0), s.queuedBytes());
    try testing.expectEqual(@as(usize, 0), s.pending().fds.len);
    try testing.expectError(error.DescriptorAliased, s.requestKnown(h, &iface, 0, &.{
        .{ .fd = .{ .move = &moved } }, .{ .fd = .{ .move = &moved } }, .{ .fd = .{ .duplicate = 10 } },
    }));
    try testing.expectEqual(@as(Fd, 11), moved);
    try testing.expectEqual(@as(usize, 1), Fixture.count);
}

test "explicit late independent child retirement ends at exact parent delete_id" {
    var s: Session = try .init(testing.allocator);
    defer s.deinit();
    const id = try s.newId(&test_iface, 2);
    const parent: Handle = .{ .id = id, .stamp = s.stampFor(s.objects.getLive(id).?) };
    try s.retireWithLateChild(parent, &test_iface, 2, 1, 2);
    try testing.expectEqual(@as(usize, 1), s.late_children.items.len);
    try testing.expectEqual(@as(usize, 8), s.pending().bytes.len);
    s.consumed(8, 0);
    var buf: [64]u8 = undefined;
    const child: ObjectId = @fromBackingInt(ObjectId.server_start);
    try s.feed(try event(&buf, id, &test_iface, 1, &.{.{ .new_id = child }}));
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
    const words: [2]u32 = @bitCast(s.pending().bytes[0..8].*);
    try testing.expectEqualSlices(u32, &.{ @backingInt(child), 8 << 16 | 2 }, &words);
    try testing.expectEqual(ObjectMap.Entry.State.zombie, s.objects.get(child).?.info.state);
    s.consumed(8, 0);
    try s.feed(try event(&buf, .display, &core.display, core.display_event.delete_id, &.{.{ .uint = @backingInt(id) }}));
    try testing.expectEqual(@as(?Message, null), try s.nextEvent());
    try testing.expectEqual(@as(usize, 0), s.late_children.items.len);
    const replacement = try s.newId(&test_iface, 2);
    try testing.expectEqual(id, replacement);
    try s.feed(try event(&buf, replacement, &test_iface, 1, &.{.{ .new_id = child }}));
    try testing.expect((try s.nextEvent()) != null);
    try testing.expect(s.objects.getLive(child) != null);
    try testing.expectEqual(@as(usize, 0), s.pending().bytes.len);
}
