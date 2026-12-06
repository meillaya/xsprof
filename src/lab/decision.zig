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

/// One retained worst-latency observation from the guest, decoded from
/// `xsprof/workload/v2`. Evidence only: the decision compares aggregate
/// percentiles, never individual outliers.
pub const Outlier = struct {
    /// The workload's thread slot (0..threads-1).
    thread_id: u32,
    /// The kernel thread id the capture records; attribution joins on this.
    tid: u32,
    cpu: u32,
    deadline_ns: u64,
    observed_ns: u64,
    late_us: u64,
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
    /// Retained worst observations (v2 documents only; empty for v1).
    outliers: []const Outlier = &.{},
    /// Guest-reported steal-time delta over the measured window. `null` when the
    /// guest did not report a usable `/proc/stat` steal counter.
    steal_delta_jiffies: ?u64 = null,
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
    /// Present only when the scenario enables the p999 tail gate.
    wakeup_p999_pct: ?f64 = null,
    missed_deadlines: i64,
    throughput_ratio: ?f64,
};

/// How many interleaved pairs survived the steal-time policy. Reported even
/// when the policy is disabled so the reader can always tell whether gating
/// ran.
pub const StealReport = struct {
    gated: bool,
    clean_pairs: u32,
    excluded_pairs: u32,
    max_pair_delta_jiffies: u32,
    min_clean_pairs: u32,
};

