//! Pure parsing for the kernel's `sched_ext` sysfs surface.
//!
//! `/sys/kernel/sched_ext/state` holds one of `disabled`, `enabling`,
//! `enabled`, `disabling`; `/sys/kernel/sched_ext/nr_rejected` holds a count of
//! tasks the scheduler ejected. Both are read inside the guest VM only.
//!
//! The kernel's own wording is the only thing that decides whether a run may
//! proceed, so the parsing lives here — dependency-free and unit-tested by the
//! host test run — rather than inline in the static guest binary where it could
//! not be exercised without a kernel that has sched_ext.

const std = @import("std");

pub const max_state_bytes = 64;

/// The scheduler class currently attached, as the kernel reports it.
pub const State = enum {
    disabled,
    enabling,
    enabled,
    disabling,
    /// A word the kernel did not document. Never treated as enabled.
    unknown,

    pub fn fromText(raw: []const u8) State {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "disabled")) return .disabled;
        if (std.mem.eql(u8, trimmed, "enabling")) return .enabling;
        if (std.mem.eql(u8, trimmed, "enabled")) return .enabled;
        if (std.mem.eql(u8, trimmed, "disabling")) return .disabling;
        return .unknown;
    }

    pub fn text(self: State) []const u8 {
        return @tagName(self);
    }

    /// Only the settled `enabled` state counts. `enabling` is a transient and
    /// a caller that waits must keep waiting.
    pub fn isEnabled(self: State) bool {
        return self == .enabled;
    }
};

/// Parse `nr_rejected`. An unreadable or malformed counter is `null`; a run
/// that requires the counter refuses rather than assuming zero.
pub fn parseRejected(raw: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_state_bytes) return null;
    return std.fmt.parseInt(u64, trimmed, 10) catch null;
}

/// Whether a scheduler observed after the workload is still healthy: it must
/// still be enabled and must not have ejected any task.
pub fn healthy(state: State, rejected: ?u64) bool {
    if (!state.isEnabled()) return false;
    const count = rejected orelse return false;
    return count == 0;
}

const testing = std.testing;

test "the kernel's four states are recognised and nothing else is enabled" {
    try testing.expectEqual(State.disabled, State.fromText("disabled\n"));
    try testing.expectEqual(State.enabling, State.fromText("  enabling "));
    try testing.expectEqual(State.enabled, State.fromText("enabled\n"));
    try testing.expectEqual(State.disabling, State.fromText("disabling"));
    try testing.expectEqual(State.unknown, State.fromText("ebpf"));
    try testing.expectEqual(State.unknown, State.fromText(""));

    try testing.expect(State.fromText("enabled").isEnabled());
    // A transient `enabling` is not yet a usable scheduler.
    try testing.expect(!State.fromText("enabling").isEnabled());
    try testing.expect(!State.fromText("disabled").isEnabled());
    try testing.expect(!State.fromText("nonsense").isEnabled());
}

test "the rejection counter is bounded and never invented" {
    try testing.expectEqual(@as(?u64, 0), parseRejected("0\n"));
    try testing.expectEqual(@as(?u64, 12), parseRejected(" 12 "));
    try testing.expectEqual(@as(?u64, 1), parseRejected("1"));
    try testing.expectEqual(@as(?u64, null), parseRejected(""));
    try testing.expectEqual(@as(?u64, null), parseRejected("many"));
    try testing.expectEqual(@as(?u64, null), parseRejected("-1"));
}

test "health requires enabled and a zero rejection count" {
    try testing.expect(healthy(.enabled, 0));
    try testing.expect(!healthy(.enabled, 1));
    try testing.expect(!healthy(.enabled, null));
    try testing.expect(!healthy(.disabled, 0));
    try testing.expect(!healthy(.enabling, 0));
    try testing.expect(!healthy(.disabling, 0));
}
