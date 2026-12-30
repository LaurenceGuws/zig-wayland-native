//! Caller-owned poll set and absolute monotonic deadlines.
const std = @import("std");
const linux = std.os.linux;

/// Unexpected Linux clock or readiness syscall failure.
pub const Error = error{Unexpected};
/// Result of one readiness wait without retrying an interruption.
pub const Result = enum { ready, timeout, interrupted };

/// Read the monotonic clock used by absolute readiness deadlines.
pub fn nowNs() Error!u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return error.Unexpected;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// One wait attempt. EINTR is a normal result; the caller may re-enter with
/// the original deadline and same interests. A timeout result is based on
/// that absolute clock, never a restarted relative duration.
pub fn until(fds: []linux.pollfd, deadline_ns: u64) Error!Result {
    for (fds) |*fd| fd.revents = 0;
    const remaining = deadline_ns -| try nowNs();
    if (remaining == 0) return .timeout;
    return poll(fds, remaining);
}

/// Explicit zero-time readiness sample. Useful before acting on a
/// matured caller timer; until() retains its strict deadline contract.
pub fn readyNow(fds: []linux.pollfd) Error!Result {
    for (fds) |*fd| fd.revents = 0;
    return poll(fds, 0);
}

fn poll(fds: []linux.pollfd, remaining: u64) Error!Result {
    var timeout: linux.timespec = .{
        .sec = @intCast(remaining / std.time.ns_per_s),
        .nsec = @intCast(remaining % std.time.ns_per_s),
    };
    const n = linux.ppoll(fds.ptr, @intCast(fds.len), &timeout, null);
    return switch (linux.errno(n)) {
        .SUCCESS => if (n == 0) .timeout else .ready,
        .INTR => blk: {
            for (fds) |*fd| fd.revents = 0;
            break :blk .interrupted;
        },
        else => error.Unexpected,
    };
}
