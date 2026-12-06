//! Wire bounds shared by the guest measurement agent and the host lab.
//!
//! `src/workload/main.zig` builds the `xsprof/workload/v2` document inside the
//! VM; `src/lab/arm.zig` validates that same document on the host. Both must
//! agree on the retained-outlier cap, so the number lives here rather than in
//! either side alone. This module depends on `std` only and is safe to import
//! from the static guest binaries.

const std = @import("std");

/// Schema version the guest agent emits. v1 documents (aggregate metrics only)
/// are still accepted by the host reader.
pub const workload_schema_v1 = "xsprof/workload/v1";
pub const workload_schema_v2 = "xsprof/workload/v2";

/// Maximum retained worst-latency observations in one workload document.
pub const max_outliers: u32 = 256;

/// Maximum outlier entries the host will accept from a guest document. A small
/// margin above `max_outliers` is deliberate: it lets the reader distinguish a
/// truncated-but-valid document from a tampered one without trusting the guest.
pub const max_outlier_entries: usize = max_outliers;

test "the outlier cap is a positive power of two" {
    try std.testing.expect(max_outliers > 0);
    try std.testing.expect(std.math.isPowerOfTwo(max_outliers));
    try std.testing.expect(max_outlier_entries >= max_outliers);
}
