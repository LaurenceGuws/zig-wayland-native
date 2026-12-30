// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Writes Zig bindings for a set of protocols.
//!
//! Interfaces are grouped by the prefix before the first underscore of their
//! name, so `wl_surface` becomes `wl.Surface` and `xdg_toplevel` becomes
//! `xdg.Toplevel`, whichever protocol file they came from. Each one is a
//! struct holding an object id, with:
//!
//! - `interface`, the `protocol.Interface` describing it on the wire;
//! - a type for each of its enums -- an exhaustive-looking but open
//!   `enum(u32)`, or a `packed struct(u32)` of flags for a bitfield;
//! - `Event`, a tagged union of everything the compositor can send it, with
//!   a `decode` that makes one from a `protocol.Message`;
//! - `Request`, a tagged union decoding client requests for a server;
//! - a method per request, which queues it through a checked backend request borrow. One that
//!   creates an object returns it, typed.
//!
//! Nothing generated does any I/O, so the bindings import only `protocol`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const model = @import("model.zig");
const wire_max_args = 32;

/// Allocation or invalid generated-protocol input.
pub const Error = Allocator.Error || error{
    /// The protocols cannot be rendered as given -- a `new_id` naming an
    /// interface none of them define, say. `Diagnostic.message` says what.
    InvalidProtocol,
};

/// The same bounded diagnostic storage accepted by the parser.
pub const Diagnostic = @import("parse.zig").Diagnostic;

/// Renders `protocols` into one Zig source file, formatted as `zig fmt`
/// would. The result is allocated from `gpa`.
pub fn render(gpa: Allocator, protocols: []const model.Protocol, diagnostic: ?*Diagnostic) Error![:0]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: Writer.Allocating = .init(arena);
    var r: Renderer = .{
        .arena = arena,
        .w = &out.writer,
        .diagnostic = diagnostic,
        .interfaces = .empty,
        .namespaces = .empty,
    };
    r.index(protocols) catch |e| return Renderer.propagate(e);
    r.file(protocols) catch |e| return Renderer.propagate(e);

    const source = try arena.dupeSentinel(u8, out.written(), 0);
    var tree = try std.zig.Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        // The generator itself is wrong. Say where, so it can be fixed.
        var msg: Writer.Allocating = .init(arena);
        // zig-audit: acknowledge empty_catch
        // reason: Even if allocated detail fails, report the generated parse error and its line.
        tree.renderError(tree.errors[0], &msg.writer) catch {};
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        return r.fail("the generated code does not parse, at line {d}: {s}", .{ loc.line + 1, msg.written() });
    }
    const formatted = try tree.renderAlloc(gpa);
    defer gpa.free(formatted);
    return gpa.dupeSentinel(u8, formatted, 0);
}

/// Where one interface ended up.
const Placement = struct {
    interface: *const model.Interface,
    /// `wl`
    namespace: []const u8,
    /// `Surface`
    type_name: []const u8,
    /// `wl.Surface`
    path: []const u8,
};

