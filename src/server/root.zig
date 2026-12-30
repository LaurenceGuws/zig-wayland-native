//! Experimental server transport for explicitly adopted Unix stream peers.
//! Protocol roles may register typed handlers; the caller owns the event loop.
const std = @import("std");
const linux = std.os.linux;
const protocol = @import("protocol");
const wire = protocol.wire;
// zig-audit: acknowledge vague_name
// reason: Core names the actual Wayland core protocol metadata namespace, separate from generated extensions.
const core = protocol.core;
const wl = @import("wayland-protocols").wl;
const socket = @import("socket");
const Fd = protocol.Fd;
const Id = protocol.ObjectId;
/// Local Unix listener owner for explicitly named sockets.
pub const Listener = @import("listener.zig").Listener;

/// Explicit per-peer admission limits. Storage grows only when actual
/// resources are admitted, never eagerly to these maxima.
pub const Limits = struct {
    client_objects: usize = 256,
    server_objects: usize = 64,
    globals: usize = 16,
    outgoing_bytes: usize = wire.max_message_size * 2,
    outgoing_descriptors: usize = 256,
};
const global_name = 1;

/// One sequence owned by the display, shared by its admitted peers. A
/// retained occurrence cannot accidentally address a peer with the same ID.
pub const DisplaySequence = struct {
    last_resource: u64 = 0,
    serial: u32 = 0,

    fn nextResource(sequence: *DisplaySequence) !u64 {
        sequence.last_resource = std.math.add(u64, sequence.last_resource, 1) catch return error.ResourceIdentityExhausted;
        return sequence.last_resource;
    }

    /// The display's protocol serial, shared by every peer and role.
    pub fn nextSerial(sequence: *DisplaySequence) u32 {
        sequence.serial +%= 1;
        return sequence.serial;
    }
};

/// An admitted resource's actual protocol and negotiated version. A stamp
/// distinguishes occurrences across the display's full peer inventory.
pub const Resource = struct {
    interface: *const protocol.Interface,
    version: u32,
    stamp: u64,
};
// zig-audit: acknowledge anyopaque
// reason: Each typed request trampoline receives the exact caller-owned context supplied for its implementation.
// zig-audit: acknowledge anyerror
// reason: Concrete domain request handlers may report their own errors to the peer dispatch owner.
const Handler = *const fn (*Peer, Id, u16, []const protocol.Arg, ?*anyopaque) anyerror!void;
// zig-audit: acknowledge anyopaque
// reason: A bound factory receives the exact stable context from its global declaration.
// zig-audit: acknowledge anyerror
// reason: The bound callback may report its own allocation or domain setup failures.
const Bind = *const fn (*Peer, Id, u32, ?*anyopaque) anyerror!void;
/// Distinguish ordered resource retirement from peer disconnection.
pub const DestroyReason = enum { retired, disconnected };
// zig-audit: acknowledge anyopaque
// reason: Retire the exact resource through the original implementation’s typed destroy context.
const Destroy = *const fn (*Peer, Id, Resource, ?*anyopaque, DestroyReason) void;
/// The address of this explicit, caller-owned key identifies a typed
/// implementation, even among multiple roles of the same wire interface.
/// Keep the key at a stable address for every resource that borrows it.
pub fn ContextKey(comptime T: type) type {
    return struct {
        marker: u8 = 0,
        /// The concrete context type associated with this stable key.
        pub const Payload = T;
    };
}

fn ContextPayload(comptime Key: type) type {
    return @typeInfo(Key).pointer.child.Payload;
}

const Implementation = struct {
    handler: Handler,
    // zig-audit: acknowledge anyopaque
    // reason: Store a caller-owned implementation context paired with its concrete typed handler and destructor.
    context: ?*anyopaque,
    // zig-audit: acknowledge anyopaque
    // reason: Only the address of the caller’s stable typed ContextKey is compared; no payload is read through erasure.
    key: ?*anyopaque,
    destroy: ?Destroy,

    // zig-audit: acknowledge anytype
    // reason: The caller chooses a concrete stable pointer or null for this generated interface.
    // zig-audit: acknowledge anytype
    // reason: The comptime callback record selects typed request, optional destroy and optional context-key handlers.
    fn init(comptime T: type, context: anytype, comptime callbacks: anytype) Implementation {
        const destroy = if (@hasField(@TypeOf(callbacks), "destroy")) callbacks.destroy else null;
        return .{
            .handler = Peer.requestHandler(T, @TypeOf(context), callbacks.request),
            .context = Peer.contextPointer(context),
            .key = if (@hasField(@TypeOf(callbacks), "key")) blk: {
                if (@TypeOf(context) == @TypeOf(null)) @compileError("a context key needs a concrete context pointer");
                const Context = @typeInfo(@TypeOf(context)).pointer.child;
                const key: *ContextKey(Context) = callbacks.key;
                // zig-audit: acknowledge anyopaque
                // reason: The concrete key address is retained without owning or inspecting its payload.
                // zig-audit: acknowledge ptr_cast
                // reason: Erase the already type-checked ContextKey(Context) pointer solely for identity comparison.
                break :blk @as(*anyopaque, @ptrCast(key));
            } else null,
            .destroy = Peer.destroyHandler(@TypeOf(context), destroy),
        };
    }
};

const Live = struct { resource: Resource, implementation: Implementation };
/// A display-owned global declaration, reusable for every admitted peer
/// that may see it. The caller chooses its monotonic name and owns context.
pub const Global = struct {
    name: u32,
    interface: *const protocol.Interface,
    version: u32,
    implementation: Implementation,
    bound: ?Bind,

    /// Describe one typed global without allocating storage or announcing it.
    // zig-audit: acknowledge anytype
    // reason: The display chooses its concrete stable global context or null, not a transport-defined context type.
    // zig-audit: acknowledge anytype
    // reason: The generated interface and callback record define the typed bind and resource handlers.
    pub fn init(name: u32, comptime T: type, version: u32, context: anytype, comptime callbacks: anytype) Global {
        const bound = if (@hasField(@TypeOf(callbacks), "bound")) callbacks.bound else null;
        return .{
            .name = name,
            .interface = &T.interface,
            .version = version,
            .implementation = Implementation.init(T, context, callbacks),
            .bound = Peer.bindHandler(@TypeOf(context), bound),
        };
    }
};

// The live slot is already fenced, but the original occurrence may still
// be an event argument during its own synchronous domain destructor.
const Retirement = struct { previous: ?*Retirement, id: Id, resource: Resource };
const Announcement = struct { global: Global, removed: bool = false };
const DescriptorMark = struct { end: usize, fds: usize };
const Slot = union(enum) { vacant, reserved: Live, live: Live, retiring };

/// The display's current authorization for a global. A bind rechecks this
/// policy even if the original announcement preceded a revocation.
pub const GlobalFilter = struct {
    // zig-audit: acknowledge anyopaque
    // reason: The display owns this stable global visibility filter context.
    context: *anyopaque,
    // zig-audit: acknowledge anyopaque
    // reason: The visibility callback uses the exact display-owned filter context supplied at installation.
    visible: *const fn (*const Peer, u32, *const protocol.Interface, *anyopaque) bool,
};

/// One display-owned notification before this peer retires its resources.
/// The peer is already disconnected for all authority checks at callback entry.
pub const CloseObserver = struct {
    // zig-audit: acknowledge anyopaque
    // reason: The display owns this stable close observer context until the notification.
    context: *anyopaque,
    // zig-audit: acknowledge anyopaque
    // reason: The close observer receives its original caller-owned context after peer authority is fenced.
    notify: *const fn (*Peer, *anyopaque) void,
};

/// One interface's exact child count within a synchronous introduction cohort.
pub const Introduction = struct { interface: *const protocol.Interface, count: usize };

