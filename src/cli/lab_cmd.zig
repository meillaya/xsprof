//! `xsprof lab`: the VM experiment surface. `run` applies a scenario to one
//! VM; `ab` records a baseline on a branchable source, branches the running VM,
//! and applies the scenario's mutations only in the child. Both are guest-only
//! mutations with canonical evidence; there is no host mutation and no
//! container runtime.

const std = @import("std");
const lab_ab = @import("../lab/ab.zig");
const lab_run = @import("../lab/run.zig");
const state_paths = @import("../platform/state_paths.zig");

const Writer = std.Io.Writer;
const Exit = @import("exit.zig").Exit;

pub const usage =
    \\xsprof lab run SCENARIO --out DIR
    \\xsprof lab ab SCENARIO --out DIR
    \\run  one VM: apply the scenario's allowlisted sysctl mutation inside the
    \\     guest, run its bpftrace programs, record one window, restore, and
    \\     write the incident bundle plus lab evidence.
    \\ab   branch A/B: record a baseline on a branchable source VM, branch the
    \\     running VM into an independent child, apply the mutations only in the
    \\     child, record the same window, restore, and write both bundles plus
    \\     lab/branches.jsonl and lab/compare.json.
    \\
    \\Evidence for run: window.ndjson, summary.json, report.html, trace.json,
    \\  lab/scenario.json, lab/guest.json, lab/mutations.jsonl, lab/bpf.jsonl,
    \\  lab/bpf/<id>.{bt,txt,err}.
    \\Evidence for ab:  baseline.ndjson, branch.ndjson, baseline/ and branch/
    \\  bundles, lab/scenario.json, lab/mutations.jsonl, lab/branches.jsonl,
    \\  lab/compare.json.
    \\
    \\Environment: XSPROF_SMOLVM, XSPROF_LAB_KERNEL_LIB, XSPROF_LAB_GUEST_BIN.
    \\Refuses (exit 1) without /dev/kvm, smolvm 1.38.x, the lab kernel, the
    \\guest agent, or a guest tracefs mount; it never falls back to the stock
    \\kernel and never runs without the lab marker. BPF is guest-only. A branch
    \\that cannot start, a capture that fails, or a mutation that does not
    \\apply/restore is a REFUSE with the first useful guest/smolvm line.
    \\
;

pub const run_usage =
    \\xsprof lab run SCENARIO --out DIR
    \\SCENARIO is an xsprof/lab-scenario/v1 JSON file (fixtures/lab/ has one).
    \\--out DIR must not exist; state, home, the guest agent share and the
    \\kernel library live under DIR/.lab/, evidence under DIR/lab/.
    \\
;

pub const ab_usage =
    \\xsprof lab ab SCENARIO --out DIR
    \\SCENARIO is an xsprof/lab-scenario/v1 JSON file. The source VM is started
    \\branchable, records baseline.ndjson with no mutation, is branched into an
    \\independent child, and only the child applies the mutations before
    \\recording branch.ndjson. Both machines are stopped and deleted.
    \\--out DIR must not exist; evidence:
    \\  DIR/baseline.ndjson, DIR/branch.ndjson
    \\  DIR/baseline/{window.ndjson,summary.json,report.html,trace.json}
    \\  DIR/branch/{window.ndjson,summary.json,report.html,trace.json}
    \\  DIR/lab/{scenario.json,mutations.jsonl,branches.jsonl,compare.json}
    \\
;

fn writeUsage(w: *Writer) Writer.Error!void {
    try w.writeAll(usage);
}

const ScenarioOut = struct {
    scenario_path: []const u8,
    out: []const u8,
};

fn parseScenarioOut(comptime verb: []const u8, args: []const []const u8, err: *Writer) !?ScenarioOut {
    var scenario: ?[]const u8 = null;
    var out: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--out")) {
            if (i + 1 >= args.len) {
                try err.print("lab {s}: --out requires a directory\n", .{verb});
                return null;
            }
            i += 1;
            out = args[i];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try err.print("lab {s}: --help is handled before parsing\n", .{verb});
            return null;
        } else if (arg.len != 0 and arg[0] == '-') {
            try err.print("lab {s}: unknown option {s}\n", .{ verb, arg });
            return null;
        } else if (scenario == null) {
            scenario = arg;
        } else {
            try err.print("lab {s}: unexpected argument {s}\n", .{ verb, arg });
            return null;
        }
    }
    const scenario_path = scenario orelse {
        try err.print("lab {s} requires SCENARIO\n", .{verb});
        return null;
    };
    const out_path = out orelse {
        try err.print("lab {s} requires --out DIR\n", .{verb});
        return null;
    };
    return .{ .scenario_path = scenario_path, .out = out_path };
}

pub fn cmdLab(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: state_paths.Env,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
) !Exit {
    if (args.len == 0) {
        try writeUsage(err);
        return .usage;
    }
    if (std.mem.eql(u8, args[0], "run")) {
        if (args.len == 1 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
            try out.writeAll(run_usage);
            return .ok;
        }
        const options = (try parseScenarioOut("run", args[1..], err)) orelse {
            try err.writeAll(run_usage);
            return .usage;
        };
        const result = lab_run.run(io, allocator, env, .{ .scenario_path = options.scenario_path, .out = options.out }) catch |run_error| {
            try err.print("lab: {s}\n", .{@errorName(run_error)});
            return .refuse;
        };
        switch (result) {
            .refused => |reason| {
                try err.print("lab: REFUSE: {s}\n", .{reason});
                return .refuse;
            },
            .ok => |summary| {
                try out.print(
                    "lab: PASS {s} (vm {s}, kernel {s}, mutations {d}, bpf {d}, events {d}, trace events {d}, window {d} B)\n",
                    .{ summary.out, summary.vm, summary.kernel, summary.mutations, summary.bpf, summary.events, summary.trace_events, summary.window_bytes },
                );
                return .ok;
            },
        }
    }
    if (std.mem.eql(u8, args[0], "ab")) {
        if (args.len == 1 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
            try out.writeAll(ab_usage);
            return .ok;
        }
        const options = (try parseScenarioOut("ab", args[1..], err)) orelse {
            try err.writeAll(ab_usage);
            return .usage;
        };
        const result = lab_ab.run(io, allocator, env, .{ .scenario_path = options.scenario_path, .out = options.out }) catch |ab_error| {
            try err.print("lab: {s}\n", .{@errorName(ab_error)});
            return .refuse;
        };
        switch (result) {
            .refused => |reason| {
                try err.print("lab: REFUSE: {s}\n", .{reason});
                return .refuse;
            },
            .ok => |summary| {
                try out.print(
                    "lab: PASS {s} (source {s}, branch {s}, kernel {s}, mutations {d}, baseline {d} events, branch {d} events, windows {d}/{d} B)\n",
                    .{ summary.out, summary.source_vm, summary.child_vm, summary.kernel, summary.mutations, summary.baseline_events, summary.branch_events, summary.baseline_bytes, summary.branch_bytes },
                );
                return .ok;
            },
        }
    }
    try err.print("lab: unknown subcommand {s}\n", .{args[0]});
    try writeUsage(err);
    return .usage;
}
