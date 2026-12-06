//! xsprof product module root: the A/B lab, its evidence, and the CLI.

pub const json = @import("core/json.zig");
pub const version = @import("core/version.zig");
pub const schema = @import("core/schema.zig");
pub const sched_ext_state = @import("core/sched_ext_state.zig");
pub const lab_scenario = @import("lab/scenario.zig");
pub const lab_backend = @import("lab/backend.zig");
pub const lab_smolvm = @import("lab/smolvm.zig");
pub const lab_common = @import("lab/common.zig");
pub const lab_markers = @import("lab/markers.zig");
pub const lab_attribution = @import("lab/attribution.zig");
pub const lab_bisect = @import("lab/bisect.zig");
pub const lab_decision = @import("lab/decision.zig");
pub const lab_evidence = @import("lab/evidence.zig");
pub const lab_arm = @import("lab/arm.zig");
pub const lab_ab = @import("lab/ab.zig");
pub const cli = @import("cli/root.zig");

test {
    _ = json;
    _ = version;
    _ = schema;
    _ = sched_ext_state;
    _ = lab_scenario;
    _ = lab_backend;
    _ = lab_smolvm;
    _ = lab_common;
    _ = lab_markers;
    _ = lab_attribution;
    _ = lab_bisect;
    _ = lab_decision;
    _ = lab_evidence;
    _ = lab_arm;
    _ = lab_ab;
    _ = cli;
}
