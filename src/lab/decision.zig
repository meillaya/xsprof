//! Decision for the two-arm A/B: per-arm medians over the interleaved runs, a
//! noise floor from the baseline's run-to-run spread, and a bounded set of
//! thresholds from the scenario.
//!
//! A regression is only a FAIL when it exceeds both the scenario threshold and
//! the measured baseline noise. A regression above the threshold but inside the
//! noise is INCONCLUSIVE. One run per arm cannot establish a noise floor, so it
//! is INCONCLUSIVE regardless of the point estimate. Missing evidence (zero
//! samples/elapsed, or a requested throughput metric without a ratio) refuses
//! instead of deciding on a partial picture.

const std = @import("std");
const scenario_mod = @import("scenario.zig");

pub const max_runs = scenario_mod.max_runs;

pub const Decision = enum {
    pass,
    fail,
    inconclusive,

    pub fn upper(self: Decision) []const u8 {
        return switch (self) {
            .pass => "PASS",
            .fail => "FAIL",
            .inconclusive => "INCONCLUSIVE",
        };
    }
};

/// One evidence row, also persisted as `lab/evidence.jsonl`.
pub const RunRow = struct {
    arm: scenario_mod.ArmKind,
    run: u32,
    kernel: []const u8,
    kernel_sha256: []const u8,
    workload_sha256: []const u8,
    samples: u64,
    missed: u64,
    p50_us: u64,
    p99_us: u64,
    p999_us: u64,
    max_us: u64,
    elapsed_us: u64,
};

pub const ArmStats = struct {
    runs: u32,
    samples: u64,
    missed: u64,
    p50_us: u64,
    p99_us: u64,
    p999_us: u64,
    max_us: u64,
};

pub const Deltas = struct {
    wakeup_p99_pct: f64,
    missed_deadlines: i64,
    throughput_ratio: ?f64,
};

pub const Report = struct {
    decision: Decision,
    reasons: []const []const u8,
    baseline: ArmStats,
    candidate: ArmStats,
    deltas: Deltas,
    noise_p99_pct: f64,
};

pub const Error = error{ MissingMetric, OutOfMemory };

fn median(values: []u64) u64 {
    if (values.len == 0) return 0;
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return values[values.len / 2];
}

fn pctDelta(candidate: u64, baseline: u64) f64 {
    const denom = @max(baseline, 1);
    return (@as(f64, @floatFromInt(candidate)) - @as(f64, @floatFromInt(baseline))) /
        @as(f64, @floatFromInt(denom)) * 100.0;
}

fn collectArm(rows: []const RunRow, arm: scenario_mod.ArmKind, stats: *ArmStats) Error!void {
    var p50s: [max_runs]u64 = undefined;
    var p99s: [max_runs]u64 = undefined;
    var p999s: [max_runs]u64 = undefined;
    var maxs: [max_runs]u64 = undefined;
    var missed_values: [max_runs]u64 = undefined;
    var count: usize = 0;
    var samples_total: u64 = 0;
    for (rows) |row| {
        if (row.arm != arm) continue;
        if (count >= max_runs) return error.MissingMetric;
        if (row.samples == 0 or row.elapsed_us == 0) return error.MissingMetric;
        p50s[count] = row.p50_us;
        p99s[count] = row.p99_us;
        p999s[count] = row.p999_us;
        maxs[count] = row.max_us;
        samples_total += row.samples;
        missed_values[count] = row.missed;
        count += 1;
    }
    if (count == 0) return error.MissingMetric;
    stats.* = .{
        .runs = @intCast(count),
        .samples = samples_total / count,
        .missed = median(missed_values[0..count]),
        .p50_us = median(p50s[0..count]),
        .p99_us = median(p99s[0..count]),
        .p999_us = median(p999s[0..count]),
        .max_us = median(maxs[0..count]),
    };
}

fn armSamples(rows: []const RunRow, arm: scenario_mod.ArmKind) ?struct { samples: u64, elapsed: u64 } {
    var samples: u64 = 0;
    var elapsed: u64 = 0;
    var count: u32 = 0;
    for (rows) |row| {
        if (row.arm != arm) continue;
        samples += row.samples;
        elapsed += row.elapsed_us;
        count += 1;
    }
    if (count == 0 or elapsed == 0) return null;
    return .{ .samples = samples / count, .elapsed = elapsed / count };
}