const Renderer = struct {
    arena: Allocator,
    w: *Writer,
    diagnostic: ?*Diagnostic,
    interfaces: std.StringArrayHashMapUnmanaged(Placement),
    /// Namespace name to the interfaces in it, in the order met.
    namespaces: std.StringArrayHashMapUnmanaged(std.ArrayList(*const Placement)),

    // zig-audit: acknowledge anytype
    // reason: The comptime diagnostic format determines its heterogeneous argument tuple.
    fn fail(r: *Renderer, comptime fmt: []const u8, args: anytype) Error {
        if (r.diagnostic) |d| d.set(fmt, args);
        return error.InvalidProtocol;
    }

    /// Writing to an allocating writer fails only when allocation does.
    // zig-audit: acknowledge anyerror
    // reason: Normalize inferred allocating-writer error sets at the public two-error boundary.
    fn propagate(e: anyerror) Error {
        return switch (e) {
            error.InvalidProtocol => error.InvalidProtocol,
            else => error.OutOfMemory,
        };
    }

    fn index(r: *Renderer, protocols: []const model.Protocol) !void {
        for (protocols) |*p| {
            for (p.interfaces) |*i| {
                const namespace, const rest = splitPrefix(i.name);
                const type_name = try camel(r.arena, rest, true);
                const gop = try r.interfaces.getOrPut(r.arena, i.name);
                if (gop.found_existing) return r.fail("interface {s} is defined twice", .{i.name});
                gop.value_ptr.* = .{
                    .interface = i,
                    .namespace = namespace,
                    .type_name = type_name,
                    .path = try std.fmt.allocPrint(r.arena, "{f}.{f}", .{ std.zig.fmtId(namespace), std.zig.fmtId(type_name) }),
                };
            }
        }
        for (r.interfaces.values()) |*placement| {
            const gop = try r.namespaces.getOrPut(r.arena, placement.namespace);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            for (gop.value_ptr.items) |other| {
                if (std.mem.eql(u8, other.type_name, placement.type_name))
                    return r.fail("interfaces {s} and {s} would both be {s}", .{ other.interface.name, placement.interface.name, placement.path });
            }
            try gop.value_ptr.append(r.arena, placement);
        }
        for (reserved_top) |name| {
            if (r.namespaces.contains(name)) return r.fail("an interface prefix is \"{s}\", which the generated file needs for itself", .{name});
        }
    }

    const reserved_top = [_][]const u8{"protocol"};

    fn file(r: *Renderer, protocols: []const model.Protocol) !void {
        const w = r.w;
        try w.writeAll("// Generated by the zig-wayland-native scanner. Do not edit.\n//\n// From:\n");
        for (protocols) |p| {
            try w.print("//   {s}", .{p.name});
            if (p.description.summary) |s| try w.print(" -- {s}", .{oneLine(s)});
            try w.writeAll("\n");
        }
        try w.writeAll("\nconst protocol = @import(\"protocol\");\n\n");
        for (r.namespaces.keys(), r.namespaces.values()) |namespace, members| {
            try w.print("pub const {f} = struct {{\n", .{std.zig.fmtId(namespace)});
            for (members.items) |placement| try r.interface(placement, members.items);
            try w.writeAll("};\n\n");
        }
        try w.writeAll(analyze_everything);
    }

    /// Zig analyses only what is referenced, so a binding nobody calls could
    /// fail to compile and nothing would say so. This walks every
    /// declaration, recursively, which is what a test binary built with the
    /// bindings as its root module runs. Everything it needs is local to the
    /// test, so it adds no name that a protocol's prefix could collide with.
    const analyze_everything =
        \\test "every binding is analyzed" {
        \\    const walk = struct {
        \\        fn walk(comptime T: type) void {
        \\            inline for (comptime @import("std").meta.declarations(T)) |name| {
        \\                if (@TypeOf(@field(T, name)) == type) {
        \\                    switch (@typeInfo(@field(T, name))) {
        \\                        .@"struct", .@"union", .@"enum" => walk(@field(T, name)),
        \\                        else => {},
        \\                    }
        \\                }
        \\                _ = &@field(T, name);
        \\            }
        \\        }
        \\    }.walk;
        \\    walk(@This());
        \\}
        \\
    ;

    /// The names a parameter or local may not take inside `placement`: every
    /// declaration in scope there, since Zig does not allow shadowing one.
    fn scopeNames(r: *Renderer, placement: *const Placement, siblings: []const *const Placement) !std.StringHashMapUnmanaged(void) {
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (reserved_top) |name| try names.put(r.arena, name, {});
        for (r.namespaces.keys()) |ns| try names.put(r.arena, ns, {});
        for (siblings) |s| try names.put(r.arena, s.type_name, {});
        for (placement.interface.requests) |m| try names.put(r.arena, try camel(r.arena, m.name, false), {});
        for (placement.interface.events) |m| try names.put(r.arena, try r.sendName(m), {});
        for (placement.interface.enums) |e| try names.put(r.arena, try r.enumTypeName(e), {});
        for ([_][]const u8{ "interface", "Event", "Request", "self", "session", "peer", "context", "callbacks", "created" }) |name| try names.put(r.arena, name, {});
        return names;
    }

    fn enumTypeName(r: *Renderer, e: model.Enum) ![]const u8 {
        const name = try camel(r.arena, e.name, true);
        if (std.mem.eql(u8, name, "Event")) return "EventEnum";
        if (std.mem.eql(u8, name, "Request")) return "RequestEnum";
        return name;
    }

    fn interface(r: *Renderer, placement: *const Placement, siblings: []const *const Placement) !void {
        const w = r.w;
        const i = placement.interface;
        try writeDoc(w, i.description, .{});
        try w.print("pub const {f} = struct {{\n", .{std.zig.fmtId(placement.type_name)});
        try w.writeAll("id: protocol.ObjectId,\nstamp: u64,\n\n");

        try w.print("pub const interface: protocol.Interface = .{{\n.name = \"{s}\",\n.version = {d},\n", .{ i.name, i.version });
        try w.writeAll(".requests = &.{\n");
        for (i.requests) |m| try r.signature(m, false);
        try w.writeAll("},\n.events = &.{\n");
        for (i.events) |m| try r.signature(m, true);
        try w.writeAll("},\n};\n\n");

        for (i.enums) |e| try r.@"enum"(e);

        const scope = try r.scopeNames(placement, siblings);
        try r.events(placement, i.*);
        try r.serverRequests(placement, i.*);
        for (i.requests, 0..) |m, opcode| try r.request(placement, m, @intCast(opcode), scope);
        for (i.events, 0..) |m, opcode| try r.sendEvent(placement, m, @intCast(opcode), scope);

        try w.writeAll("};\n\n");
    }

    fn signature(r: *Renderer, m: model.Message, is_event: bool) !void {
        const w = r.w;
        try w.print(".{{ .name = \"{s}\"", .{m.name});
        if (m.since != 1) try w.print(", .since = {d}", .{m.since});
        if (m.destructor) try w.writeAll(", .destructor = true");
        var count: usize = 0;
        if (m.args.len > 0) {
            try w.writeAll(", .args = &.{ ");
            for (m.args) |a| {
                if (a.type == .new_id and a.interface == null) {
                    if (is_event) return r.fail("event {s} creates an object without saying of what interface", .{m.name});
                    try w.writeAll(".{ .kind = .string }, .{ .kind = .uint }, .{ .kind = .new_id }, ");
                    count += 3;
                    continue;
                }
                count += 1;
                try w.print(".{{ .kind = .{t}", .{a.type});
                if (a.allow_null) try w.writeAll(", .nullable = true");
                if (a.interface) |name| {
                    if (r.interfaces.get(name)) |target| {
                        try w.print(", .interface = &{s}.interface", .{target.path});
                    } else if (a.type == .new_id) {
                        return r.fail("{s} creates a {s}, which none of the protocols given defines", .{ m.name, name });
                    }
                }
                try w.writeAll(" }, ");
            }
            try w.writeAll("}");
        }
        if (count > wire_max_args) return r.fail("{s} has {d} arguments, more than the {d} a message may", .{ m.name, count, wire_max_args });
        try w.writeAll(" },\n");
    }

    fn @"enum"(r: *Renderer, e: model.Enum) !void {
        const w = r.w;
        const type_name = try r.enumTypeName(e);
        try writeDoc(w, e.description, .{});
        if (e.bitfield) {
            try w.print("pub const {f} = packed struct(u32) {{\n", .{std.zig.fmtId(type_name)});
            var bit: u6 = 0;
            var padding_from: ?u6 = null;
            var fields: [32]?usize = @splat(null);
            for (e.entries, 0..) |entry, n| {
                if (entry.value != 0 and std.math.isPowerOfTwo(entry.value)) {
                    const b = std.math.log2_int(u32, entry.value);
                    if (fields[b] == null) fields[b] = n;
                }
            }
            while (bit < 32) : (bit += 1) {
                if (fields[bit]) |n| {
                    if (padding_from) |from| try w.print("_padding{d}: u{d} = 0,\n", .{ from, bit - from });
                    padding_from = null;
                    const entry = e.entries[n];
                    try writeDoc(w, entry.description, .{});
                    try w.print("{f}: bool = false,\n", .{std.zig.fmtId(entry.name)});
                } else if (padding_from == null) padding_from = bit;
            }
            if (padding_from) |from| try w.print("_padding{d}: u{d} = 0,\n", .{ from, 32 - @as(u32, from) });
            for (e.entries, 0..) |entry, n| {
                const is_field = entry.value != 0 and std.math.isPowerOfTwo(entry.value) and
                    fields[std.math.log2_int(u32, entry.value)] == n;
                if (is_field) continue;
                try writeDoc(w, entry.description, .{});
                try w.print("pub const {f}: {f} = @bitCast(@as(u32, {d}));\n", .{ std.zig.fmtId(entry.name), std.zig.fmtId(type_name), entry.value });
            }
        } else {
            try w.print("pub const {f} = enum(u32) {{\n", .{std.zig.fmtId(type_name)});
            for (e.entries, 0..) |entry, n| {
                if (firstWithValue(e, entry.value) != n) continue;
                try writeDoc(w, entry.description, .{});
                try w.print("{f} = {d},\n", .{ std.zig.fmtId(entry.name), entry.value });
            }
            try w.writeAll("_,\n");
            for (e.entries, 0..) |entry, n| {
                const first = firstWithValue(e, entry.value);
                if (first == n) continue;
                try writeDoc(w, entry.description, .{});
                try w.print("pub const {f}: {f} = .{f};\n", .{ std.zig.fmtId(entry.name), std.zig.fmtId(type_name), std.zig.fmtIdPU(e.entries[first].name) });
            }
        }
        try w.writeAll("};\n\n");
    }

    fn firstWithValue(e: model.Enum, value: u32) usize {
        for (e.entries, 0..) |entry, n| {
            if (entry.value == value) return n;
        }
        // zig-audit: acknowledge unreachable
        // reason: Both callers search for the value of an entry in this same enumerated slice.
        unreachable;
    }

    /// How an argument that names an enum is typed, if it can be: the enum
    /// may belong to an interface none of the given protocols define, and
    /// then the argument is simply an integer.
    const EnumRef = struct { path: []const u8, bitfield: bool };

    fn enumRef(r: *Renderer, placement: *const Placement, arg: model.Arg) !?EnumRef {
        const spec = arg.@"enum" orelse return null;
        const owner, const enum_name = if (std.mem.lastIndexOfScalar(u8, spec, '.')) |dot|
            .{ r.interfaces.getPtr(spec[0..dot]) orelse return null, spec[dot + 1 ..] }
        else
            .{ placement, spec };
        const e = owner.interface.findEnum(enum_name) orelse return null;
        return .{
            .path = try std.fmt.allocPrint(r.arena, "{s}.{f}", .{ owner.path, std.zig.fmtId(try r.enumTypeName(e.*)) }),
            .bitfield = e.bitfield,
        };
    }

    fn objectPath(r: *Renderer, arg: model.Arg) ?[]const u8 {
        const name = arg.interface orelse return null;
        const target = r.interfaces.get(name) orelse return null;
        return target.path;
    }

    /// The Zig type an argument has in an event, or as a request parameter.
    fn argType(r: *Renderer, placement: *const Placement, arg: model.Arg) ![]const u8 {
        if (try r.enumRef(placement, arg)) |e| return e.path;
        return switch (arg.type) {
            .int => "i32",
            .uint => "u32",
            .fixed => "protocol.Fixed",
            .string => if (arg.allow_null) "?[:0]const u8" else "[:0]const u8",
            .object, .new_id => if (r.objectPath(arg)) |path|
                (if (arg.allow_null and arg.type == .object) try std.fmt.allocPrint(r.arena, "?{s}", .{path}) else path)
            else
                (if (arg.allow_null and arg.type == .object) "?protocol.Handle" else "protocol.Handle"),
            .array => "[]const u8",
            .fd => "protocol.Fd",
        };
    }

    fn events(r: *Renderer, placement: *const Placement, i: model.Interface) !void {
        const w = r.w;
        try w.writeAll("/// Everything the compositor can send this object.\npub const Event = union(enum) {\n");
        for (i.events) |m| {
            try writeDoc(w, m.description, .{ .since = m.since, .deprecated_since = m.deprecated_since, .destructor = m.destructor, .args = m.args });
            try w.print("{f}: struct {{", .{std.zig.fmtId(m.name)});
            for (m.args) |a| {
                try w.print("{f}: {s},", .{ std.zig.fmtId(a.name), try r.argType(placement, a) });
            }
            try w.writeAll("},\n");
        }
        try w.writeAll(
            \\
            \\/// The typed form of an event the session has decoded for an
            \\/// object of this interface.
            \\pub fn decode(msg: protocol.Message) error{ InvalidOpcode, InvalidObject }!Event {
            \\
        );
        try w.print("if (!msg.matches(&{s}.interface)) return error.InvalidObject;\n", .{placement.path});
        try w.writeAll("return switch (msg.opcode) {\n");
        for (i.events, 0..) |m, opcode| {
            try w.print("{d} => .{{ .{f} = .{{", .{ opcode, std.zig.fmtId(m.name) });
            for (m.args, 0..) |a, n| {
                try w.print(" .{f} = ", .{std.zig.fmtId(a.name)});
                try r.decodeExpr(placement, a, n, false);
                try w.writeAll(",");
            }
            try w.writeAll(" } },\n");
        }
        try w.writeAll("else => error.InvalidOpcode,\n};\n}\n};\n\n");
    }

    /// Server requests carry wire IDs, not client-side occurrence stamps.
    /// The server must admit each ID against its own live resources before
    /// interpreting an object or taking ownership of a descriptor.
    fn serverRequests(r: *Renderer, placement: *const Placement, i: model.Interface) !void {
        const w = r.w;
        try w.writeAll("/// Everything a client may request on this object.\npub const Request = union(enum) {\n");
        for (i.requests) |m| {
            try writeDoc(w, m.description, .{ .since = m.since, .deprecated_since = m.deprecated_since, .destructor = m.destructor, .args = m.args });
            try w.print("{f}: struct {{", .{std.zig.fmtId(m.name)});
            for (m.args) |a| {
                const ty = switch (a.type) {
                    .object, .new_id => if (a.type == .new_id and a.interface == null)
                        "struct { interface: [:0]const u8, version: u32, id: protocol.ObjectId }"
                    else
                        "protocol.ObjectId",
                    else => try r.argType(placement, a),
                };
                try w.print("{f}: {s},", .{ std.zig.fmtId(a.name), ty });
            }
            try w.writeAll("},\n");
        }
        try w.writeAll(
            \\
            \\/// Decode one complete request payload against the negotiated version.
            \\/// Strings, arrays and descriptors remain borrowed from the caller;
            \\/// object IDs are wire values, not admitted server resources.
            \\pub fn decode(opcode: u16, version: u32, payload: []const u8, fds: []const protocol.Fd) (protocol.wire.DecodeError || error{ InvalidOpcode, UnsupportedVersion })!Request {
            \\
        );
        try w.print("const iface = &{s}.interface;\n", .{placement.path});
        try w.writeAll(
            \\if (opcode >= iface.requests.len) return error.InvalidOpcode;
            \\const spec = iface.requests[opcode];
            \\if (version == 0 or version > iface.version or spec.since > version) return error.UnsupportedVersion;
            \\var storage: [protocol.wire.max_args]protocol.Arg = undefined;
            \\const args = storage[0..spec.args.len];
            \\if (fds.len != spec.fdCount()) return error.InvalidMessage;
            \\try protocol.wire.decodeArgs(payload, spec.args, fds, args);
            \\return fromArgs(opcode, args);
            \\}
            \\
            \\/// Convert schema-decoded arguments without reading the message again.
            \\pub fn fromArgs(opcode: u16, args: []const protocol.Arg) error{ InvalidOpcode, InvalidMessage }!Request {
            \\
        );
        try w.print("const iface = &{s}.interface;\n", .{placement.path});
        try w.writeAll(
            \\if (opcode >= iface.requests.len) return error.InvalidOpcode;
            \\const spec = iface.requests[opcode];
            \\if (args.len != spec.args.len) return error.InvalidMessage;
            \\for (args, spec.args) |arg, expected| {
            \\    if (@import("std").meta.activeTag(arg) != expected.kind) return error.InvalidMessage;
            \\}
            \\return switch (opcode) {
            \\
        );
        for (i.requests, 0..) |m, opcode| {
            try w.print("{d} => .{{ .{f} = .{{", .{ opcode, std.zig.fmtId(m.name) });
            var n: usize = 0;
            for (m.args) |a| {
                try w.print(" .{f} = ", .{std.zig.fmtId(a.name)});
                if (a.type == .new_id and a.interface == null) {
                    try w.print(".{{ .interface = args[{d}].string.?, .version = args[{d}].uint, .id = args[{d}].new_id }}", .{ n, n + 1, n + 2 });
                    n += 3;
                } else {
                    try r.decodeExpr(placement, a, n, true);
                    n += 1;
                }
                try w.writeAll(",");
            }
            try w.writeAll(" } },\n");
        }
        try w.writeAll("else => error.InvalidOpcode,\n};\n}\n};\n\n");
    }

    fn decodeExpr(r: *Renderer, placement: *const Placement, a: model.Arg, n: usize, server: bool) !void {
        const w = r.w;
        const args = if (server) "args" else "msg.args";
        if (try r.enumRef(placement, a)) |e| {
            const raw = if (a.type == .int)
                try std.fmt.allocPrint(r.arena, "@as(u32, @bitCast({s}[{d}].int))", .{ args, n })
            else
                try std.fmt.allocPrint(r.arena, "{s}[{d}].uint", .{ args, n });
            if (e.bitfield) {
                try w.print("@bitCast({s})", .{raw});
            } else {
                try w.print("@fromBackingInt({s})", .{raw});
            }
            return;
        }
        switch (a.type) {
            .int, .uint, .fixed, .array, .fd => try w.print("{s}[{d}].{t}", .{ args, n, a.type }),
            .string => try w.print("{s}[{d}].string{s}", .{ args, n, if (a.allow_null) "" else ".?" }),
            .object => if (server)
                try w.print("args[{d}].object", .{n})
            else if (a.allow_null)
                try w.print("if (msg.args[{d}].object == .null) null else .{{ .id = msg.args[{d}].object, .stamp = msg.arg_stamps[{d}] }}", .{ n, n, n })
            else
                try w.print(".{{ .id = msg.args[{d}].object, .stamp = msg.arg_stamps[{d}] }}", .{ n, n }),
            .new_id => if (server)
                try w.print("args[{d}].new_id", .{n})
            else
                try w.print(".{{ .id = msg.args[{d}].new_id, .stamp = msg.arg_stamps[{d}] }}", .{ n, n }),
        }
    }

    fn sendName(r: *Renderer, m: model.Message) ![]const u8 {
        return std.fmt.allocPrint(r.arena, "send{s}", .{try camel(r.arena, m.name, true)});
    }

    /// The server sends ordinary events and atomically introduces new child
    /// resources through the same exact-occurrence interface check.
    fn sendEvent(r: *Renderer, placement: *const Placement, m: model.Message, opcode: u16, scope: std.StringHashMapUnmanaged(void)) !void {
        const w = r.w;
        var taken = try scope.clone(r.arena);
        var child: ?model.Arg = null;
        const names = try r.arena.alloc([]const u8, m.args.len);
        for (m.args, names) |a, *name| {
            name.* = try uniqueName(r.arena, &taken, a.name);
            if (a.type != .new_id) continue;
            if (child != null) return r.fail("event {s}.{s} creates more than one object", .{ placement.interface.name, m.name });
            child = a;
        }
        try writeDoc(w, m.description, .{ .since = m.since, .deprecated_since = m.deprecated_since, .destructor = m.destructor, .args = m.args });
        try w.print("pub fn {f}(self: {f}, peer: anytype", .{ std.zig.fmtId(try r.sendName(m)), std.zig.fmtId(placement.type_name) });
        if (child != null) try w.writeAll(", context: anytype, comptime callbacks: anytype");
        for (m.args, names) |a, name| {
            if (a.type == .new_id) continue;
            try w.print(", {f}: {s}", .{ std.zig.fmtId(name), if (a.type == .fd) "protocol.SendFd" else try r.argType(placement, a) });
        }
        if (child) |a| {
            const ty = r.objectPath(a).?;
            try w.print(") !{s} {{\nconst created = try peer.introduce(protocol.handle(self), &@This().interface, {d}, {s}, context, callbacks, &.{{", .{ ty, opcode, ty });
        } else {
            try w.print(") !void {{\ntry peer.sendEvent(protocol.handle(self), &@This().interface, {d}, &.{{", .{opcode});
        }
        for (m.args, names) |a, name| {
            if (a.type == .new_id) continue;
            try r.outgoingArg(placement, a, name);
        }
        try w.writeAll(" });\n");
        if (child != null) try w.writeAll("return .{ .id = created.id, .stamp = created.stamp };\n");
        try w.writeAll("}\n\n");
    }

    fn outgoingArg(r: *Renderer, placement: *const Placement, a: model.Arg, name: []const u8) !void {
        const w = r.w;
        const id = std.zig.fmtId(name);
        try w.writeAll(" ");
        if (try r.enumRef(placement, a)) |e| {
            const value = if (e.bitfield)
                try std.fmt.allocPrint(r.arena, "@as(u32, @bitCast({f}))", .{id})
            else
                try std.fmt.allocPrint(r.arena, "@backingInt({f})", .{id});
            if (a.type == .int) {
                try w.print(".{{ .int = @bitCast({s}) }},", .{value});
            } else {
                try w.print(".{{ .uint = {s} }},", .{value});
            }
            return;
        }
        switch (a.type) {
            .int, .uint, .fixed, .string, .array, .fd => try w.print(".{{ .{t} = {f} }},", .{ a.type, id }),
            .object => try w.print(".{{ .object = protocol.handle({f}) }},", .{id}),
            // zig-audit: acknowledge unreachable
            // reason: Both request and event emitters handle new_id before calling outgoingArg.
            .new_id => unreachable,
        }
    }

    fn request(r: *Renderer, placement: *const Placement, m: model.Message, opcode: u16, scope: std.StringHashMapUnmanaged(void)) !void {
        const w = r.w;
        var taken = try scope.clone(r.arena);

        // The object this request creates, if it creates one.
        var new_id: ?model.Arg = null;
        for (m.args) |a| {
            if (a.type != .new_id) continue;
            if (new_id != null) return r.fail("request {s}.{s} creates more than one object", .{ placement.interface.name, m.name });
            new_id = a;
        }

        // Parameter names, chosen so that none shadows a declaration.
        const names = try r.arena.alloc([]const u8, m.args.len);
        for (m.args, names) |a, *name| name.* = try uniqueName(r.arena, &taken, a.name);
        const bare_new_id = if (new_id) |a| a.interface == null else false;
        const type_param = if (bare_new_id) try uniqueName(r.arena, &taken, "T") else "";
        const version_param = if (bare_new_id) try uniqueName(r.arena, &taken, "version") else "";

        try writeDoc(w, m.description, .{ .since = m.since, .deprecated_since = m.deprecated_since, .destructor = m.destructor, .args = m.args });
        try w.print("pub fn {f}(self: {f}, session: anytype", .{ std.zig.fmtId(try camel(r.arena, m.name, false)), std.zig.fmtId(placement.type_name) });
        for (m.args, names) |a, name| {
            if (a.type == .new_id) {
                if (bare_new_id) try w.print(", comptime {s}: type, {s}: u32", .{ type_param, version_param });
                continue;
            }
            try w.print(", {f}: {s}", .{ std.zig.fmtId(name), if (a.type == .fd) "protocol.SendFd" else try r.argType(placement, a) });
        }
        const return_type = if (new_id) |a|
            (if (bare_new_id) type_param else r.objectPath(a).?)
        else
            "void";
        try w.print(") protocol.Session.RequestError!{s} {{\n", .{return_type});

        if (new_id) |a| {
            const name = names[indexOfArg(m, a)];
            if (bare_new_id) {
                try w.print("const {f} = try session.reserve(&{s}.interface, {s});\n", .{ std.zig.fmtId(name), type_param, version_param });
            } else {
                try w.print("const {f} = try session.reserveChild(protocol.handle(self), &{s}.interface);\n", .{ std.zig.fmtId(name), r.objectPath(a).? });
            }
            try w.print("errdefer session.abortReservation({f});\n", .{std.zig.fmtId(name)});
        }

        try w.print("try session.requestKnown(protocol.handle(self), &@This().interface, {d}, &.{{", .{opcode});
        for (m.args, names) |a, name| {
            if (a.type == .new_id) {
                const id = std.zig.fmtId(name);
                try w.writeAll(" ");
                if (bare_new_id)
                    try w.print(".{{ .string = {s}.interface.name }}, .{{ .uint = {s} }}, .{{ .new_id = {f} }},", .{ type_param, version_param, id })
                else
                    try w.print(".{{ .new_id = {f} }},", .{id});
            } else try r.outgoingArg(placement, a, name);
        }
        try w.writeAll(" });\n");
        if (new_id) |a| {
            const name = std.zig.fmtId(names[indexOfArg(m, a)]);
            try w.print("return .{{ .id = {f}.id, .stamp = {f}.stamp }};\n", .{ name, name });
        }
        try w.writeAll("}\n\n");
    }

    fn indexOfArg(m: model.Message, a: model.Arg) usize {
        for (m.args, 0..) |candidate, n| {
            if (candidate.name.ptr == a.name.ptr) return n;
        }
        // zig-audit: acknowledge unreachable
        // reason: The selected new_id argument is copied from this exact message argument slice.
        unreachable;
    }
};

fn uniqueName(arena: Allocator, taken: *std.StringHashMapUnmanaged(void), want: []const u8) ![]const u8 {
    var name = want;
    while (taken.contains(name)) name = try std.fmt.allocPrint(arena, "{s}_", .{name});
    try taken.put(arena, name, {});
    return name;
}

/// `xdg_toplevel` to `xdg` and `toplevel`. A name with no underscore is its
/// own namespace.
fn splitPrefix(name: []const u8) struct { []const u8, []const u8 } {
    const underscore = std.mem.findScalar(u8, name, '_') orelse return .{ name, name };
    return .{ name[0..underscore], name[underscore + 1 ..] };
}

/// `get_registry` to `getRegistry`, or with `upper` to `GetRegistry`.
fn camel(arena: Allocator, snake: []const u8, upper: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var capitalize = upper;
    for (snake) |c| {
        if (c == '_') {
            capitalize = true;
            continue;
        }
        try out.append(arena, if (capitalize) std.ascii.toUpper(c) else c);
        capitalize = false;
    }
    return out.items;
}

fn oneLine(s: []const u8) []const u8 {
    return std.mem.trim(u8, s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len], " \t\r");
}

const DocExtra = struct {
    since: u32 = 1,
    deprecated_since: ?u32 = null,
    destructor: bool = false,
    args: []const model.Arg = &.{},
};

/// A doc comment from a description: the summary as its first line, then the
/// text with its common indentation taken off, then whatever `extra` has to
/// say that the description does not.
fn writeDoc(w: *Writer, d: model.Description, extra: DocExtra) !void {
    var wrote = false;
    if (d.summary) |s| {
        try w.print("/// {s}\n", .{oneLine(s)});
        wrote = true;
    }
    if (d.text) |text| {
        var indent: usize = std.math.maxInt(usize);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (std.mem.trimEnd(u8, trimmed, " \t\r").len == 0) continue;
            indent = @min(indent, line.len - trimmed.len);
        }
        if (indent != std.math.maxInt(usize)) {
            if (wrote) try w.writeAll("///\n");
            wrote = true;
            // A run of blank lines becomes one, and only between two lines
            // that have something on them.
            var started = false;
            var blank = false;
            lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const body = std.mem.trimEnd(u8, if (line.len >= indent) line[indent..] else "", " \t\r");
                if (body.len == 0) {
                    blank = started;
                    continue;
                }
                if (blank) try w.writeAll("///\n");
                started = true;
                blank = false;
                try w.print("/// {s}\n", .{body});
            }
        }
    }
    var notes = false;
    for (extra.args) |a| {
        const summary = a.description.summary orelse continue;
        if (!notes) {
            if (wrote) try w.writeAll("///\n");
            notes = true;
            wrote = true;
        }
        try w.print("/// - `{s}`: {s}\n", .{ a.name, oneLine(summary) });
    }
    if (extra.since > 1 or extra.deprecated_since != null or extra.destructor) {
        if (wrote) try w.writeAll("///\n");
        if (extra.since > 1) try w.print("/// Since version {d}.\n", .{extra.since});
        if (extra.deprecated_since) |v| try w.print("/// Deprecated since version {d}.\n", .{v});
        if (extra.destructor) try w.writeAll("/// Destroys the object.\n");
    }
}

