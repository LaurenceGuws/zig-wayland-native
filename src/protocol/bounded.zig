//! Bounded dynamic storage admission for this transport experiment.
const std = @import("std");

/// Allocator failure or a reservation beyond the caller-owned element limit.
pub const Error = std.mem.Allocator.Error || error{CapacityExceeded};

/// Grow only within the admitted element count; rejected reservations
/// do not change list length or ownership.
// zig-audit: acknowledge anytype
// reason: The caller supplies its concrete ArrayList element type; reservation uses only list length, capacity and exact allocator growth.
pub fn reserve(list: anytype, gpa: std.mem.Allocator, additional: usize, limit: usize) Error!void {
    if (list.items.len > limit or additional > limit - list.items.len) return error.CapacityExceeded;
    const need = list.items.len + additional;
    if (need <= list.capacity) return;
    const grown = list.capacity +| (list.capacity / 2) +| 8;
    try list.ensureTotalCapacityPrecise(gpa, @min(limit, @max(need, grown)));
}