pub const Report = struct {
    decision: Decision,
    reasons: []const []const u8,
    baseline: ArmStats,
    candidate: ArmStats,
    deltas: Deltas,
    noise_p99_pct: f64,
    /// Present only when the scenario enables the p999 tail gate.
    noise_p999_pct: ?f64 = null,
    steal: StealReport,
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

/// Run-to-run spread of one metric for one arm, as a percentage of its
/// median. Used for the p99 and p999 noise floors.
fn spreadPct(rows: []const RunRow, arm: scenario_mod.ArmKind, clean: []const bool, comptime field: []const u8, median_value: u64) f64 {
    var values: [max_runs]u64 = undefined;
    var count: usize = 0;
    for (rows) |row| {
        if (row.arm != arm) continue;
        if (row.run >= clean.len or !clean[row.run]) continue;
        values[count] = @field(row, field);
        count += 1;
    }
    if (count == 0) return 0;
    var min = values[0];
    var max = values[0];
    for (values[0..count]) |value| {
        min = @min(min, value);
        max = @max(max, value);
    }
    return (@as(f64, @floatFromInt(max)) - @as(f64, @floatFromInt(min))) /
        @as(f64, @floatFromInt(@max(median_value, 1))) * 100.0;
}

fn collectArm(rows: []const RunRow, arm: scenario_mod.ArmKind, clean: []const bool, stats: *ArmStats) Error!void {
    var p50s: [max_runs]u64 = undefined;
    var p99s: [max_runs]u64 = undefined;
    var p999s: [max_runs]u64 = undefined;
    var maxs: [max_runs]u64 = undefined;
    var missed_values: [max_runs]u64 = undefined;
    var count: usize = 0;
    var samples_total: u64 = 0;
    for (rows) |row| {
        if (row.arm != arm) continue;
        if (row.run >= clean.len or !clean[row.run]) continue;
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

fn armSamples(rows: []const RunRow, arm: scenario_mod.ArmKind, clean: []const bool) ?struct { samples: u64, elapsed: u64 } {
    var samples: u64 = 0;
    var elapsed: u64 = 0;
    var count: u32 = 0;
    for (rows) |row| {
        if (row.arm != arm) continue;
        if (row.run >= clean.len or !clean[row.run]) continue;
        samples += row.samples;
        elapsed += row.elapsed_us;
        count += 1;
    }
    if (count == 0 or elapsed == 0) return null;
    return .{ .samples = samples / count, .elapsed = elapsed / count };
}

const Gate = struct {
    clean: [max_runs + 1]bool = std.mem.zeroes([max_runs + 1]bool),
    clean_pairs: u32 = 0,
    excluded_pairs: u32 = 0,
};

/// Decide which interleaved pairs may enter the comparison. A pair is clean
/// when the policy is disabled, or when both arms reported a steal delta and
/// the two differ by no more than `max_pair_delta_jiffies`. A pair where either
/// arm failed to report steal cannot be shown clean, so it is excluded.
fn gatePairs(rows: []const RunRow, policy: scenario_mod.StealPolicy) Gate {
    var gate: Gate = .{};
    for (rows) |base| {
        if (base.arm != .baseline) continue;
        if (base.run == 0 or base.run > max_runs) continue;
        var candidate: ?RunRow = null;
        for (rows) |other| {
            if (other.arm == .candidate and other.run == base.run) {
                candidate = other;
                break;
            }
        }
        const cand = candidate orelse continue;
        if (policy.max_pair_delta_jiffies == 0) {
            gate.clean[base.run] = true;
            gate.clean_pairs += 1;
            continue;
        }
        const before = base.steal_delta_jiffies;
        const after = cand.steal_delta_jiffies;
        // Neither arm measured steal (an older guest, or a v1 document): that
        // is no evidence of contamination, so the pair stays in. Exactly one
        // measured is a broken comparison and is dropped.
        if (before == null and after == null) {
            gate.clean[base.run] = true;
            gate.clean_pairs += 1;
            continue;
        }
        if (before == null or after == null) {
            gate.excluded_pairs += 1;
            continue;
        }
        const difference = if (before.? > after.?) before.? - after.? else after.? - before.?;
        if (difference <= policy.max_pair_delta_jiffies) {
            gate.clean[base.run] = true;
            gate.clean_pairs += 1;
        } else {
            gate.excluded_pairs += 1;
        }
    }
    return gate;
}

/// Evaluate the scenario thresholds against the runs. `rows` must contain one
/// row per arm/run (the orchestrator refuses a partial set before calling).
pub fn evaluate(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario, rows: []const RunRow) Error!Report {
    var reasons = std.ArrayList([]const u8).empty;
    errdefer reasons.deinit(allocator);

    const gate = gatePairs(rows, scenario.steal_policy);
    const steal_report = StealReport{
        .gated = scenario.steal_policy.max_pair_delta_jiffies != 0,
        .clean_pairs = gate.clean_pairs,
        .excluded_pairs = gate.excluded_pairs,
        .max_pair_delta_jiffies = scenario.steal_policy.max_pair_delta_jiffies,
        .min_clean_pairs = scenario.steal_policy.min_clean_pairs,
    };
    if (steal_report.gated and steal_report.clean_pairs < scenario.steal_policy.min_clean_pairs) {
        try reasons.append(allocator, try std.fmt.allocPrint(
            allocator,
            "{d} paired run(s) survived the {d}-jiffy steal policy; {d} clean pair(s) required",
            .{ steal_report.clean_pairs, scenario.steal_policy.max_pair_delta_jiffies, scenario.steal_policy.min_clean_pairs },
        ));
        // Aggregate what is left so the report still shows the point estimates.
        var empty_stats: ArmStats = .{ .runs = 0, .samples = 0, .missed = 0, .p50_us = 0, .p99_us = 0, .p999_us = 0, .max_us = 0 };
        collectArm(rows, .baseline, &gate.clean, &empty_stats) catch {};
        var candidate_stats: ArmStats = empty_stats;
        collectArm(rows, .candidate, &gate.clean, &candidate_stats) catch {};
        return .{
            .decision = .inconclusive,
            .reasons = try reasons.toOwnedSlice(allocator),
            .baseline = empty_stats,
            .candidate = candidate_stats,
            .deltas = .{
                .wakeup_p99_pct = pctDelta(candidate_stats.p99_us, empty_stats.p99_us),
                .missed_deadlines = @as(i64, @intCast(candidate_stats.missed)) - @as(i64, @intCast(empty_stats.missed)),
                .throughput_ratio = null,
            },
            .noise_p99_pct = 0,
            .steal = steal_report,
        };
    }

    var baseline: ArmStats = undefined;
    var candidate: ArmStats = undefined;
    try collectArm(rows, .baseline, &gate.clean, &baseline);
    try collectArm(rows, .candidate, &gate.clean, &candidate);
    if (baseline.runs != candidate.runs) return error.MissingMetric;

    const noise_p99_pct = spreadPct(rows, .baseline, &gate.clean, "p99_us", baseline.p99_us);
    const p99_delta = pctDelta(candidate.p99_us, baseline.p99_us);
    // The optional p999 gate carries its own spread and delta; both stay null
    // unless the scenario asks for it, so existing evidence is byte-identical.
    var p999_delta: ?f64 = null;
    var noise_p999_pct: ?f64 = null;
    if (scenario.decide.wakeup_p999_max_regression_pct != null) {
        noise_p999_pct = spreadPct(rows, .baseline, &gate.clean, "p999_us", baseline.p999_us);
        p999_delta = pctDelta(candidate.p999_us, baseline.p999_us);
    }

    var throughput_ratio: ?f64 = null;
    const base_tp = armSamples(rows, .baseline, &gate.clean);
    const cand_tp = armSamples(rows, .candidate, &gate.clean);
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
            .steal = steal_report,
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
    if (scenario.decide.wakeup_p999_max_regression_pct) |p999_limit| {
        const delta = p999_delta.?;
        const noise = noise_p999_pct.?;
        if (delta > @as(f64, @floatFromInt(p999_limit))) {
            if (delta > noise) {
                failed = true;
                try reasons.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "candidate p999 wakeup latency regressed {d:.1}% (limit {d}%, baseline noise {d:.1}%)",
                    .{ delta, p999_limit, noise },
                ));
            } else {
                inconclusive = true;
                try reasons.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "candidate p999 regression {d:.1}% is above the {d}% threshold but inside the {d:.1}% baseline noise floor",
                    .{ delta, p999_limit, noise },
                ));
            }
        }
    }
    if (!failed and !inconclusive) {
        try reasons.append(allocator, try std.fmt.allocPrint(
            allocator,
            "candidate stayed within the scenario thresholds",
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
            .wakeup_p999_pct = p999_delta,
            .missed_deadlines = @as(i64, @intCast(candidate.missed)) - @as(i64, @intCast(baseline.missed)),
            .throughput_ratio = throughput_ratio,
        },
        .noise_p99_pct = noise_p99_pct,
        .noise_p999_pct = noise_p999_pct,
        .steal = steal_report,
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
        // These cases are about the thresholds, not host noise: pin the
        // pre-2.2 policy so a default change cannot silently rewrite them.
        .steal_policy = .{ .max_pair_delta_jiffies = 0, .min_clean_pairs = 1 },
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

fn makeTailRow(arm: scenario_mod.ArmKind, run: u32, p99: u64, p999: u64) RunRow {
    var row = makeRow(arm, run, p99, 0, 2000);
    row.p999_us = p999;
    row.max_us = p999 + 10;
    return row;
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

fn makeRowSteal(arm: scenario_mod.ArmKind, run: u32, p99: u64, steal: ?u64) RunRow {
    var row = makeRow(arm, run, p99, 0, 2000);
    row.steal_delta_jiffies = steal;
    return row;
}

test "the steal policy drops a contaminated pair from both aggregates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null });
    defer scenario.arena.deinit();
    scenario.steal_policy = .{ .max_pair_delta_jiffies = 4, .min_clean_pairs = 2 };

    const rows = [_]RunRow{
        makeRowSteal(.baseline, 1, 100, 10),
        makeRowSteal(.candidate, 1, 101, 10),
        // The contaminated pair: the candidate was descheduled far more often,
        // and its p99 looks terrible. It must not reach the comparison.
        makeRowSteal(.baseline, 2, 100, 10),
        makeRowSteal(.candidate, 2, 900, 40),
        makeRowSteal(.baseline, 3, 102, 10),
        makeRowSteal(.candidate, 3, 103, 12),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expectEqual(Decision.pass, report.decision);
    try testing.expectEqual(@as(u32, 2), report.steal.clean_pairs);
    try testing.expectEqual(@as(u32, 1), report.steal.excluded_pairs);
    try testing.expect(report.steal.gated);
    try testing.expectEqual(@as(u32, 2), report.candidate.runs);
    // The excluded run's 900 µs p99 would otherwise dominate the median.
    try testing.expect(report.candidate.p99_us < 500);
}

test "a policy that leaves too few clean pairs is inconclusive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null });
    defer scenario.arena.deinit();
    scenario.steal_policy = .{ .max_pair_delta_jiffies = 4, .min_clean_pairs = 2 };

    const rows = [_]RunRow{
        makeRowSteal(.baseline, 1, 100, 10),
        makeRowSteal(.candidate, 1, 101, 10),
        makeRowSteal(.baseline, 2, 100, 10),
        makeRowSteal(.candidate, 2, 101, 60),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expectEqual(Decision.inconclusive, report.decision);
    try testing.expectEqual(@as(u32, 1), report.steal.clean_pairs);
    try testing.expect(std.mem.indexOf(u8, report.reasons[0], "steal policy") != null);
}

test "an unmeasured pair is kept, a half-measured pair is dropped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null });
    defer scenario.arena.deinit();
    scenario.steal_policy = .{ .max_pair_delta_jiffies = 4, .min_clean_pairs = 1 };

    const rows = [_]RunRow{
        // Neither arm measured steal: no evidence of contamination.
        makeRowSteal(.baseline, 1, 100, null),
        makeRowSteal(.candidate, 1, 101, null),
        // Only one arm measured: the comparison is unusable.
        makeRowSteal(.baseline, 2, 100, 10),
        makeRowSteal(.candidate, 2, 101, null),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expectEqual(@as(u32, 1), report.steal.clean_pairs);
    try testing.expectEqual(@as(u32, 1), report.steal.excluded_pairs);
    try testing.expectEqual(Decision.inconclusive, report.decision);
}

test "defaults gate host noise without any scenario opt-in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // scenarioWith pins the legacy policy; assert the shipped default instead.
    try testing.expect(scenario_mod.default_max_pair_delta_jiffies > 0);
    try testing.expect(scenario_mod.default_min_clean_pairs >= 2);
    const rows = [_]RunRow{
        makeRowSteal(.baseline, 1, 100, 10),
        makeRowSteal(.candidate, 1, 101, 10),
        makeRowSteal(.baseline, 2, 100, 10),
        makeRowSteal(.candidate, 2, 101, 60),
    };
    var shipped = scenarioWith(.{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null });
    shipped.steal_policy = .{};
    const report = try evaluate(allocator, shipped, &rows);
    try testing.expect(report.steal.gated);
    try testing.expectEqual(@as(u32, 1), report.steal.excluded_pairs);
    try testing.expectEqual(Decision.inconclusive, report.decision);
}

test "a disabled policy compares every pair" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null });
    defer scenario.arena.deinit();
    const rows = [_]RunRow{
        makeRowSteal(.baseline, 1, 100, 10),
        makeRowSteal(.candidate, 1, 101, 900),
        makeRowSteal(.baseline, 2, 100, 10),
        makeRowSteal(.candidate, 2, 101, 900),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expect(!report.steal.gated);
    try testing.expectEqual(@as(u32, 2), report.steal.clean_pairs);
    try testing.expectEqual(@as(u32, 0), report.steal.excluded_pairs);
}

