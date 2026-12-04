//! Workload-runner module root.
//!
//! The static `xsprof-workload` binary is mounted into the lab VM next to the
//! guest agent. Its root lives at `src/` so the runner can import the host
//! core JSON writer (`@import("workload/main.zig")` resolves `../core`).

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    try @import("workload/main.zig").run(init);
}

test {
    _ = @import("workload/main.zig");
}