const testing = std.testing;
const parse = @import("parse.zig").parse;

fn renderXml(xml: []const u8) ![:0]u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{};
    const p = try parse(arena.allocator(), xml, &d);
    return render(testing.allocator, &.{p}, &d) catch |e| {
        std.debug.print("{s}\n", .{d.message()});
        return e;
    };
}

test "names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("getRegistry", try camel(arena.allocator(), "get_registry", false));
    try testing.expectEqualStrings("LinearDmabufV1", try camel(arena.allocator(), "linear_dmabuf_v1", true));
    try testing.expectEqualStrings("90", try camel(arena.allocator(), "90", true));
    const ns, const rest = splitPrefix("zwp_linear_dmabuf_v1");
    try testing.expectEqualStrings("zwp", ns);
    try testing.expectEqualStrings("linear_dmabuf_v1", rest);
}

test "a small protocol renders as expected" {
    const source = try renderXml(
        \\<protocol name="test">
        \\  <interface name="tst_thing" version="2">
        \\    <description summary="a thing">
        \\      First line.
        \\
        \\        Indented.
        \\    </description>
        \\    <request name="make_child">
        \\      <arg name="id" type="new_id" interface="tst_thing" summary="the new thing"/>
        \\      <arg name="mode" type="uint" enum="mode"/>
        \\      <arg name="other" type="object" interface="tst_thing" allow-null="true"/>
        \\    </request>
        \\    <request name="destroy" type="destructor" since="2"/>
        \\    <event name="error">
        \\      <arg name="flags" type="uint" enum="flags"/>
        \\      <arg name="make_child" type="string" allow-null="true"/>
        \\    </event>
        \\    <enum name="mode">
        \\      <entry name="90" value="0"/>
        \\      <entry name="also_90" value="0"/>
        \\    </enum>
        \\    <enum name="flags" bitfield="true">
        \\      <entry name="none" value="0"/>
        \\      <entry name="a" value="1"/>
        \\      <entry name="c" value="4"/>
        \\      <entry name="both" value="5"/>
        \\    </enum>
        \\  </interface>
        \\</protocol>
    );
    defer testing.allocator.free(source);
    try testing.expectEqualStrings(
        \\// Generated by the zig-wayland-native scanner. Do not edit.
        \\//
        \\// From:
        \\//   test
        \\
        \\const protocol = @import("protocol");
        \\
        \\pub const tst = struct {
        \\    /// a thing
        \\    ///
        \\    /// First line.
        \\    ///
        \\    ///   Indented.
        \\    pub const Thing = struct {
        \\        id: protocol.ObjectId,
        \\        stamp: u64,
        \\
        \\        pub const interface: protocol.Interface = .{
        \\            .name = "tst_thing",
        \\            .version = 2,
        \\            .requests = &.{
        \\                .{ .name = "make_child", .args = &.{
        \\                    .{ .kind = .new_id, .interface = &tst.Thing.interface },
        \\                    .{ .kind = .uint },
        \\                    .{ .kind = .object, .nullable = true, .interface = &tst.Thing.interface },
        \\                } },
        \\                .{ .name = "destroy", .since = 2, .destructor = true },
        \\            },
        \\            .events = &.{
        \\                .{ .name = "error", .args = &.{
        \\                    .{ .kind = .uint },
        \\                    .{ .kind = .string, .nullable = true },
        \\                } },
        \\            },
        \\        };
        \\
        \\        pub const Mode = enum(u32) {
        \\            @"90" = 0,
        \\            _,
        \\            pub const also_90: Mode = .@"90";
        \\        };
        \\
        \\        pub const Flags = packed struct(u32) {
        \\            a: bool = false,
        \\            _padding1: u1 = 0,
        \\            c: bool = false,
        \\            _padding3: u29 = 0,
        \\            pub const none: Flags = @bitCast(@as(u32, 0));
        \\            pub const both: Flags = @bitCast(@as(u32, 5));
        \\        };
        \\
        \\        /// Everything the compositor can send this object.
        \\        pub const Event = union(enum) {
        \\            @"error": struct {
        \\                flags: tst.Thing.Flags,
        \\                make_child: ?[:0]const u8,
        \\            },
        \\
        \\            /// The typed form of an event the session has decoded for an
        \\            /// object of this interface.
        \\            pub fn decode(msg: protocol.Message) error{ InvalidOpcode, InvalidObject }!Event {
        \\                if (!msg.matches(&tst.Thing.interface)) return error.InvalidObject;
        \\                return switch (msg.opcode) {
        \\                    0 => .{ .@"error" = .{
        \\                        .flags = @bitCast(msg.args[0].uint),
        \\                        .make_child = msg.args[1].string,
        \\                    } },
        \\                    else => error.InvalidOpcode,
        \\                };
        \\            }
        \\        };
        \\
        \\        /// Everything a client may request on this object.
        \\        pub const Request = union(enum) {
        \\            /// - `id`: the new thing
        \\            make_child: struct {
        \\                id: protocol.ObjectId,
        \\                mode: tst.Thing.Mode,
        \\                other: protocol.ObjectId,
        \\            },
        \\            /// Since version 2.
        \\            /// Destroys the object.
        \\            destroy: struct {},
        \\
        \\            /// Decode one complete request payload against the negotiated version.
        \\            /// Strings, arrays and descriptors remain borrowed from the caller;
        \\            /// object IDs are wire values, not admitted server resources.
        \\            pub fn decode(opcode: u16, version: u32, payload: []const u8, fds: []const protocol.Fd) (protocol.wire.DecodeError || error{ InvalidOpcode, UnsupportedVersion })!Request {
        \\                const iface = &tst.Thing.interface;
        \\                if (opcode >= iface.requests.len) return error.InvalidOpcode;
        \\                const spec = iface.requests[opcode];
        \\                if (version == 0 or version > iface.version or spec.since > version) return error.UnsupportedVersion;
        \\                var storage: [protocol.wire.max_args]protocol.Arg = undefined;
        \\                const args = storage[0..spec.args.len];
        \\                if (fds.len != spec.fdCount()) return error.InvalidMessage;
        \\                try protocol.wire.decodeArgs(payload, spec.args, fds, args);
        \\                return fromArgs(opcode, args);
        \\            }
        \\
        \\            /// Convert schema-decoded arguments without reading the message again.
        \\            pub fn fromArgs(opcode: u16, args: []const protocol.Arg) error{ InvalidOpcode, InvalidMessage }!Request {
        \\                const iface = &tst.Thing.interface;
        \\                if (opcode >= iface.requests.len) return error.InvalidOpcode;
        \\                const spec = iface.requests[opcode];
        \\                if (args.len != spec.args.len) return error.InvalidMessage;
        \\                for (args, spec.args) |arg, expected| {
        \\                    if (@import("std").meta.activeTag(arg) != expected.kind) return error.InvalidMessage;
        \\                }
        \\                return switch (opcode) {
        \\                    0 => .{ .make_child = .{
        \\                        .id = args[0].new_id,
        \\                        .mode = @fromBackingInt(args[1].uint),
        \\                        .other = args[2].object,
        \\                    } },
        \\                    1 => .{ .destroy = .{} },
        \\                    else => error.InvalidOpcode,
        \\                };
        \\            }
        \\        };
        \\
        \\        /// - `id`: the new thing
        \\        pub fn makeChild(self: Thing, session: anytype, mode: tst.Thing.Mode, other: ?tst.Thing) protocol.Session.RequestError!tst.Thing {
        \\            const id = try session.reserveChild(protocol.handle(self), &tst.Thing.interface);
        \\            errdefer session.abortReservation(id);
        \\            try session.requestKnown(protocol.handle(self), &@This().interface, 0, &.{
        \\                .{ .new_id = id },
        \\                .{ .uint = @backingInt(mode) },
        \\                .{ .object = protocol.handle(other) },
        \\            });
        \\            return .{ .id = id.id, .stamp = id.stamp };
        \\        }
        \\
        \\        /// Since version 2.
        \\        /// Destroys the object.
        \\        pub fn destroy(self: Thing, session: anytype) protocol.Session.RequestError!void {
        \\            try session.requestKnown(protocol.handle(self), &@This().interface, 1, &.{});
        \\        }
        \\
        \\        pub fn sendError(self: Thing, peer: anytype, flags: tst.Thing.Flags, make_child: ?[:0]const u8) !void {
        \\            try peer.sendEvent(protocol.handle(self), &@This().interface, 0, &.{
        \\                .{ .uint = @as(u32, @bitCast(flags)) },
        \\                .{ .string = make_child },
        \\            });
        \\        }
        \\    };
        \\};
        \\
        \\test "every binding is analyzed" {
        \\    const walk = struct {
        \\        fn walk(comptime T: type) void {
        \\            inline for (comptime @import("std").meta.declarations(T)) |name| {
        \\                if (@TypeOf(@field(T, name)) == type) {
        \\                    switch (@typeInfo(@field(T, name))) {
        \\                        .@"struct", .@"union", .@"enum" => walk(@field(T, name)),
        \\                        else => {},
        \\                    }
        \\                }
        \\                _ = &@field(T, name);
        \\            }
        \\        }
        \\    }.walk;
        \\    walk(@This());
        \\}
        \\
    , source);
}