/// Evaluate the scenario thresholds against the runs. `rows` must contain one
/// row per arm/run (the orchestrator refuses a partial set before calling).
pub fn evaluate(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario, rows: []const RunRow) Error!Report {
    var reasons = std.ArrayList([]const u8).empty;
    errdefer reasons.deinit(allocator);

    var baseline: ArmStats = undefined;
    var candidate: ArmStats = undefined;
    try collectArm(rows, .baseline, &baseline);
    try collectArm(rows, .candidate, &candidate);
    if (baseline.runs != candidate.runs) return error.MissingMetric;

    // Mark-down output wants the individual p99 spread for the noise floor.
    var baseline_p99s: [max_runs]u64 = undefined;
    var base_count: usize = 0;
    for (rows) |row| {
        if (row.arm != .baseline) continue;
        baseline_p99s[base_count] = row.p99_us;
        base_count += 1;
    }
    const p99_median = baseline.p99_us;
    var p99_min = baseline_p99s[0];
    var p99_max = baseline_p99s[0];
    for (baseline_p99s[0..base_count]) |value| {
        p99_min = @min(p99_min, value);
        p99_max = @max(p99_max, value);
    }
    const noise_p99_pct = (@as(f64, @floatFromInt(p99_max)) - @as(f64, @floatFromInt(p99_min))) /
        @as(f64, @floatFromInt(@max(p99_median, 1))) * 100.0;
    const p99_delta = pctDelta(candidate.p99_us, baseline.p99_us);

    var throughput_ratio: ?f64 = null;
    const base_tp = armSamples(rows, .baseline);
    const cand_tp = armSamples(rows, .candidate);
    if (base_tp != null and cand_tp != null) {
        const base_rate = @as(f64, @floatFromInt(base_tp.?.samples)) / @as(f64, @floatFromInt(base_tp.?.elapsed));
        const cand_rate = @as(f64, @floatFromInt(cand_tp.?.samples)) / @as(f64, @floatFromInt(cand_tp.?.elapsed));
        if (base_rate > 0) throughput_ratio = cand_rate / base_rate;
    }

    if (baseline.runs < 2) {
        try reasons.append(allocator, try std.fmt.allocPrint(
            allocator,
            "one run per arm cannot establish a baseline noise floor; run at least two",
            .{},
        ));
        return .{
            .decision = .inconclusive,
            .reasons = try reasons.toOwnedSlice(allocator),
            .baseline = baseline,
            .candidate = candidate,
            .deltas = .{ .wakeup_p99_pct = p99_delta, .missed_deadlines = @as(i64, @intCast(candidate.missed)) - @as(i64, @intCast(baseline.missed)), .throughput_ratio = throughput_ratio },
            .noise_p99_pct = 0,
        };
    }

    var failed = false;
    var inconclusive = false;
    if (candidate.missed > scenario.decide.missed_deadline_max) {
        failed = true;
        try reasons.append(allocator, try std.fmt.allocPrint(
            allocator,
            "candidate misses {d} deadlines (median) against the limit of {d}",
            .{ candidate.missed, scenario.decide.missed_deadline_max },
        ));
    }
    if (scenario.decide.throughput_min_ratio) |minimum| {
        const ratio = throughput_ratio orelse return error.MissingMetric;
        if (ratio < minimum) {
            failed = true;
            try reasons.append(allocator, try std.fmt.allocPrint(
                allocator,
                "candidate throughput ratio {d:.3} is below the limit {d:.3}",
                .{ ratio, minimum },
            ));
        }
    }
    if (p99_delta > @as(f64, @floatFromInt(scenario.decide.wakeup_p99_max_regression_pct))) {
        if (p99_delta > noise_p99_pct) {
            failed = true;
            try reasons.append(allocator, try std.fmt.allocPrint(
                allocator,
                "candidate p99 wakeup latency regressed {d:.1}% (limit {d}%, baseline noise {d:.1}%)",
                .{ p99_delta, scenario.decide.wakeup_p99_max_regression_pct, noise_p99_pct },
            ));
        } else {
            inconclusive = true;
            try reasons.append(allocator, try std.fmt.allocPrint(
                allocator,
                "candidate p99 regression {d:.1}% is above the {d}% threshold but inside the {d:.1}% baseline noise floor",
                .{ p99_delta, scenario.decide.wakeup_p99_max_regression_pct, noise_p99_pct },
            ));
        }
    }
    if (!failed and !inconclusive) {
        try reasons.append(allocator, try std.fmt.allocPrint(
            allocator,
            "candidate stayed within the p99, missed-deadline and throughput thresholds",
            .{},
        ));
    }
    return .{
        .decision = if (failed) .fail else if (inconclusive) .inconclusive else .pass,
        .reasons = try reasons.toOwnedSlice(allocator),
        .baseline = baseline,
        .candidate = candidate,
        .deltas = .{
            .wakeup_p99_pct = p99_delta,
            .missed_deadlines = @as(i64, @intCast(candidate.missed)) - @as(i64, @intCast(baseline.missed)),
            .throughput_ratio = throughput_ratio,
        },
        .noise_p99_pct = noise_p99_pct,
    };
}