test "the p999 tail gate fails a regression beyond the baseline spread" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{
        .wakeup_p99_max_regression_pct = 10,
        .wakeup_p999_max_regression_pct = 30,
        .missed_deadline_max = 0,
        .throughput_min_ratio = null,
    });
    defer scenario.arena.deinit();
    const rows = [_]RunRow{
        makeTailRow(.baseline, 1, 100, 110),
        makeTailRow(.candidate, 1, 100, 300),
        makeTailRow(.baseline, 2, 100, 110),
        makeTailRow(.candidate, 2, 100, 300),
        makeTailRow(.baseline, 3, 100, 110),
        makeTailRow(.candidate, 3, 100, 300),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expectEqual(Decision.fail, report.decision);
    try testing.expect(report.deltas.wakeup_p999_pct != null);
    var mentions_p999 = false;
    for (report.reasons) |reason| {
        if (std.mem.indexOf(u8, reason, "p999") != null) mentions_p999 = true;
    }
    try testing.expect(mentions_p999);
}

test "p999 above the limit but inside the baseline noise is inconclusive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{
        .wakeup_p99_max_regression_pct = 10,
        .wakeup_p999_max_regression_pct = 30,
        .missed_deadline_max = 0,
        .throughput_min_ratio = null,
    });
    defer scenario.arena.deinit();
    const rows = [_]RunRow{
        makeTailRow(.baseline, 1, 100, 100),
        makeTailRow(.candidate, 1, 100, 300),
        makeTailRow(.baseline, 2, 100, 200),
        makeTailRow(.candidate, 2, 100, 300),
        makeTailRow(.baseline, 3, 100, 300),
        makeTailRow(.candidate, 3, 100, 300),
    };
    const report = try evaluate(allocator, scenario, &rows);
    // Baseline p999 median 200, spread 100%; candidate 300 is +50%.
    try testing.expectEqual(Decision.inconclusive, report.decision);
    try testing.expect(report.noise_p999_pct != null and report.noise_p999_pct.? == 100.0);
}