test "a request that binds whatever it is given" {
    const source = try renderXml(
        \\<protocol name="test">
        \\  <interface name="tst_registry" version="1">
        \\    <request name="bind">
        \\      <arg name="name" type="uint"/>
        \\      <arg name="id" type="new_id"/>
        \\      <arg name="version" type="uint"/>
        \\    </request>
        \\  </interface>
        \\</protocol>
    );
    defer testing.allocator.free(source);
    try testing.expect(std.mem.find(u8, source,
        \\pub fn bind(self: Registry, session: anytype, name: u32, comptime T: type, version_: u32, version: u32) protocol.Session.RequestError!T {
    ) != null);
    try testing.expect(std.mem.find(u8, source,
        \\                .{ .uint = name },
        \\                .{ .string = T.interface.name },
        \\                .{ .uint = version_ },
        \\                .{ .new_id = id },
        \\                .{ .uint = version },
    ) != null);
}

test "problems are reported rather than rendered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{};
    const p = try parse(arena.allocator(),
        \\<protocol name="test"><interface name="tst_a" version="1">
        \\<request name="r"><arg name="id" type="new_id" interface="tst_missing"/></request>
        \\</interface></protocol>
    , &d);
    try testing.expectError(error.InvalidProtocol, render(testing.allocator, &.{p}, &d));
    try testing.expectEqualStrings("r creates a tst_missing, which none of the protocols given defines", d.message());
}
