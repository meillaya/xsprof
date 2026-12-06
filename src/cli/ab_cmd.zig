//! `xsprof ab SCENARIO --out DIR`.

const std = @import("std");
const lab_ab = @import("../lab/ab.zig");
const Exit = @import("exit.zig").Exit;

const usage =
    \\xsprof ab SCENARIO --out DIR
    \\SCENARIO is an xsprof/ab-scenario/v1 JSON file (fixtures/ab/ has three).
    \\The scenario picks the workload profile (periodic, interactive_under_load,
    \\wake_all, cgroup_quota), an optional capture window, an optional sched_ext
    \\scheduler per arm, and an optional steal-time policy.
    \\--out DIR must not exist. Per-run evidence:
    \\  DIR/baseline/run-N/workload.json    xsprof/workload/v2 metrics + outliers
    \\  DIR/baseline/run-N/guest.json       kernel identity, hashes, mutation ledger
    \\  DIR/baseline/run-N/window.ndjson    only when capture is declared
    \\  DIR/baseline/run-N/attribution.json only when capture and outliers exist
    \\  DIR/baseline/run-N/scheduler.json   only when the arm declares a scheduler
    \\  DIR/candidate/run-N/{...same set...}
    \\Aggregate evidence:
    \\  DIR/lab/scenario.json     canonical scenario
    \\  DIR/lab/evidence.jsonl    one row per arm/run
    \\  DIR/lab/compare.json      deltas, noise floor, steal pairs, decision
    \\  DIR/report.md             short human report
    \\
    \\Exit codes: 0 PASS, 1 FAIL, 2 usage, 3 INCONCLUSIVE, 4 REFUSE.
    \\Environment: XSPROF_SMOLVM, XSPROF_GUEST_BIN, XSPROF_WORKLOAD_BIN.
    \\
;

fn writeErr(io: std.Io, message: []const u8) void {
    var buffer: [8192]u8 = undefined;
    var err = std.Io.File.Writer.init(.stderr(), io, &buffer);
    err.interface.writeAll(message) catch {};
    err.interface.flush() catch {};
}

pub fn cmd(io: std.Io, allocator: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const []const u8) !u8 {
    if (args.len >= 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
        var buffer: [4096]u8 = undefined;
        var out = std.Io.File.Writer.init(.stdout(), io, &buffer);
        try out.interface.writeAll(usage);
        try out.interface.flush();
        return Exit.pass.code();
    }
    var scenario: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--out")) {
            if (i + 1 >= args.len) {
                writeErr(io, "ab: --out requires a directory\n");
                return Exit.usage.code();
            }
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            var buffer: [4096]u8 = undefined;
            var out = std.Io.File.Writer.init(.stdout(), io, &buffer);
            try out.interface.writeAll(usage);
            try out.interface.flush();
            return Exit.pass.code();
        } else if (arg.len != 0 and arg[0] == '-') {
            var buffer: [512]u8 = undefined;
            var err = std.Io.File.Writer.init(.stderr(), io, &buffer);
            try err.interface.print("ab: unknown option {s}\n", .{arg});
            try err.interface.flush();
            return Exit.usage.code();
        } else if (scenario == null) {
            scenario = arg;
        } else {
            writeErr(io, "ab: unexpected extra argument\n");
            return Exit.usage.code();
        }
    }
    const scenario_path = scenario orelse {
        writeErr(io, "ab: SCENARIO is required\n");
        return Exit.usage.code();
    };
    const out = out_dir orelse {
        writeErr(io, "ab: --out DIR is required\n");
        return Exit.usage.code();
    };

    const result = lab_ab.run(io, allocator, env, .{ .scenario_path = scenario_path, .out = out }) catch |err| {
        var buffer: [512]u8 = undefined;
        var stderr = std.Io.File.Writer.init(.stderr(), io, &buffer);
        try stderr.interface.print("ab: {s}\n", .{@errorName(err)});
        try stderr.interface.flush();
        return Exit.refuse.code();
    };
    var buffer: [4096]u8 = undefined;
    var out_writer = std.Io.File.Writer.init(.stdout(), io, &buffer);
    switch (result) {
        .refused => |reason| {
            try out_writer.interface.flush();
            var err_buffer: [8192]u8 = undefined;
            var err = std.Io.File.Writer.init(.stderr(), io, &err_buffer);
            try err.interface.print("ab: REFUSE: {s}\n", .{reason});
            try err.interface.flush();
            return Exit.refuse.code();
        },
        .ok => |summary| {
            try out_writer.interface.print(
                "ab: {s} {s} (baseline p99 {d} us, candidate p99 {d} us, delta {d:.1}%, noise {d:.1}%)\n",
                .{
                    summary.decision.upper(),
                    summary.out,
                    summary.baseline_p99_us,
                    summary.candidate_p99_us,
                    summary.wakeup_p99_pct,
                    summary.noise_p99_pct,
                },
            );
            if (summary.decision != .pass) {
                for (summary.reasons) |reason| try out_writer.interface.print("  reason: {s}\n", .{reason});
            }
            try out_writer.interface.flush();
            return switch (summary.decision) {
                .pass => Exit.pass.code(),
                .fail => Exit.fail.code(),
                .inconclusive => Exit.inconclusive.code(),
            };
        },
    }
}