const testing = std.testing;

fn scenarioWith(decide: scenario_mod.Decide) scenario_mod.Scenario {
    return .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .runs = 3,
        .image = "alpine",
        .cpus = 2,
        .memory_mib = 1024,
        .baseline = .{ .kernel_lib = "a", .mutations = &.{} },
        .candidate = .{ .kernel_lib = "b", .mutations = &.{} },
        .workload = .{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 },
        .capture = null,
        .decide = decide,
    };
}

fn makeRow(arm: scenario_mod.ArmKind, run: u32, p99: u64, missed: u64, samples: u64) RunRow {
    return .{
        .arm = arm,
        .run = run,
        .kernel = "6.18.60",
        .kernel_sha256 = "aa",
        .workload_sha256 = "bb",
        .samples = samples,
        .missed = missed,
        .p50_us = 10,
        .p99_us = p99,
        .p999_us = p99 + 10,
        .max_us = p99 + 20,
        .elapsed_us = 2_000_000,
    };
}

test "a clean candidate passes and a large regression fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = 0.9 });
    defer scenario.arena.deinit();
    const clean = [_]RunRow{
        makeRow(.baseline, 1, 100, 0, 2000),
        makeRow(.candidate, 1, 102, 0, 2000),
        makeRow(.baseline, 2, 101, 0, 2000),
        makeRow(.candidate, 2, 100, 0, 2000),
        makeRow(.baseline, 3, 99, 0, 2000),
        makeRow(.candidate, 3, 101, 0, 2000),
    };
    const pass = try evaluate(allocator, scenario, &clean);
    try testing.expectEqual(Decision.pass, pass.decision);

    const regressed = [_]RunRow{
        makeRow(.baseline, 1, 100, 0, 2000),
        makeRow(.candidate, 1, 200, 0, 2000),
        makeRow(.baseline, 2, 101, 0, 2000),
        makeRow(.candidate, 2, 201, 0, 2000),
        makeRow(.baseline, 3, 99, 0, 2000),
        makeRow(.candidate, 3, 199, 0, 2000),
    };
    const fail = try evaluate(allocator, scenario, &regressed);
    try testing.expectEqual(Decision.fail, fail.decision);
}

test "a regression inside the baseline noise floor is inconclusive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 5, .missed_deadline_max = 0, .throughput_min_ratio = null });
    defer scenario.arena.deinit();
    const rows = [_]RunRow{
        makeRow(.baseline, 1, 100, 0, 2000),
        makeRow(.candidate, 1, 130, 0, 2000),
        makeRow(.baseline, 2, 160, 0, 2000),
        makeRow(.candidate, 2, 140, 0, 2000),
        makeRow(.baseline, 3, 90, 0, 2000),
        makeRow(.candidate, 3, 150, 0, 2000),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expect(report.noise_p99_pct > 40);
    try testing.expectEqual(Decision.inconclusive, report.decision);
}

test "one run per arm is inconclusive and missing samples refuses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null });
    defer scenario.arena.deinit();
    const one = [_]RunRow{ makeRow(.baseline, 1, 100, 0, 2000), makeRow(.candidate, 1, 100, 0, 2000) };
    const report = try evaluate(allocator, scenario, &one);
    try testing.expectEqual(Decision.inconclusive, report.decision);

    var zero = one;
    zero[0].samples = 0;
    try testing.expectError(error.MissingMetric, evaluate(allocator, scenario, &zero));
}

test "a missed-deadline breach fails even without a p99 regression" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 50, .missed_deadline_max = 0, .throughput_min_ratio = null });
    defer scenario.arena.deinit();
    const rows = [_]RunRow{
        makeRow(.baseline, 1, 100, 0, 2000),
        makeRow(.candidate, 1, 100, 3, 2000),
        makeRow(.baseline, 2, 100, 0, 2000),
        makeRow(.candidate, 2, 100, 2, 2000),
        makeRow(.baseline, 3, 100, 0, 2000),
        makeRow(.candidate, 3, 100, 4, 2000),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expectEqual(Decision.fail, report.decision);
}
