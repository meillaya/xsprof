//! Guest-agent module root.
//!
//! The binary the lab mounts into the VM. Its root lives at `src/` so the
//! agent can import the host capture/core modules (`@import("guest/main.zig")`
//! resolves `../core` inside the module); the process entrypoint stays here.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    try @import("guest/main.zig").run(init);
}
