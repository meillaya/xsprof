pub const version = "1.0.0";
pub const program = "xsprof";

pub fn line() []const u8 {
    return program ++ " " ++ version ++ "\n";
}

test "version line is stable" {
    try @import("std").testing.expectEqualStrings("xsprof 1.0.0\n", line());
}
