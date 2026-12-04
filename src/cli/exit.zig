//! CLI exit codes for the product.
//!
//! 0 PASS, 1 FAIL, 2 usage, 3 INCONCLUSIVE, 4 REFUSE. These are stable: the
//! KVM smoke gate and operator scripts branch on them.

const std = @import("std");

pub const Exit = enum(u8) {
    pass = 0,
    fail = 1,
    usage = 2,
    inconclusive = 3,
    refuse = 4,

    pub fn code(self: Exit) u8 {
        return @backingInt(self);
    }
};

test "exit codes keep their published values" {
    try std.testing.expectEqual(@as(u8, 0), Exit.pass.code());
    try std.testing.expectEqual(@as(u8, 1), Exit.fail.code());
    try std.testing.expectEqual(@as(u8, 2), Exit.usage.code());
    try std.testing.expectEqual(@as(u8, 3), Exit.inconclusive.code());
    try std.testing.expectEqual(@as(u8, 4), Exit.refuse.code());
}
