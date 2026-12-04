//! `xsprof lab`: the VM experiment surface. M0 exposes one subcommand,
//! `run SCENARIO --out DIR`, which bootstraps a smolvm VM, applies the
//! scenario's allowlisted sysctl mutations, records one window, and writes
//! the evidence bundle. No host mutation and no container runtime.

const std = @import("std");
const lab_run = @import("../lab/run.zig");
const state_paths = @import("../platform/state_paths.zig");

const Writer = std.Io.Writer;
const Exit = @import("exit.zig").Exit;

pub const usage =
    \\xsprof lab run SCENARIO --out DIR
    \\Run one lab scenario: boot the smolvm VM with the pinned lab kernel,
    \\apply the scenario's allowlisted sysctl mutation inside the guest,
    \\record one window, restore the sysctl, and write:
    \\  DIR/window.ndjson          canonical guest capture
    \\  DIR/summary.json           incident bundle summary
    \\  DIR/report.html            incident bundle report
    \\  DIR/trace.json             Chrome trace
    \\  DIR/lab/scenario.json      canonical scenario
    \\  DIR/lab/guest.json         kernel, tracefs proof, perf_event_paranoid
    \\  DIR/lab/mutations.jsonl    before/after/restored ledger
    \\  DIR/lab/bpf.jsonl          bpftrace programs: attach, exit, bytes, sha256
    \\  DIR/lab/bpf/<id>.{bt,txt,err}  program, output, error log
    \\
    \\Environment: XSPROF_SMOLVM, XSPROF_LAB_KERNEL_LIB, XSPROF_LAB_GUEST_BIN.
    \\Refuses (exit 1) without /dev/kvm, smolvm 1.38.x, the lab kernel, the
    \\guest agent, or a guest tracefs mount; it never falls back to the stock
    \\kernel and never runs without the lab marker. Scenario bpftrace programs
    \\run only in the guest; a load/attach failure, a missing bpftrace (apk is
    \\tried once), or over-cap output is a REFUSE with the guest's first error.
    \\
;

pub const run_usage =
    \\xsprof lab run SCENARIO --out DIR
    \\SCENARIO is an xsprof/lab-scenario/v1 JSON file (fixtures/lab/ has one).
    \\--out DIR must not exist; state, home, the guest agent share and the
    \\kernel library live under DIR/.lab/, evidence under DIR/lab/.
    \\
;

fn writeUsage(w: *Writer) Writer.Error!void {
    try w.writeAll(usage);
}

fn parseRun(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    err: *Writer,
) !?lab_run.Options {
    var scenario: ?[]const u8 = null;
    var out: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--out")) {
            if (i + 1 >= args.len) {
                try err.writeAll("lab run: --out requires a directory\n");
                return null;
            }
            i += 1;
            out = args[i];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try err.writeAll("lab run: --help is handled before parsing\n");
            return null;
        } else if (arg.len != 0 and arg[0] == '-') {
            try err.print("lab run: unknown option {s}\n", .{arg});
            return null;
        } else if (scenario == null) {
            scenario = arg;
        } else {
            try err.print("lab run: unexpected argument {s}\n", .{arg});
            return null;
        }
    }
    const scenario_path = scenario orelse {
        try err.writeAll("lab run requires SCENARIO\n");
        return null;
    };
    const out_path = out orelse {
        try err.writeAll("lab run requires --out DIR\n");
        return null;
    };
    _ = allocator;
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
        const options = (try parseRun(allocator, args[1..], err)) orelse {
            try err.writeAll(run_usage);
            return .usage;
        };
        const result = lab_run.run(io, allocator, env, options) catch |run_error| {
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
    try err.print("lab: unknown subcommand {s}\n", .{args[0]});
    try writeUsage(err);
    return .usage;
}
