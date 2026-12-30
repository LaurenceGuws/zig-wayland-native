//! Shared checked request admission, before either transport publishes.
//! Backends resolve their own exact occurrences and retain wire/ABI
//! conversion and descriptor acquisition authority.
const std = @import("std");
const wire = @import("wire.zig");
const Interface = @import("Interface.zig");
const Handle = @import("Handle.zig");
const bootstrap_interfaces = @import("core.zig");
const send_fd = @import("send_fd.zig");
const bounded = @import("bounded.zig");
const ObjectMap = @import("ObjectMap.zig");

/// Checked request preparation failures, before transport publication.
pub const Error = send_fd.Error || bounded.Error || ObjectMap.AllocError || wire.EncodeError || error{
    InvalidObject,
    InvalidOpcode,
    UnsupportedVersion,
    SessionFailed,
    IdentityExhausted,
};

/// Caller-provided request arguments with exact object handles and explicit descriptor ownership.
pub const Arg = union(Interface.Kind) {
    int: i32,
    uint: u32,
    fixed: wire.Fixed,
    string: ?[:0]const u8,
    object: Handle,
    new_id: Handle,
    array: []const u8,
    fd: send_fd.SendFd,
};

/// Resolved object interface and negotiated version supplied by the backend.
pub const Metadata = struct { interface: *const Interface, version: u32 };

/// Match exact interface identity, including the known generated bootstrap aliases.
pub fn interfaceMatches(actual: *const Interface, expected: *const Interface) bool {
    if (actual == expected) return true;
    // Existing bootstrap aliases, checked against the pinned core XML.
    return (actual == &bootstrap_interfaces.display or actual == &bootstrap_interfaces.registry or actual == &bootstrap_interfaces.callback or
        expected == &bootstrap_interfaces.display or expected == &bootstrap_interfaces.registry or expected == &bootstrap_interfaces.callback) and
        std.mem.eql(u8, actual.name, expected.name);
}

/// Specialize the checked request scratch representation to the signature and backend resolver.
pub fn Checked(comptime sig: Interface.Signature, comptime Resolver: type) type {
    const Ref = Resolver.Ref;
    return struct {
        receiver: if (Resolver.needs_refs) Ref else void,
        wire_args: [sig.args.len]wire.Arg,
        sources: [sig.fdCount()]send_fd.SendFd,
        refs: if (Resolver.needs_refs) [sig.args.len]?Ref else void,
        child: ?Ref,
        child_handle: if (Resolver.needs_refs) ?Handle else void,
        size: u16,
    };
}

/// Resolve exact live and reserved occurrences through backend-owned
/// lookup; all semantic checks precede any queue, proxy or FD mutation.
/// The optimizer can discard unused representation fields for each
/// specialized backend. No allocation, erased dispatch or extra table.
pub inline fn check(
    // zig-audit: acknowledge anytype
    // reason: The concrete transport resolver supplies its own exact occurrence references, lookup, and metadata without erased dispatch.
    resolver: anytype,
    object: Handle,
    comptime iface: *const Interface,
    comptime opcode: u16,
    args: []const Arg,
    out: *Checked(iface.requests[opcode], @TypeOf(resolver)),
) Error!void {
    const sig = comptime iface.requests[opcode];
    const needs_refs = @TypeOf(resolver).needs_refs;
    const receiver = try resolver.resolve(object, false);
    const meta = resolver.metadata(receiver);
    if (!interfaceMatches(meta.interface, iface)) return error.InvalidObject;
    if (meta.version < sig.since) return error.UnsupportedVersion;
    if (args.len != sig.args.len) return error.InvalidArgument;
    out.child = null;
    if (comptime needs_refs) {
        out.receiver = receiver;
        out.child_handle = null;
    }
    var fd_index: usize = 0;
    inline for (sig.args, 0..) |spec, i| {
        const arg = args[i];
        if (std.meta.activeTag(arg) != spec.kind) return error.InvalidArgument;
        out.wire_args[i] = switch (comptime spec.kind) {
            .object => blk: {
                if (arg.object.id == .null) {
                    if (!spec.nullable or arg.object.stamp != 0) return error.InvalidArgument;
                    if (comptime needs_refs) out.refs[i] = null;
                } else {
                    const ref = try resolver.resolve(arg.object, false);
                    if (spec.interface) |expected| {
                        if (!interfaceMatches(resolver.metadata(ref).interface, expected)) return error.InvalidObject;
                    }
                    if (comptime needs_refs) out.refs[i] = ref;
                }
                break :blk .{ .object = arg.object.id };
            },
            .new_id => blk: {
                if (out.child != null or arg.new_id.id.isServer()) return error.InvalidArgument;
                const child = try resolver.resolve(arg.new_id, true);
                const child_meta = resolver.metadata(child);
                if (comptime spec.interface != null) {
                    const expected = spec.interface.?;
                    if (!interfaceMatches(child_meta.interface, expected) or
                        child_meta.version != @min(meta.version, expected.version)) return error.InvalidObject;
                } else {
                    if (comptime i < 2) return error.InvalidArgument;
                    if (std.meta.activeTag(args[i - 2]) != .string or std.meta.activeTag(args[i - 1]) != .uint or
                        !std.mem.eql(u8, args[i - 2].string orelse return error.InvalidArgument, child_meta.interface.name) or
                        args[i - 1].uint != child_meta.version) return error.InvalidArgument;
                }
                out.child = child;
                if (comptime needs_refs) out.child_handle = arg.new_id;
                break :blk .{ .new_id = arg.new_id.id };
            },
            .fd => blk: {
                out.sources[fd_index] = arg.fd;
                fd_index += 1;
                break :blk .{ .fd = 0 };
            },
            else => @unionInit(wire.Arg, @tagName(spec.kind), @field(arg, @tagName(spec.kind))),
        };
    }
    out.size = try wire.encodedSize(sig.args, &out.wire_args);
    if (sig.fdCount() > wire.max_fds_out) return error.MessageTooLarge;
}