/// Whether private transport observation and admission witnesses are compiled.
pub const qualification_build = @import("builtin").is_test or @import("server_options").qualification;
const testing_build = qualification_build;
/// Read-only private qualification observations at the real transport seam.
pub const Trace = union(enum) {
    event: struct { receiver: Id, interface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg },
    retired: struct { handle: protocol.Handle, reason: DestroyReason },
};
// zig-audit: acknowledge anyopaque
// reason: The private observer retains the exact fixture context without owning its storage.
// zig-audit: acknowledge anyopaque
// reason: The paired observer callback receives that same context with read-only transport receipts.
const TraceObserver = struct { context: *anyopaque, notify: *const fn (*Peer, *anyopaque, Trace) void };
const AdmissionFault = struct { interface: *const protocol.Interface, remaining: usize };
// zig-audit: acknowledge anyopaque
// reason: The private no-memory observer retains its exact fixture context.
// zig-audit: acknowledge anyopaque
// reason: The paired observer gets that same context on the actual refusal path.
const NoMemoryObserver = struct { context: *anyopaque, notify: *const fn (*Peer, *anyopaque) void };

/// One exclusively transferred connected peer. Keep it at a stable address
/// and retire it through close; the caller owns its event-loop turns.
pub const Peer = struct {
    fd: Fd = -1,
    allocator: ?std.mem.Allocator = null,
    limits: Limits = .{},
    client_resources: std.ArrayList(Slot) = .empty,
    server_resources: std.ArrayList(Slot) = .empty,
    sequence: ?*DisplaySequence = null,
    globals: std.ArrayList(Announcement) = .empty,
    highest_global_name: u32 = 0,
    registry_started: bool = false,
    global_filter: ?GlobalFilter = null,
    close_observer: ?CloseObserver = null,
    dispatching: bool = false,
    closing: bool = false,
    close_requested: bool = false,
    incoming: [wire.max_message_size]u8 = undefined,
    incoming_len: usize = 0,
    incoming_fds: [wire.max_fds_out]Fd = undefined,
    incoming_fd_count: usize = 0,
    allow_request_fds: bool = false,
    active_fd_count: usize = 0,
    active_destructor: ?protocol.Handle = null,
    outgoing: std.ArrayList(u8) = .empty,
    outgoing_head: usize = 0,
    reserved_output: usize = 0,
    retirement: ?*Retirement = null,
    outgoing_fds: std.ArrayList(Fd) = .empty,
    outgoing_fd_head: usize = 0,
    outgoing_marks: std.ArrayList(DescriptorMark) = .empty,
    outgoing_mark_head: usize = 0,
    terminal: bool = false,
    test_trace_observer: if (testing_build) ?TraceObserver else void = if (testing_build) null else {},
    test_admission_fault: if (testing_build) ?AdmissionFault else void = if (testing_build) null else {},
    test_no_memory_observer: if (testing_build) ?NoMemoryObserver else void = if (testing_build) null else {},

    /// Install the one private observer of actual queued events and resource retirements.
    // zig-audit: acknowledge anyopaque
    // reason: The fixture supplies its own stable observation context.
    // zig-audit: acknowledge anyopaque
    // reason: The private callback receives this exact context alongside the observed trace.
    pub fn setTraceObserverForTest(peer: *Peer, context: *anyopaque, notify: *const fn (*Peer, *anyopaque, Trace) void) void {
        if (comptime !testing_build) @compileError("transport trace is qualification-only");
        std.debug.assert(peer.test_trace_observer == null);
        peer.test_trace_observer = .{ .context = context, .notify = notify };
    }

    /// Remove the private observer before retiring its context.
    pub fn clearTraceObserverForTest(peer: *Peer) void {
        if (comptime !testing_build) @compileError("transport trace is qualification-only");
        peer.test_trace_observer = null;
    }

    fn trace(peer: *Peer, value: Trace) void {
        if (comptime testing_build) if (peer.test_trace_observer) |observer| observer.notify(peer, observer.context, value);
    }

    /// Private tests inject an exact occurrence failure at actual admission.
    /// The product binary has neither the field nor a usable fault method.
    pub fn failAdmissionForTest(peer: *Peer, interface: *const protocol.Interface, nth: usize) void {
        if (comptime !testing_build) @compileError("admission fault is test-only");
        std.debug.assert(nth != 0 and peer.test_admission_fault == null);
        peer.test_admission_fault = .{ .interface = interface, .remaining = nth };
    }

    /// Read only the exact live implementation context in a private test.
    pub fn hasContextForTest(peer: *const Peer, handle: protocol.Handle) bool {
        if (comptime !testing_build) @compileError("context observation is test-only");
        const live = peer.liveResource(handle.id) orelse return false;
        return live.resource.stamp == handle.stamp and live.implementation.context != null;
    }

    /// Observe the actual no-memory refusal before peer teardown; never
    /// suppress the real protocol error, mutate authority, or continue dispatch.
    // zig-audit: acknowledge anyopaque
    // reason: The fixture supplies its own stable no-memory observation context.
    // zig-audit: acknowledge anyopaque
    // reason: The paired observer receives the same context for the actual terminal refusal.
    pub fn observeNoMemoryForTest(peer: *Peer, context: *anyopaque, notify: *const fn (*Peer, *anyopaque) void) void {
        if (comptime !testing_build) @compileError("no-memory observation is test-only");
        std.debug.assert(peer.test_no_memory_observer == null);
        peer.test_no_memory_observer = .{ .context = context, .notify = notify };
    }

    fn admissionFault(peer: *Peer, interface: *const protocol.Interface) !void {
        if (comptime testing_build) {
            if (peer.test_admission_fault) |*fault| {
                if (protocol.request.interfaceMatches(fault.interface, interface)) {
                    fault.remaining -= 1;
                    if (fault.remaining == 0) {
                        peer.test_admission_fault = null;
                        return error.OutOfMemory;
                    }
                }
            }
        }
    }

    /// Validate and consume a caller-owned connected Unix stream. Every peer
    /// of one display borrows the same stable resource sequence until close.
    pub fn adopt(source: *Fd, allocator: std.mem.Allocator, sequence: *DisplaySequence, limits: Limits) !Peer {
        if (limits.client_objects < 2 or limits.client_objects > Id.server_start or
            limits.server_objects > @as(usize, std.math.maxInt(u32) - Id.server_start) + 1 or limits.globals == 0 or limits.outgoing_bytes < wire.max_message_size)
            return error.InvalidLimits;
        try socket.validate(source.*);
        var peer: Peer = .{ .fd = source.*, .allocator = allocator, .sequence = sequence, .limits = limits };
        errdefer peer.freeStorage();
        try peer.installResource(.display, wl.Display, 1, null, .{ .request = displayRequest });
        try peer.registerGlobal(Global.init(global_name, wl.Fixes, 1, null, .{ .request = fixesRequest }));
        source.* = -1;
        return peer;
    }

    fn discardFds(peer: *Peer) void {
        for (peer.incoming_fds[0..peer.incoming_fd_count]) |fd| if (fd >= 0) {
            // zig-audit: acknowledge discard
            // reason: Close each still-owned unread incoming descriptor once during peer retirement.
            _ = linux.close(fd);
        };
        peer.incoming_fd_count = 0;
    }

    /// Fence new authority immediately, without retiring resources on the
    /// caller's callback stack. The display closes it at a safe turn.
    pub fn requestClose(peer: *Peer) void {
        if (peer.fd < 0 or peer.closing) return;
        peer.close_requested = true;
        peer.terminal = true;
    }

    /// Fence peer authority and retire owned resources and descriptors outside borrowed dispatch.
    pub fn close(peer: *Peer) void {
        if (peer.closing) return;
        if (peer.dispatching or peer.retirement != null) {
            peer.requestClose();
            return;
        }
        peer.closing = true;
        peer.terminal = true;
        if (peer.close_observer) |observer| {
            peer.close_observer = null;
            observer.notify(peer, observer.context);
        }
        // Make each occurrence unavailable before its cleanup callback.
        peer.closeResources(peer.client_resources.items, 0);
        peer.closeResources(peer.server_resources.items, Id.server_start);
        peer.discardFds();
        // zig-audit: acknowledge discard
        // reason: Teardown retires each unsent descriptor still owned by this peer’s queue once.
        for (peer.outgoing_fds.items[peer.outgoing_fd_head..]) |fd| _ = linux.close(fd);
        // zig-audit: acknowledge discard
        // reason: The peer consumed this connected descriptor at admission; close retires its exact ownership once.
        if (peer.fd >= 0) _ = linux.close(peer.fd);
        peer.freeStorage();
        peer.* = .{};
    }

    fn closeResources(peer: *Peer, slots: []Slot, base: u32) void {
        for (slots, 0..) |*slot, index| {
            const live = switch (slot.*) {
                .live => |value| value,
                else => continue,
            };
            slot.* = .retiring;
            const id: Id = @fromBackingInt(base + @as(u32, @intCast(index)));
            peer.trace(.{ .retired = .{ .handle = .{ .id = id, .stamp = live.resource.stamp }, .reason = .disconnected } });
            if (live.implementation.destroy) |destroy| destroy(peer, id, live.resource, live.implementation.context, .disconnected);
        }
    }

    fn freeStorage(peer: *Peer) void {
        if (peer.allocator) |allocator| {
            peer.client_resources.deinit(allocator);
            peer.server_resources.deinit(allocator);
            peer.globals.deinit(allocator);
            peer.outgoing.deinit(allocator);
            peer.outgoing_fds.deinit(allocator);
            peer.outgoing_marks.deinit(allocator);
        }
    }

    /// True only while this peer can still grant fresh protocol authority.
    pub fn connected(peer: *const Peer) bool {
        return peer.fd >= 0 and !peer.terminal;
    }

    /// Install the display's filter before exposing a peer's registry.
    pub fn setGlobalFilter(peer: *Peer, filter: GlobalFilter) !void {
        if (!peer.connected()) return error.ConnectionClosed;
        if (peer.registry_started or peer.dispatching or peer.global_filter != null) return error.RegistryStarted;
        peer.global_filter = filter;
    }

    /// Install the sole display close observer before dispatch begins.
    pub fn observeClose(peer: *Peer, observer: CloseObserver) !void {
        if (!peer.connected()) return error.ConnectionClosed;
        if (peer.registry_started or peer.dispatching or peer.close_observer != null) return error.RegistryStarted;
        peer.close_observer = observer;
    }

    fn permitsGlobal(peer: *const Peer, global: Global) bool {
        const filter = peer.global_filter orelse return true;
        return filter.visible(peer, global.name, global.interface, filter.context);
    }

    /// The caller owns authorization policy; only kernel-authenticated Unix
    /// credentials are exposed here.
    pub fn credentials(peer: *const Peer) !socket.Credentials {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        return socket.peerCredentials(peer.fd);
    }

    /// Observe whether the ordered output queue still contains bytes to send.
    pub fn writable(peer: *const Peer) bool {
        return peer.outgoing_head < peer.outgoing.items.len;
    }

    /// Observe whether the live peer is ready to consume another input turn.
    pub fn readable(peer: *const Peer) bool {
        return peer.fd >= 0 and !peer.terminal and !peer.writable();
    }

    /// Interest is level-triggered; flushing a complete batch immediately
    /// dispatches any already buffered request, so it needs no synthetic
    /// wake or timer while the socket has no new ingress.
    pub fn pollInterest(peer: *const Peer) !linux.pollfd {
        if (peer.fd < 0) return error.ConnectionClosed;
        return .{ .fd = peer.fd, .events = if (peer.writable()) linux.POLL.OUT else linux.POLL.IN };
    }

    /// One nonblocking turn. Queue and flush ordered events before admitting
    /// further ingress; a short write retains the exact unsent suffix.
    pub fn turn(peer: *Peer) !void {
        if (peer.dispatching or peer.closing) return error.Reentrant;
        if (peer.fd < 0) return error.ConnectionClosed;
        if (peer.close_requested) {
            peer.close();
            return;
        }
        if (peer.writable()) {
            try peer.flush();
            if (peer.fd < 0 or peer.writable()) return;
            // A read may have carried several requests. Once the previous
            // batch drains, consume the buffered suffix before waiting for
            // kernel readiness again.
            peer.dispatch() catch |err| {
                peer.close();
                return err;
            };
            if (peer.close_requested) peer.close();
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
        if (peer.close_requested) {
            peer.close();
            return;
        }
        if (peer.writable() or peer.terminal) return;
        peer.receive() catch |err| {
            peer.close();
            return err;
        };
        if (!peer.terminal) peer.dispatch() catch |err| {
            peer.close();
            return err;
        };
        if (peer.close_requested) peer.close();
    }

    fn reserveOutput(peer: *Peer, bytes: usize) !void {
        const queued = peer.outgoing.items.len - peer.outgoing_head;
        const additional = std.math.add(usize, bytes, peer.reserved_output) catch return error.OutputCapacity;
        if (additional > peer.limits.outgoing_bytes - queued) return error.OutputCapacity;
        if (peer.outgoing_head > 0 and additional > peer.outgoing.capacity - peer.outgoing.items.len) {
            std.mem.copyForwards(u8, peer.outgoing.items[0..queued], peer.outgoing.items[peer.outgoing_head..]);
            peer.outgoing.shrinkRetainingCapacity(queued);
            for (peer.outgoing_marks.items[peer.outgoing_mark_head..]) |*mark| mark.end -= peer.outgoing_head;
            peer.outgoing_head = 0;
        }
        try protocol.bounded.reserve(&peer.outgoing, peer.allocator.?, additional, peer.limits.outgoing_bytes);
    }

    fn reserveDescriptors(peer: *Peer, count: usize) !void {
        if (count == 0) return;
        const live = peer.outgoing_fds.items.len - peer.outgoing_fd_head;
        if (count > wire.max_fds_out or count > peer.limits.outgoing_descriptors - live) return error.OutputCapacity;
        if (peer.outgoing_fd_head > 0 and count > peer.outgoing_fds.capacity - peer.outgoing_fds.items.len) {
            std.mem.copyForwards(Fd, peer.outgoing_fds.items[0..live], peer.outgoing_fds.items[peer.outgoing_fd_head..]);
            peer.outgoing_fds.shrinkRetainingCapacity(live);
            for (peer.outgoing_marks.items[peer.outgoing_mark_head..]) |*mark| mark.fds -= peer.outgoing_fd_head;
            peer.outgoing_fd_head = 0;
        }
        if (peer.outgoing_mark_head > 0 and peer.outgoing_marks.items.len == peer.outgoing_marks.capacity) {
            const remaining = peer.outgoing_marks.items.len - peer.outgoing_mark_head;
            std.mem.copyForwards(DescriptorMark, peer.outgoing_marks.items[0..remaining], peer.outgoing_marks.items[peer.outgoing_mark_head..]);
            peer.outgoing_marks.shrinkRetainingCapacity(remaining);
            peer.outgoing_mark_head = 0;
        }
        try protocol.bounded.reserve(&peer.outgoing_fds, peer.allocator.?, count, peer.limits.outgoing_descriptors);
        try protocol.bounded.reserve(&peer.outgoing_marks, peer.allocator.?, 1, peer.limits.outgoing_descriptors);
    }

    const Batch = struct { bytes: []const u8, fds: []const Fd };

    /// Attach at most one SCM_RIGHTS batch to a whole-message byte prefix.
    /// A positive partial send transfers the entire descriptor prefix.
    fn pendingBatch(peer: *const Peer) Batch {
        const live = peer.outgoing_fds.items[peer.outgoing_fd_head..];
        if (live.len <= wire.max_fds_out) return .{ .bytes = peer.outgoing.items[peer.outgoing_head..], .fds = live };
        var end: usize = 0;
        var count: usize = 0;
        for (peer.outgoing_marks.items[peer.outgoing_mark_head..]) |mark| {
            const next = mark.fds - peer.outgoing_fd_head;
            if (next > wire.max_fds_out) break;
            end = mark.end;
            count = next;
        }
        std.debug.assert(end > peer.outgoing_head and count != 0);
        return .{ .bytes = peer.outgoing.items[peer.outgoing_head..end], .fds = live[0..count] };
    }

    fn emit(peer: *Peer, id: Id, iface: *const protocol.Interface, opcode: u16, args: []const protocol.Arg) !void {
        const size = try wire.encodedSize(iface.events[opcode].args, args);
        try peer.reserveOutput(size);
        wire.encode(peer.outgoing.addManyAsSliceAssumeCapacity(size), id, opcode, args);
        peer.trace(.{ .event = .{ .receiver = id, .interface = iface, .opcode = opcode, .args = args } });
    }

    /// Flush only already queued events, without consuming new requests.
    /// The caller must be outside its borrowed dispatch callback.
    pub fn flushOutgoing(peer: *Peer) !void {
        if (peer.dispatching or peer.retirement != null) return error.Reentrant;
        if (peer.writable()) try peer.flush();
    }

    fn flush(peer: *Peer) !void {
        const pending = peer.pendingBatch();
        const progress = socket.send(peer.fd, pending.bytes, pending.fds) catch |err| {
            peer.close();
            return err;
        };
        switch (progress) {
            .transferred => |sent| {
                std.debug.assert(sent.fds == pending.fds.len);
                // zig-audit: acknowledge discard
                // reason: A positive send transferred this entire descriptor prefix; retire the sender-owned copies once.
                for (pending.fds) |fd| _ = linux.close(fd);
                peer.outgoing_fd_head += sent.fds;
                peer.outgoing_head += sent.bytes;
                while (peer.outgoing_mark_head < peer.outgoing_marks.items.len and peer.outgoing_marks.items[peer.outgoing_mark_head].fds <= peer.outgoing_fd_head) peer.outgoing_mark_head += 1;
                if (peer.outgoing_mark_head == peer.outgoing_marks.items.len) {
                    peer.outgoing_marks.clearRetainingCapacity();
                    peer.outgoing_mark_head = 0;
                }
                if (peer.outgoing_fd_head == peer.outgoing_fds.items.len) {
                    std.debug.assert(peer.outgoing_marks.items.len == 0);
                    peer.outgoing_fds.clearRetainingCapacity();
                    peer.outgoing_fd_head = 0;
                }
            },
            .blocked, .interrupted => return,
            // zig-audit: acknowledge unreachable
            // reason: socket.send reports transfer, block, interruption or error, never idle; flush is called only with queued bytes.
            .idle => unreachable,
        }
        if (!peer.writable()) {
            std.debug.assert(peer.outgoing_fds.items.len == 0);
            peer.outgoing_head = 0;
            peer.outgoing.clearRetainingCapacity();
            // On the same stream the ID can only be re-admitted in a later
            // turn, after its ordered delete_id has been sent.
            for ([_][]Slot{ peer.client_resources.items, peer.server_resources.items }) |slots| {
                for (slots) |*slot| if (slot.* == .retiring) {
                    slot.* = .vacant;
                };
            }
            if (peer.terminal) peer.close();
        }
    }

    fn refuse(peer: *Peer, id: Id, code: u32, message: [:0]const u8) !void {
        if (comptime testing_build) {
            if (id == .display and code == 2) if (peer.test_no_memory_observer) |observer| {
                peer.test_no_memory_observer = null;
                observer.notify(peer, observer.context);
            };
        }
        try peer.emit(.display, &core.display, core.display_event.@"error", &.{ .{ .object = id }, .{ .uint = code }, .{ .string = message } });
        peer.terminal = true;
        peer.discardFds();
    }

    /// SCM_RIGHTS follows request order, not recvmsg boundaries. Queue
    /// received descriptors separately from bytes until the schema consumes
    /// them; every excess/truncated or refused descriptor is retired.
    fn receive(peer: *Peer) !void {
        var control: [socket.cmsgSpace(wire.max_fds_out)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov: [1]std.posix.iovec = .{.{ .base = peer.incoming[peer.incoming_len..].ptr, .len = peer.incoming.len - peer.incoming_len }};
        var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const rc = linux.recvmsg(peer.fd, &msg, linux.MSG.CMSG_CLOEXEC | linux.MSG.DONTWAIT);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return,
            else => return error.ConnectionClosed,
        }
        var offset: usize = 0;
        var refused_fds = false;
        while (offset + @sizeOf(linux.cmsghdr) <= msg.controllen) {
            // zig-audit: acknowledge ptr_cast
            // reason: Read a complete Linux ancillary header from the populated control buffer after checking its available extent.
            const header: *align(1) const linux.cmsghdr = @ptrCast(control[offset..].ptr);
            if (header.len < @sizeOf(linux.cmsghdr) or header.len > msg.controllen - offset) break;
            if (header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS) {
                const data = control[offset + @sizeOf(linux.cmsghdr) .. offset + header.len];
                var n: usize = 0;
                while (n + @sizeOf(Fd) <= data.len) : (n += @sizeOf(Fd)) {
                    const fd = std.mem.readInt(Fd, data[n..][0..@sizeOf(Fd)], @import("builtin").cpu.arch.endian());
                    if (!peer.allow_request_fds or peer.incoming_fd_count == peer.incoming_fds.len) {
                        // zig-audit: acknowledge discard
                        // reason: The newly received refused descriptor never enters the peer’s request inventory; retire it once.
                        _ = linux.close(fd);
                        refused_fds = true;
                    } else {
                        peer.incoming_fds[peer.incoming_fd_count] = fd;
                        peer.incoming_fd_count += 1;
                    }
                }
            }
            offset += std.mem.alignForward(usize, header.len, @alignOf(linux.cmsghdr));
        }
        if (refused_fds or msg.flags & linux.MSG.CTRUNC != 0) return peer.refuse(.display, 1, "descriptor admission refused");
        if (rc == 0) return error.ConnectionClosed;
        peer.incoming_len += rc;
    }

    /// Read-only observation of a currently live resource. A retiring
    /// resource cannot be resolved or re-admitted until ordered delete_id.
    pub fn resource(peer: *const Peer, id: Id) ?Resource {
        const live = peer.liveResource(id) orelse return null;
        return live.resource;
    }

    /// Admit an incoming raw object ID as its actual typed live occurrence.
    /// Retained typed handles must keep their stamp, not resolve the ID again.
    pub fn resolve(peer: *const Peer, id: Id, comptime T: type) ?T {
        const live = peer.resource(id) orelse return null;
        if (!protocol.request.interfaceMatches(live.interface, &T.interface)) return null;
        return .{ .id = id, .stamp = live.stamp };
    }

    /// Resolve an exact occurrence only as an outgoing event argument.
    /// Retiring resources have no request, receiver or context authority;
    /// their own synchronous destructor may still name them before delete_id.
    pub fn resolveEventTarget(peer: *const Peer, handle: protocol.Handle, comptime T: type) ?T {
        const target = peer.eventTarget(handle) orelse return null;
        if (!protocol.request.interfaceMatches(target.interface, &T.interface)) return null;
        return .{ .id = handle.id, .stamp = handle.stamp };
    }

    fn eventTarget(peer: *const Peer, handle: protocol.Handle) ?Resource {
        if (peer.resource(handle.id)) |target| if (target.stamp == handle.stamp) return target;
        var cursor = peer.retirement;
        while (cursor) |entry| : (cursor = entry.previous) {
            if (entry.id == handle.id and entry.resource.stamp == handle.stamp) return entry.resource;
        }
        return null;
    }

    /// Borrow the typed context of this exact implementation, not merely any
    /// resource exposing the same wire interface. Absent or inert is null.
    // zig-audit: acknowledge anytype
    // reason: A concrete typed ContextKey supplies the implementation payload type for the exact stamped lookup.
    pub fn resourceContext(peer: *const Peer, receiver: protocol.Handle, comptime T: type, key: anytype) ?*ContextPayload(@TypeOf(key)) {
        const Payload = ContextPayload(@TypeOf(key));
        const typed_key: *ContextKey(Payload) = key;
        const live = peer.liveResource(receiver.id) orelse return null;
        if (live.resource.stamp != receiver.stamp or !protocol.request.interfaceMatches(live.resource.interface, &T.interface) or
            // zig-audit: acknowledge anyopaque
            // reason: Compare only the caller-supplied stable key address after exact stamp and interface checks.
            // zig-audit: acknowledge ptr_cast
            // reason: Erase the checked concrete key pointer for identity comparison, not payload access.
            live.implementation.key != @as(*anyopaque, @ptrCast(typed_key))) return null;
        // zig-audit: acknowledge align_cast
        // reason: Matching stable key identity is paired with the original naturally aligned implementation context.
        // zig-audit: acknowledge ptr_cast
        // reason: Restore the concrete ContextKey payload pointer only after exact stamp, interface and key checks.
        return @ptrCast(@alignCast(live.implementation.context orelse return null));
    }

    /// Replace the typed implementation of this exact still-live occurrence
    /// without changing its wire ID, version or stamp. A bound factory may
    /// supply per-binding state; a retired domain role may install an inert
    /// handler. The caller owns the old borrowed context and its cleanup.
    // zig-audit: acknowledge anytype
    // reason: The caller supplies a new concrete stable context or null for the still-live typed occurrence.
    // zig-audit: acknowledge anytype
    // reason: A comptime callback record installs the replacement typed implementation without changing its resource identity.
    pub fn replaceImplementation(peer: *Peer, receiver: protocol.Handle, comptime T: type, context_value: anytype, comptime callbacks: anytype) !void {
        const slot = peer.resourceSlot(receiver.id) orelse return error.InvalidResource;
        if (slot.* != .live or slot.live.resource.stamp != receiver.stamp or
            !protocol.request.interfaceMatches(slot.live.resource.interface, &T.interface)) return error.InvalidResource;
        slot.live.implementation = Implementation.init(T, context_value, callbacks);
    }

    fn resourceSlot(peer: *const Peer, id: Id) ?*Slot {
        const raw = @backingInt(id);
        const slots, const index = if (id.isServer()) .{ peer.server_resources.items, raw - Id.server_start } else .{ peer.client_resources.items, raw };
        return if (index < slots.len) &slots[index] else null;
    }

    fn liveResource(peer: *const Peer, id: Id) ?Live {
        const slot = peer.resourceSlot(id) orelse return null;
        return switch (slot.*) {
            .live => |value| value,
            else => null,
        };
    }

    /// Validate a client-created ID before a protocol owner acquires backing
    /// storage. Admission must still succeed before publishing role state.
    pub fn checkNewId(peer: *Peer, id: Id) !bool {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (!peer.dispatching) return error.NoRequest;
        return peer.validateNew(id);
    }

    /// Queue a fatal error for the exact resource occurrence.
    pub fn postError(peer: *Peer, id: Id, stamp: u64, code: u32, message: [:0]const u8) !void {
        const live = peer.resource(id) orelse return error.InvalidResource;
        if (peer.terminal or live.stamp != stamp) return error.InvalidResource;
        try peer.refuse(id, code, message);
    }

    fn validateNew(peer: *Peer, id: Id) !bool {
        const index = @backingInt(id);
        if (index <= 1 or id.isServer() or (if (peer.resourceSlot(id)) |slot| slot.* != .vacant else false)) {
            try peer.refuse(.display, 0, "invalid new object");
            return false;
        }
        if (index >= peer.limits.client_objects) {
            try peer.refuse(.display, 2, "object limit");
            return false;
        }
        return true;
    }

    // zig-audit: acknowledge anytype
    // reason: Accept the concrete caller pointer or null used by a generated typed implementation.
    // zig-audit: acknowledge anyopaque
    // reason: The paired trampoline reconstructs the caller’s context; transport storage does not access its layout.
    fn contextPointer(context: anytype) ?*anyopaque {
        // zig-audit: acknowledge ptr_cast
        // reason: Erase only the supplied pointer; absent context remains null.
        return if (@TypeOf(context) == @TypeOf(null)) null else @ptrCast(context);
    }

    // zig-audit: acknowledge anytype
    // reason: The concrete generated request handler determines its typed signature and error set.
    fn requestHandler(comptime T: type, comptime Context: type, comptime handler: anytype) Handler {
        return struct {
            // zig-audit: acknowledge anyopaque
            // reason: Receive the exact stored context paired with this typed request trampoline.
            // zig-audit: acknowledge anyerror
            // reason: Pass application handler failures through unchanged; invalid generated conversion remains a protocol refusal.
            fn dispatchRequest(p: *Peer, object: Id, opcode: u16, args: []const protocol.Arg, raw: ?*anyopaque) anyerror!void {
                const request = T.Request.fromArgs(opcode, args) catch return p.refuse(object, 1, "invalid arguments");
                if (comptime Context == @TypeOf(null)) return handler(p, object, request);
                // zig-audit: acknowledge align_cast
                // reason: The original pointer supplied with this trampoline retains its concrete alignment.
                // zig-audit: acknowledge ptr_cast
                // reason: Restore the exact captured Context type only in the non-null typed handler branch.
                return handler(p, object, @as(Context, @ptrCast(@alignCast(raw.?))), request);
            }
        }.dispatchRequest;
    }

    // zig-audit: acknowledge anytype
    // reason: The optional caller-defined typed bind callback determines its concrete signature.
    fn bindHandler(comptime Context: type, comptime bound: anytype) ?Bind {
        if (comptime @TypeOf(bound) == @TypeOf(null)) return null;
        return struct {
            // zig-audit: acknowledge anyopaque
            // reason: The global declaration supplies this exact context with the paired typed bind callback.
            // zig-audit: acknowledge anyerror
            // reason: Return the caller-defined bind setup error unchanged to the peer dispatch owner.
            fn bind(p: *Peer, object: Id, version: u32, raw: ?*anyopaque) anyerror!void {
                if (comptime Context == @TypeOf(null)) return bound(p, object, version);
                // zig-audit: acknowledge align_cast
                // reason: The original global context pointer is aligned for its captured concrete type.
                // zig-audit: acknowledge ptr_cast
                // reason: Restore the original Context type in the non-null bind callback branch.
                return bound(p, object, version, @as(Context, @ptrCast(@alignCast(raw.?))));
            }
        }.bind;
    }

    // zig-audit: acknowledge anytype
    // reason: The optional caller-defined cleanup callback receives the concrete context and exact resource occurrence.
    fn destroyHandler(comptime Context: type, comptime callback: anytype) ?Destroy {
        if (comptime @TypeOf(callback) == @TypeOf(null)) return null;
        return struct {
            // zig-audit: acknowledge anyopaque
            // reason: The retiring implementation supplies the exact original context to its typed cleanup trampoline.
            fn destroy(p: *Peer, id: Id, value: Resource, raw: ?*anyopaque, reason: DestroyReason) void {
                if (comptime Context == @TypeOf(null)) return callback(p, id, value, reason);
                // zig-audit: acknowledge align_cast
                // reason: The retired implementation retained the original naturally aligned concrete context pointer.
                // zig-audit: acknowledge ptr_cast
                // reason: Restore the paired Context type only for this implementation’s non-null cleanup callback.
                callback(p, id, value, @as(Context, @ptrCast(@alignCast(raw.?))), reason);
            }
        }.destroy;
    }

    fn newLive(peer: *Peer, iface: *const protocol.Interface, version: u32, implementation: Implementation) !Live {
        std.debug.assert(version > 0 and version <= iface.version);
        const stamp = try peer.sequence.?.nextResource();
        return .{
            .resource = .{ .interface = iface, .version = version, .stamp = stamp },
            .implementation = implementation,
        };
    }

    fn install(peer: *Peer, id: Id, iface: *const protocol.Interface, version: u32, implementation: Implementation) !void {
        std.debug.assert(!id.isServer());
        try peer.admissionFault(iface);
        const index = @backingInt(id);
        if (index >= peer.client_resources.items.len) {
            const additional = @as(usize, index) + 1 - peer.client_resources.items.len;
            try protocol.bounded.reserve(&peer.client_resources, peer.allocator.?, additional, peer.limits.client_objects);
            @memset(peer.client_resources.addManyAsSliceAssumeCapacity(additional), .vacant);
        }
        const slot = &peer.client_resources.items[index];
        std.debug.assert(slot.* == .vacant);
        slot.* = .{ .live = try peer.newLive(iface, version, implementation) };
    }

    // zig-audit: acknowledge anytype
    // reason: The typed resource implementation borrows the caller’s concrete pointer or null.
    // zig-audit: acknowledge anytype
    // reason: Instantiate the concrete generated-interface callback record before installing the local slot.
    fn installResource(peer: *Peer, id: Id, comptime T: type, version: u32, context: anytype, comptime callbacks: anytype) !void {
        try peer.install(id, &T.interface, version, Implementation.init(T, context, callbacks));
    }

    /// Admit a client-created wire ID after the protocol role validates its
    /// request. A non-null context is an exclusively borrowed stable pointer.
    // zig-audit: acknowledge anytype
    // reason: The caller supplies a stable typed context for a validated client-created resource.
    // zig-audit: acknowledge anytype
    // reason: The comptime request and optional cleanup callback record belongs to the actual generated interface.
    pub fn admitResource(peer: *Peer, id: Id, comptime T: type, version: u32, context: anytype, comptime callbacks: anytype) !bool {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (!peer.dispatching) return error.NoRequest;
        if (!try peer.validateNew(id)) return false;
        if (version == 0 or version > T.interface.version) return error.InvalidVersion;
        try peer.installResource(id, T, version, context, callbacks);
        return true;
    }

    fn reserveRegistryEvent(peer: *Peer, opcode: u16, args: []const protocol.Arg) !void {
        const size = try wire.encodedSize(core.registry.events[opcode].args, args);
        var count: usize = 0;
        for (peer.client_resources.items) |slot| {
            if (slot == .live and slot.live.resource.interface == &wl.Registry.interface) count += 1;
        }
        try peer.reserveOutput(std.math.mul(usize, size, count) catch return error.OutputCapacity);
    }

    fn emitRegistryEvent(peer: *Peer, opcode: u16, args: []const protocol.Arg) !void {
        for (peer.client_resources.items, 0..) |slot, index| {
            if (slot == .live and slot.live.resource.interface == &wl.Registry.interface)
                try peer.emit(@fromBackingInt(@as(u32, @intCast(index))), &core.registry, opcode, args);
        }
    }

    /// Register a never-reused global name and announce it to all currently
    /// live registries. A bind installs the negotiated resource before the
    /// optional bound callback. The context remains caller-owned.
    pub fn registerGlobal(peer: *Peer, global: Global) !void {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (peer.dispatching) return error.Reentrant;
        if (global.name <= peer.highest_global_name or global.version == 0 or global.version > global.interface.version) return error.InvalidGlobal;
        if (!peer.permitsGlobal(global)) return error.GlobalHidden;
        if (peer.globals.items.len == peer.limits.globals) return error.GlobalLimit;
        const args: []const protocol.Arg = &.{ .{ .uint = global.name }, .{ .string = global.interface.name }, .{ .uint = global.version } };
        try peer.reserveRegistryEvent(0, args);
        try protocol.bounded.reserve(&peer.globals, peer.allocator.?, 1, peer.limits.globals);
        peer.globals.appendAssumeCapacity(.{ .global = global });
        peer.highest_global_name = global.name;
        try peer.emitRegistryEvent(0, args);
    }

    /// Remove the announcement, not the bind target. The protocol owner
    /// still handles already queued binds and inert bound objects; its
    /// context must remain valid. No global name is ever recycled.
    pub fn withdrawGlobal(peer: *Peer, name: u32) !void {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (peer.dispatching) return error.Reentrant;
        const announcement = for (peer.globals.items) |*candidate| {
            if (candidate.global.name == name and !candidate.removed) break candidate;
        } else return error.InvalidGlobal;
        const args: []const protocol.Arg = &.{.{ .uint = name }};
        try peer.reserveRegistryEvent(1, args);
        announcement.removed = true;
        try peer.emitRegistryEvent(1, args);
    }

    /// Observe whether the named global announcement remains active.
    pub fn globalAvailable(peer: *const Peer, name: u32) bool {
        for (peer.globals.items) |announcement| {
            if (announcement.global.name == name) return !announcement.removed;
        }
        return false;
    }

    /// Caller must establish that no further bind may arrive (e.g. all
    /// relevant clients have disconnected or acknowledged the withdrawal).
    /// Already bound resources remain separately owned by their callbacks.
    pub fn destroyGlobal(peer: *Peer, name: u32) !void {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (peer.dispatching) return error.Reentrant;
        for (peer.globals.items, 0..) |announcement, index| {
            if (announcement.global.name != name) continue;
            if (!announcement.removed) return error.GlobalStillActive;
            // zig-audit: acknowledge discard
            // reason: The withdrawn announcement is no longer a bind target; its borrowed context remains the caller’s responsibility.
            _ = peer.globals.orderedRemove(index);
            return;
        }
        return error.InvalidGlobal;
    }

    /// Allow descriptor-bearing client requests for a configured consumer.
    /// This is explicit because descriptors can precede their request bytes.
    pub fn permitRequestDescriptors(peer: *Peer) !void {
        if (peer.fd < 0 or peer.terminal) return error.ConnectionClosed;
        if (peer.registry_started or peer.dispatching) return error.RegistryStarted;
        peer.allow_request_fds = true;
    }

    /// Transfer one exact descriptor from the current request to its owner.
    /// All unclaimed descriptors are retired when the request returns.
    pub fn takeFd(peer: *Peer, fd: Fd) !Fd {
        if (!peer.dispatching or fd < 0 or peer.terminal) return error.InvalidDescriptor;
        for (peer.incoming_fds[0..peer.active_fd_count]) |*slot| {
            if (slot.* != fd) continue;
            slot.* = -1;
            return fd;
        }
        return error.InvalidDescriptor;
    }

    fn finishRequestFds(peer: *Peer, count: usize) void {
        for (peer.incoming_fds[0..count]) |fd| if (fd >= 0) {
            // zig-audit: acknowledge discard
            // reason: Retire each request descriptor that was not taken by the typed handler.
            _ = linux.close(fd);
        };
        peer.incoming_fd_count -= count;
        std.mem.copyForwards(Fd, peer.incoming_fds[0..peer.incoming_fd_count], peer.incoming_fds[count..][0..peer.incoming_fd_count]);
    }

    // zig-audit: acknowledge anyopaque
    // reason: Outgoing descriptor preparation supplies the exact stable Peer as its custody callback context.
    fn claimedDescriptor(context: *anyopaque, fd: Fd) bool {
        // zig-audit: acknowledge align_cast
        // reason: The installed custody callback context is the naturally aligned original Peer address.
        // zig-audit: acknowledge ptr_cast
        // reason: Only the paired custody predicate restores the concrete Peer type.
        const peer: *Peer = @ptrCast(@alignCast(context));
        if (std.mem.indexOfScalar(Fd, peer.incoming_fds[0..peer.incoming_fd_count], fd) != null or
            std.mem.indexOfScalar(Fd, peer.outgoing_fds.items[peer.outgoing_fd_head..], fd) != null) return true;
        return false;
    }

    /// Preflight an exact synchronous cohort of descriptor-free child
    /// introductions and events. The caller owns payload validation and must
    /// publish the cohort without yielding or invoking unrelated producers.
    /// This reserves storage, not IDs, and publishes no event or occurrence.
    pub fn reserveIntroductions(peer: *Peer, introductions: []const Introduction, outgoing_bytes: usize) !void {
        if (!peer.connected()) return error.ConnectionClosed;
        var count: usize = 0;
        for (introductions) |entry| {
            count = std.math.add(usize, count, entry.count) catch return error.ServerObjectLimit;
            if (comptime testing_build) {
                if (peer.test_admission_fault) |*fault| {
                    if (protocol.request.interfaceMatches(fault.interface, entry.interface)) {
                        if (fault.remaining <= entry.count) {
                            peer.test_admission_fault = null;
                            return error.OutOfMemory;
                        }
                        // The actual synchronous cohort consumes the preflight count.
                        fault.remaining -= entry.count;
                    }
                }
            }
        }
        var vacant: usize = 0;
        for (peer.server_resources.items) |slot| if (slot == .vacant) {
            vacant += 1;
        };
        const additional = count -| vacant;
        if (additional > peer.limits.server_objects - peer.server_resources.items.len) return error.ServerObjectLimit;
        if (count > std.math.maxInt(u64) - peer.sequence.?.last_resource) return error.ResourceIdentityExhausted;
        try protocol.bounded.reserve(&peer.server_resources, peer.allocator.?, additional, peer.limits.server_objects);
        try peer.reserveOutput(outgoing_bytes);
    }

    /// Introduce one server-created child in the event that publishes it.
    /// No externally visible reservation, no sparse ID, and no ownership
    /// transfer if the event cannot be queued.
    // zig-audit: acknowledge anytype
    // reason: The independent server-created child borrows a concrete typed caller context or null.
    // zig-audit: acknowledge anytype
    // reason: The typed child’s request and cleanup callback record is coupled to its atomic introduction event.
    pub fn introduce(peer: *Peer, parent: protocol.Handle, iface: *const protocol.Interface, opcode: u16, comptime T: type, context: anytype, comptime callbacks: anytype, args: []const protocol.request.Arg) !protocol.Handle {
        const live = peer.resource(parent.id) orelse return error.InvalidResource;
        if (peer.terminal or live.stamp != parent.stamp or !protocol.request.interfaceMatches(live.interface, iface)) return error.InvalidResource;
        if (opcode >= live.interface.events.len or live.interface.events[opcode].since > live.version) return error.InvalidOpcode;
        const spec = live.interface.events[opcode];
        if (spec.args.len != args.len + 1 or spec.args.len > wire.max_args) return error.InvalidArgument;
        var position: ?usize = null;
        for (spec.args, 0..) |arg, i| {
            if (arg.kind != .new_id) continue;
            if (position != null or !protocol.request.interfaceMatches(&T.interface, arg.interface orelse return error.InvalidResource))
                return error.InvalidResource;
            position = i;
        }
        const at = position orelse return error.InvalidArgument;
        const index = for (peer.server_resources.items, 0..) |slot, i| {
            if (slot == .vacant) break i;
        } else grow: {
            if (peer.server_resources.items.len == peer.limits.server_objects) return error.ServerObjectLimit;
            try protocol.bounded.reserve(&peer.server_resources, peer.allocator.?, 1, peer.limits.server_objects);
            const next = peer.server_resources.items.len;
            peer.server_resources.appendAssumeCapacity(.vacant);
            break :grow next;
        };
        const child = try peer.newLive(&T.interface, @min(live.version, T.interface.version), Implementation.init(T, context, callbacks));
        const handle: protocol.Handle = .{ .id = @fromBackingInt(Id.server_start + @as(u32, @intCast(index))), .stamp = child.resource.stamp };
        peer.server_resources.items[index] = .{ .reserved = child };
        errdefer peer.server_resources.items[index] = .vacant;
        var values: [wire.max_args]protocol.request.Arg = undefined;
        @memcpy(values[0..at], args[0..at]);
        values[at] = .{ .new_id = handle };
        @memcpy(values[at + 1 .. spec.args.len], args[at..]);
        try peer.sendEvent(parent, iface, opcode, values[0..spec.args.len]);
        return handle;
    }

    /// Queue an event for the exact still-live occurrence. Descriptor
    /// authority transfers only after the entire event is admitted. A new
    /// server ID is only valid when reserved by introduce for this event.
    pub fn sendEvent(peer: *Peer, receiver: protocol.Handle, iface: *const protocol.Interface, opcode: u16, args: []const protocol.request.Arg) !void {
        const id = receiver.id;
        const live = peer.resource(id) orelse return error.InvalidResource;
        if (live.stamp != receiver.stamp or peer.terminal or !protocol.request.interfaceMatches(live.interface, iface)) return error.InvalidResource;
        if (opcode >= live.interface.events.len or live.interface.events[opcode].since > live.version) return error.InvalidOpcode;
        const spec = live.interface.events[opcode];
        if (spec.args.len != args.len or args.len > wire.max_args) return error.InvalidArgument;
        const fd_count = spec.fdCount();
        if (fd_count > wire.max_fds_out) return error.OutputCapacity;
        var wire_args: [wire.max_args]protocol.Arg = undefined;
        var sources: [wire.max_fds_out]protocol.SendFd = undefined;
        var next_fd: usize = 0;
        var introduced: ?usize = null;
        for (spec.args, args, wire_args[0..args.len]) |arg_spec, arg, *value| {
            if (arg_spec.kind != std.meta.activeTag(arg)) return error.InvalidArgument;
            value.* = switch (arg) {
                .int => |v| .{ .int = v },
                .uint => |v| .{ .uint = v },
                .fixed => |v| .{ .fixed = v },
                .string => |v| .{ .string = v },
                .array => |v| .{ .array = v },
                .object => |handle| blk: {
                    if (handle.id == .null) {
                        if (handle.stamp != 0 or !arg_spec.nullable) return error.InvalidResource;
                    } else {
                        const target_resource = peer.eventTarget(handle) orelse return error.InvalidResource;
                        if (arg_spec.interface) |expected| if (!protocol.request.interfaceMatches(target_resource.interface, expected))
                            return error.InvalidResource;
                    }
                    break :blk .{ .object = handle.id };
                },
                .new_id => |handle| blk: {
                    if (introduced != null or !handle.id.isServer()) return error.InvalidResource;
                    const slot = peer.resourceSlot(handle.id) orelse return error.InvalidResource;
                    const index = @backingInt(handle.id) - Id.server_start;
                    const child = switch (slot.*) {
                        .reserved => |reserved| reserved.resource,
                        else => return error.InvalidResource,
                    };
                    if (child.stamp != handle.stamp or
                        !protocol.request.interfaceMatches(child.interface, arg_spec.interface orelse return error.InvalidResource) or
                        child.version != @min(live.version, child.interface.version)) return error.InvalidResource;
                    introduced = index;
                    break :blk .{ .new_id = handle.id };
                },
                .fd => |source| blk: {
                    sources[next_fd] = source;
                    next_fd += 1;
                    break :blk .{ .fd = source.number() };
                },
            };
        }
        const size = try wire.encodedSize(spec.args, wire_args[0..args.len]);
        const deletion_bytes: usize = if (spec.destructor and !id.isServer()) wire.header_size + 4 else 0;
        try peer.reserveOutput(@as(usize, size) + deletion_bytes);
        try peer.reserveDescriptors(next_fd);
        var ops = socket.fd_ops;
        ops.protected_fd = peer.fd;
        ops.claimed = claimedDescriptor;
        ops.claim_context = peer;
        var prepared: [wire.max_fds_out]Fd = undefined;
        try protocol.send_fd.prepare(ops, sources[0..next_fd], prepared[0..next_fd]);
        peer.outgoing_fds.appendSliceAssumeCapacity(prepared[0..next_fd]);
        protocol.send_fd.commitMoves(sources[0..next_fd]);
        wire.encode(peer.outgoing.addManyAsSliceAssumeCapacity(size), id, opcode, wire_args[0..args.len]);
        if (next_fd != 0) peer.outgoing_marks.appendAssumeCapacity(.{ .end = peer.outgoing.items.len, .fds = peer.outgoing_fds.items.len });
        peer.trace(.{ .event = .{ .receiver = id, .interface = iface, .opcode = opcode, .args = wire_args[0..args.len] } });
        if (introduced) |index| {
            const child = peer.server_resources.items[index].reserved;
            peer.server_resources.items[index] = .{ .live = child };
        }
        if (spec.destructor) try peer.retire(id);
    }

    /// Retire the exact live occurrence only through authorized destructor or callback retirement.
    pub fn retireResource(peer: *Peer, id: Id, stamp: u64) !void {
        const live = peer.resource(id) orelse return error.InvalidResource;
        if (id == .display or live.stamp != stamp or peer.terminal) return error.InvalidResource;
        // Client-visible resources retire on a destructor request/event,
        // except an explicitly cancelled wl_callback.
        const authorized = if (peer.active_destructor) |active| active.id == id and active.stamp == stamp else false;
        if (!authorized and (id.isServer() or !protocol.request.interfaceMatches(live.interface, &core.callback)))
            return error.NotDestructor;
        try peer.retire(id);
    }

    fn retire(peer: *Peer, id: Id) !void {
        const live = peer.liveResource(id) orelse return error.InvalidResource;
        const deletion_bytes: usize = if (id.isServer()) 0 else wire.header_size + 4;
        // Reserve the terminal ID message before committing semantic retirement.
        // Other reentrant events cannot consume this space.
        if (deletion_bytes != 0) try peer.reserveOutput(deletion_bytes);
        peer.reserved_output += deletion_bytes;
        var retirement: Retirement = .{ .previous = peer.retirement, .id = id, .resource = live.resource };
        peer.retirement = &retirement;
        peer.resourceSlot(id).?.* = .retiring;
        peer.trace(.{ .retired = .{ .handle = .{ .id = id, .stamp = live.resource.stamp }, .reason = .retired } });
        if (live.implementation.destroy) |destroy| destroy(peer, id, live.resource, live.implementation.context, .retired);
        peer.retirement = retirement.previous;
        peer.reserved_output -= deletion_bytes;
        if (deletion_bytes != 0) {
            // Exactly ordered after role cleanup, including terminal focus leave.
            try peer.emit(.display, &core.display, core.display_event.delete_id, &.{.{ .uint = @backingInt(id) }});
        } else if (!peer.writable()) {
            peer.resourceSlot(id).?.* = .vacant;
        }
    }

    /// Consume one complete request at a time. Incomplete messages retain
    /// their prefix; no request becomes an object before schema validation.
    fn dispatch(peer: *Peer) !void {
        while (!peer.writable() and !peer.terminal and peer.incoming_len >= wire.header_size) {
            const h = wire.Header.decode(peer.incoming[0..wire.header_size]);
            if (h.size < wire.header_size or h.size > wire.max_message_size or h.size % 4 != 0)
                return peer.refuse(.display, 1, "invalid message size");
            if (peer.incoming_len < h.size) return;
            const live = peer.liveResource(h.object) orelse return peer.refuse(.display, 0, "unknown object");
            const admitted = live.resource;
            const iface = admitted.interface;
            if (h.opcode >= iface.requests.len or iface.requests[h.opcode].since > admitted.version)
                return peer.refuse(.display, 1, "unsupported request");
            const spec = iface.requests[h.opcode];
            const fd_count = spec.fdCount();
            if (peer.incoming_fd_count < fd_count) {
                if (peer.incoming_len == peer.incoming.len) return peer.refuse(h.object, 1, "missing descriptor");
                return;
            }
            const payload = peer.incoming[wire.header_size..h.size];
            const fds = peer.incoming_fds[0..fd_count];
            var storage: [wire.max_args]protocol.Arg = undefined;
            const args = storage[0..spec.args.len];
            wire.decodeArgs(payload, spec.args, fds, args) catch return peer.refuse(h.object, 1, "invalid arguments");
            // Ordinary object references must name a live object of the
            // declared interface before the semantic handler can run.
            for (args, spec.args) |arg, arg_spec| switch (arg) {
                .object => |id| {
                    if (id == .null) continue;
                    const target = peer.resource(id) orelse return peer.refuse(h.object, 0, "unknown object argument");
                    if (arg_spec.interface) |expected| if (!protocol.request.interfaceMatches(target.interface, expected))
                        return peer.refuse(h.object, 0, "wrong object interface");
                },
                .new_id => |id| if (!try peer.validateNew(id)) return,
                else => {},
            };
            {
                peer.dispatching = true;
                peer.active_fd_count = fd_count;
                peer.active_destructor = if (spec.destructor) .{ .id = h.object, .stamp = admitted.stamp } else null;
                defer {
                    peer.dispatching = false;
                    peer.active_fd_count = 0;
                    peer.active_destructor = null;
                }
                live.implementation.handler(peer, h.object, h.opcode, args, live.implementation.context) catch |err| switch (err) {
                    error.OutOfMemory => return peer.refuse(.display, 2, "out of memory"),
                    else => return err,
                };
            }
            if (!peer.terminal) peer.finishRequestFds(fd_count);
            peer.incoming_len -= h.size;
            std.mem.copyForwards(u8, peer.incoming[0..peer.incoming_len], peer.incoming[h.size..][0..peer.incoming_len]);
        }
    }

    fn displayRequest(peer: *Peer, _: Id, request: wl.Display.Request) !void {
        switch (request) {
            .sync => |sync| {
                const id = sync.callback;
                if (try peer.admitResource(id, wl.Callback, 1, null, .{ .request = callbackRequest })) {
                    try peer.emit(id, &core.callback, 0, &.{.{ .uint = peer.sequence.?.nextSerial() }});
                    try peer.retire(id);
                }
            },
            .get_registry => |registry| {
                const id = registry.registry;
                if (try peer.admitResource(id, wl.Registry, 1, null, .{ .request = registryRequest })) {
                    peer.registry_started = true;
                    for (peer.globals.items) |announcement| {
                        const global = announcement.global;
                        if (announcement.removed or !peer.permitsGlobal(global)) continue;
                        try peer.emit(id, &core.registry, 0, &.{ .{ .uint = global.name }, .{ .string = global.interface.name }, .{ .uint = global.version } });
                    }
                }
            },
        }
    }

    fn callbackRequest(_: *Peer, _: Id, _: wl.Callback.Request) !void {
        return error.InvalidOpcode;
    }

    fn registryRequest(peer: *Peer, object: Id, request: wl.Registry.Request) !void {
        const bind = request.bind;
        const global = for (peer.globals.items) |candidate| {
            if (candidate.global.name == bind.name and std.mem.eql(u8, candidate.global.interface.name, bind.id.interface)) break candidate.global;
        } else return peer.refuse(object, 0, "unknown global or version");
        if (!peer.permitsGlobal(global) or bind.id.version == 0 or bind.id.version > global.version) return peer.refuse(object, 0, "unknown global or version");
        const id = bind.id.id;
        if (!try peer.validateNew(id)) return;
        try peer.install(id, global.interface, bind.id.version, global.implementation);
        if (global.bound) |bound| try bound(peer, id, bind.id.version, global.implementation.context);
    }

    fn fixesRequest(peer: *Peer, object: Id, request: wl.Fixes.Request) !void {
        switch (request) {
            .destroy => try peer.retire(object),
            .destroy_registry => |destroy| {
                const registry = peer.resource(destroy.registry) orelse return peer.refuse(object, 0, "unknown registry");
                if (registry.interface != &wl.Registry.interface) return peer.refuse(object, 0, "unknown registry");
                try peer.retire(destroy.registry);
            },
            // zig-audit: acknowledge unreachable
            // reason: Generated wl.Fixes.Request exposes only destroy and destroy_registry; typed conversion rejects unknown opcodes before this switch.
            else => unreachable,
        }
    }
};