test "the tail gate is off by default and p999 evidence stays empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{
        .wakeup_p99_max_regression_pct = 10,
        .missed_deadline_max = 0,
        .throughput_min_ratio = null,
    });
    defer scenario.arena.deinit();
    const rows = [_]RunRow{
        makeTailRow(.baseline, 1, 100, 110),
        makeTailRow(.candidate, 1, 100, 300),
        makeTailRow(.baseline, 2, 100, 110),
        makeTailRow(.candidate, 2, 100, 300),
        makeTailRow(.baseline, 3, 100, 110),
        makeTailRow(.candidate, 3, 100, 300),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expectEqual(Decision.pass, report.decision);
    try testing.expectEqual(@as(?f64, null), report.deltas.wakeup_p999_pct);
    try testing.expectEqual(@as(?f64, null), report.noise_p999_pct);
}

test "a p99 failure stays a failure when the tail passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenarioWith(.{
        .wakeup_p99_max_regression_pct = 10,
        .wakeup_p999_max_regression_pct = 30,
        .missed_deadline_max = 0,
        .throughput_min_ratio = null,
    });
    defer scenario.arena.deinit();
    const rows = [_]RunRow{
        makeTailRow(.baseline, 1, 100, 110),
        makeTailRow(.candidate, 1, 200, 120),
        makeTailRow(.baseline, 2, 100, 110),
        makeTailRow(.candidate, 2, 200, 120),
        makeTailRow(.baseline, 3, 100, 110),
        makeTailRow(.candidate, 3, 200, 120),
    };
    const report = try evaluate(allocator, scenario, &rows);
    try testing.expectEqual(Decision.fail, report.decision);
}
