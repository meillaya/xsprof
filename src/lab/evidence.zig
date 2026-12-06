//! Canonical A/B evidence files.
//!
//! JSON is written with the core canonical writer (keys strictly ascending,
//! compact separators, trailing newline). `report.md` is the one human file.
//! The guest's own `workload.json` is copied byte-for-byte after validation;
//! this module never invents a metric.

const std = @import("std");
const attribution = @import("attribution.zig");
const decision = @import("decision.zig");
const json = @import("../core/json.zig");
const scenario_mod = @import("scenario.zig");

const Writer = std.Io.Writer;

pub const MutationFact = struct {
    id: []const u8,
    key: []const u8,
    before: []const u8,
    after: []const u8,
    restored: bool,
};

pub const GuestFacts = struct {
    arm: scenario_mod.ArmKind,
    run: u32,
    vm: []const u8,
    image: []const u8,
    kernel: []const u8,
    kernel_lib: []const u8,
    kernel_sha256: []const u8,
    workload_sha256: []const u8,
    agent_sha256: []const u8,
    cmdline: []const u8,
    mutations: []const MutationFact,
    /// Hex SHA-256 of the staged sched_ext scheduler, or "" when this arm ran
    /// the kernel's default scheduler classes.
    scheduler_artifact_sha256: []const u8 = "",
};

fn writeBytes(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

/// `lab/scenario.json`: the canonical scenario that ran.
pub fn writeScenario(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, scenario: scenario_mod.Scenario) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/scenario.json", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    try scenario_mod.writeCanonical(&text.writer, scenario);
    try writeBytes(io, path, text.written());
}

/// `DIR/<arm>/run-N/guest.json`: kernel identity, input hashes, and the arm's
/// mutation ledger as proven by the guest's own markers.
pub fn writeGuest(io: std.Io, allocator: std.mem.Allocator, run_dir: []const u8, facts: GuestFacts) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/guest.json", .{run_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    var mutation_values = try allocator.alloc(json.Value, facts.mutations.len);
    defer allocator.free(mutation_values);
    var mutation_entries = try allocator.alloc([5]json.Entry, facts.mutations.len);
    defer allocator.free(mutation_entries);
    for (facts.mutations, 0..) |mutation, index| {
        mutation_entries[index] = .{
            .{ .key = "after", .value = .{ .string = mutation.after } },
            .{ .key = "before", .value = .{ .string = mutation.before } },
            .{ .key = "id", .value = .{ .string = mutation.id } },
            .{ .key = "key", .value = .{ .string = mutation.key } },
            .{ .key = "restored", .value = .{ .boolean = mutation.restored } },
        };
        mutation_values[index] = .{ .object = &mutation_entries[index] };
    }
    try json.write(&text.writer, .{ .object = &.{
        .{ .key = "agent_sha256", .value = .{ .string = facts.agent_sha256 } },
        .{ .key = "arm", .value = .{ .string = facts.arm.name() } },
        .{ .key = "cmdline", .value = .{ .string = facts.cmdline } },
        .{ .key = "image", .value = .{ .string = facts.image } },
        .{ .key = "kernel", .value = .{ .string = facts.kernel } },
        .{ .key = "kernel_lib", .value = .{ .string = facts.kernel_lib } },
        .{ .key = "kernel_sha256", .value = .{ .string = facts.kernel_sha256 } },
        .{ .key = "mutations", .value = .{ .array = mutation_values } },
        .{ .key = "run", .value = .{ .unsigned = facts.run } },
        .{ .key = "scheduler_artifact_sha256", .value = .{ .string = facts.scheduler_artifact_sha256 } },
        .{ .key = "vm", .value = .{ .string = facts.vm } },
        .{ .key = "workload_sha256", .value = .{ .string = facts.workload_sha256 } },
    } });
    try text.writer.writeByte('\n');
    try writeBytes(io, path, text.written());
}

/// `lab/evidence.jsonl`: one row per arm/run, in run order.
pub fn writeEvidence(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, rows: []const decision.RunRow) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/evidence.jsonl", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    for (rows) |row| {
        try json.write(&text.writer, .{ .object = &.{
            .{ .key = "arm", .value = .{ .string = row.arm.name() } },
            .{ .key = "elapsed_us", .value = .{ .unsigned = row.elapsed_us } },
            .{ .key = "kernel", .value = .{ .string = row.kernel } },
            .{ .key = "kernel_sha256", .value = .{ .string = row.kernel_sha256 } },
            .{ .key = "max_us", .value = .{ .unsigned = row.max_us } },
            .{ .key = "missed", .value = .{ .unsigned = row.missed } },
            .{ .key = "outlier_count", .value = .{ .unsigned = row.outliers.len } },
            .{ .key = "p50_us", .value = .{ .unsigned = row.p50_us } },
            .{ .key = "p999_us", .value = .{ .unsigned = row.p999_us } },
            .{ .key = "p99_us", .value = .{ .unsigned = row.p99_us } },
            .{ .key = "run", .value = .{ .unsigned = row.run } },
            .{ .key = "samples", .value = .{ .unsigned = row.samples } },
            .{ .key = "steal_delta_jiffies", .value = optUint(row.steal_delta_jiffies) },
            .{ .key = "workload_sha256", .value = .{ .string = row.workload_sha256 } },
        } });
        try text.writer.writeByte('\n');
    }
    try writeBytes(io, path, text.written());
}

fn statsValue(stats: decision.ArmStats, entries: *[7]json.Entry) json.Value {
    entries.* = .{
        .{ .key = "max_us", .value = .{ .unsigned = stats.max_us } },
        .{ .key = "missed", .value = .{ .unsigned = stats.missed } },
        .{ .key = "p50_us", .value = .{ .unsigned = stats.p50_us } },
        .{ .key = "p999_us", .value = .{ .unsigned = stats.p999_us } },
        .{ .key = "p99_us", .value = .{ .unsigned = stats.p99_us } },
        .{ .key = "runs", .value = .{ .unsigned = stats.runs } },
        .{ .key = "samples", .value = .{ .unsigned = stats.samples } },
    };
    return .{ .object = entries };
}

fn optFloat(value: ?f64) json.Value {
    return if (value) |number| .{ .float = number } else .nul;
}

fn optUint(value: ?u64) json.Value {
    return if (value) |number| .{ .unsigned = number } else .nul;
}

/// `lab/compare.json`: the per-metric deltas, the baseline noise floor, the
/// scenario thresholds, and the decision.
pub fn writeCompare(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, scenario: scenario_mod.Scenario, report: decision.Report) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/compare.json", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    var reason_values = try allocator.alloc(json.Value, report.reasons.len);
    defer allocator.free(reason_values);
    for (report.reasons, 0..) |reason, index| reason_values[index] = .{ .string = reason };
    var baseline_entries: [7]json.Entry = undefined;
    var candidate_entries: [7]json.Entry = undefined;
    // Keys are strictly ascending; p999 sorts before p99. The p999 entries are
    // present only when the scenario enables the tail gate, so an existing
    // compare document stays byte-identical.
    var deltas: [4]json.Entry = undefined;
    var deltas_count: usize = 0;
    deltas[deltas_count] = .{ .key = "missed_deadlines", .value = .{ .integer = report.deltas.missed_deadlines } };
    deltas_count += 1;
    deltas[deltas_count] = .{ .key = "throughput_ratio", .value = optFloat(report.deltas.throughput_ratio) };
    deltas_count += 1;
    if (report.deltas.wakeup_p999_pct) |value| {
        deltas[deltas_count] = .{ .key = "wakeup_p999_pct", .value = .{ .float = value } };
        deltas_count += 1;
    }
    deltas[deltas_count] = .{ .key = "wakeup_p99_pct", .value = .{ .float = report.deltas.wakeup_p99_pct } };
    deltas_count += 1;

    var thresholds: [4]json.Entry = undefined;
    var thresholds_count: usize = 0;
    thresholds[thresholds_count] = .{ .key = "missed_deadline_max", .value = .{ .unsigned = scenario.decide.missed_deadline_max } };
    thresholds_count += 1;
    thresholds[thresholds_count] = .{ .key = "throughput_min_ratio", .value = optFloat(scenario.decide.throughput_min_ratio) };
    thresholds_count += 1;
    if (scenario.decide.wakeup_p999_max_regression_pct) |value| {
        thresholds[thresholds_count] = .{ .key = "wakeup_p999_max_regression_pct", .value = .{ .unsigned = value } };
        thresholds_count += 1;
    }
    thresholds[thresholds_count] = .{ .key = "wakeup_p99_max_regression_pct", .value = .{ .unsigned = scenario.decide.wakeup_p99_max_regression_pct } };
    thresholds_count += 1;

    var noise_entries: [2]json.Entry = undefined;
    var noise_count: usize = 0;
    if (report.noise_p999_pct) |value| {
        noise_entries[noise_count] = .{ .key = "wakeup_p999_pct", .value = .{ .float = value } };
        noise_count += 1;
    }
    noise_entries[noise_count] = .{ .key = "wakeup_p99_pct", .value = .{ .float = report.noise_p99_pct } };
    noise_count += 1;
    const steal = [_]json.Entry{
        .{ .key = "clean_pairs", .value = .{ .unsigned = report.steal.clean_pairs } },
        .{ .key = "excluded_pairs", .value = .{ .unsigned = report.steal.excluded_pairs } },
        .{ .key = "gated", .value = .{ .boolean = report.steal.gated } },
        .{ .key = "max_pair_delta_jiffies", .value = .{ .unsigned = report.steal.max_pair_delta_jiffies } },
        .{ .key = "min_clean_pairs", .value = .{ .unsigned = report.steal.min_clean_pairs } },
    };
    try json.write(&text.writer, .{ .object = &.{
        .{ .key = "baseline", .value = statsValue(report.baseline, &baseline_entries) },
        .{ .key = "candidate", .value = statsValue(report.candidate, &candidate_entries) },
        .{ .key = "decision", .value = .{ .string = report.decision.upper() } },
        .{ .key = "deltas", .value = .{ .object = deltas[0..deltas_count] } },
        .{ .key = "host_mutation", .value = .{ .boolean = false } },
        .{ .key = "noise", .value = .{ .object = noise_entries[0..noise_count] } },
        .{ .key = "reasons", .value = .{ .array = reason_values } },
        .{ .key = "schema", .value = .{ .string = "xsprof/ab-compare/v1" } },
        .{ .key = "steal", .value = .{ .object = &steal } },
        .{ .key = "thresholds", .value = .{ .object = thresholds[0..thresholds_count] } },
    } });
    try text.writer.writeByte('\n');
    try writeBytes(io, path, text.written());
}

fn fmtOptional(w: *Writer, comptime fmt: []const u8, value: ?f64) Writer.Error!void {
    if (value) |number| try w.print(fmt, .{number}) else try w.writeAll("n/a");
}

/// `report.md`: the short human report beside the canonical files.
pub fn writeReport(io: std.Io, allocator: std.mem.Allocator, out_dir: []const u8, scenario: scenario_mod.Scenario, report: decision.Report) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/report.md", .{out_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    const w = &text.writer;
    try w.print("# xsprof A/B report\n\nDecision: **{s}**\n\n", .{report.decision.upper()});
    try w.writeAll("| arm | runs | samples | missed | p50 µs | p99 µs | p999 µs | max µs |\n");
    try w.writeAll("|:---|---:|---:|---:|---:|---:|---:|---:|\n");
    for ([_]struct { name: []const u8, stats: decision.ArmStats }{
        .{ .name = "baseline", .stats = report.baseline },
        .{ .name = "candidate", .stats = report.candidate },
    }) |arm| {
        try w.print(
            "| {s} | {d} | {d} | {d} | {d} | {d} | {d} | {d} |\n",
            .{ arm.name, arm.stats.runs, arm.stats.samples, arm.stats.missed, arm.stats.p50_us, arm.stats.p99_us, arm.stats.p999_us, arm.stats.max_us },
        );
    }
    try w.print("\nBaseline p99 noise floor: {d:.1}%\n", .{report.noise_p99_pct});
    if (report.noise_p999_pct) |noise| {
        try w.print("Baseline p999 noise floor: {d:.1}%\n", .{noise});
    }
    if (report.steal.gated) {
        try w.print(
            "Steal policy: {d} clean / {d} excluded pair(s) at a {d}-jiffy pair delta (need {d})\n",
            .{ report.steal.clean_pairs, report.steal.excluded_pairs, report.steal.max_pair_delta_jiffies, report.steal.min_clean_pairs },
        );
    } else {
        try w.print("Steal policy: off ({d} paired run(s) compared)\n", .{report.steal.clean_pairs});
    }
    try w.print("p99 delta: {d:.1}%\n", .{report.deltas.wakeup_p99_pct});
    if (report.deltas.wakeup_p999_pct) |delta| {
        try w.print("p999 delta: {d:.1}%\n", .{delta});
    }
    try w.print("Missed-deadline delta: {d}\n", .{report.deltas.missed_deadlines});
    try w.writeAll("Throughput ratio: ");
    try fmtOptional(w, "{d:.3}", report.deltas.throughput_ratio);
    try w.writeAll("\n\n");
    try w.writeAll("## Reasons\n\n");
    for (report.reasons) |reason| try w.print("- {s}\n", .{reason});
    try w.print(
        "\n## Inputs\n\n- baseline kernel: `{s}`\n- candidate kernel: `{s}`\n- runs per arm: {d}\n- workload: {d} threads, {d} µs period, {d} s measured, {d} s warmup, {d} load threads\n",
        .{ scenario.baseline.kernel_lib, scenario.candidate.kernel_lib, scenario.runs, scenario.workload.threads, scenario.workload.period_us, scenario.workload.seconds, scenario.workload.warmup_seconds, scenario.workload.load_threads },
    );
    try writeBytes(io, path, text.written());
}

/// `DIR/<arm>/run-N/attribution.json`: the worst retained wakeups joined to
/// the guest's scheduler capture. Evidence only, never a decision input.
pub fn writeAttribution(io: std.Io, allocator: std.mem.Allocator, run_dir: []const u8, result: attribution.Result) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/attribution.json", .{run_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    try attribution.write(&text.writer, result);
    try writeBytes(io, path, text.written());
}

/// `DIR/<arm>/run-N/scheduler.json`: the guest's own verdict on the sched_ext
/// scheduler it ran, copied through the verified guest boundary.
pub fn writeScheduler(io: std.Io, allocator: std.mem.Allocator, run_dir: []const u8, bytes: []const u8) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/scheduler.json", .{run_dir});
    try writeBytes(io, path, bytes);
}

const testing = std.testing;

test "evidence row is canonical" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..len]);
    try writeEvidence(testing.io, allocator, root, &.{.{
        .arm = .baseline,
        .run = 1,
        .kernel = "6.18.60",
        .kernel_sha256 = "aa",
        .workload_sha256 = "bb",
        .samples = 2000,
        .missed = 0,
        .p50_us = 10,
        .p99_us = 40,
        .p999_us = 80,
        .max_us = 120,
        .elapsed_us = 2_000_000,
    }});
    const path = try std.fmt.allocPrint(allocator, "{s}/evidence.jsonl", .{root});
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(4096));
    try testing.expectEqualStrings(
        "{\"arm\":\"baseline\",\"elapsed_us\":2000000,\"kernel\":\"6.18.60\",\"kernel_sha256\":\"aa\"," ++
            "\"max_us\":120,\"missed\":0,\"outlier_count\":0,\"p50_us\":10,\"p999_us\":80,\"p99_us\":40,\"run\":1," ++
            "\"samples\":2000,\"steal_delta_jiffies\":null,\"workload_sha256\":\"bb\"}\n",
        text,
    );
}

test "guest facts are canonical" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..len]);
    try writeGuest(testing.io, allocator, root, .{
        .arm = .candidate,
        .run = 2,
        .vm = "xsprof-ab-candidate-r2",
        .image = "alpine",
        .kernel = "6.18.60",
        .kernel_lib = "/k/candidate",
        .kernel_sha256 = "cc",
        .workload_sha256 = "dd",
        .agent_sha256 = "ee",
        .cmdline = "console=ttyS0 root=/dev/vda",
        .mutations = &.{.{ .id = "m1", .key = "vm.swappiness", .before = "60", .after = "10", .restored = true }},
    });
    const path = try std.fmt.allocPrint(allocator, "{s}/guest.json", .{root});
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(4096));
    try testing.expect(std.mem.startsWith(u8, text, "{\"agent_sha256\":\"ee\",\"arm\":\"candidate\""));
    try testing.expect(std.mem.indexOf(u8, text, "\"mutations\":[{\"after\":\"10\",\"before\":\"60\",\"id\":\"m1\",\"key\":\"vm.swappiness\",\"restored\":true}]") != null);
}

test "compare document carries decision, deltas, noise, and thresholds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..len]);
    var scenario = scenario_mod.Scenario{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .runs = 3,
        .image = "alpine",
        .cpus = 2,
        .memory_mib = 1024,
        .baseline = .{ .kernel_lib = "a", .mutations = &.{} },
        .candidate = .{ .kernel_lib = "b", .mutations = &.{} },
        .workload = .{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 },
        .capture = null,
        .decide = .{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = 0.95 },
    };
    defer scenario.arena.deinit();
    const report = decision.Report{
        .decision = .pass,
        .reasons = &.{"ok"},
        .baseline = .{ .runs = 3, .samples = 2000, .missed = 0, .p50_us = 10, .p99_us = 100, .p999_us = 150, .max_us = 200 },
        .candidate = .{ .runs = 3, .samples = 1999, .missed = 0, .p50_us = 11, .p99_us = 101, .p999_us = 151, .max_us = 201 },
        .deltas = .{ .wakeup_p99_pct = 1.0, .missed_deadlines = 0, .throughput_ratio = 0.9995 },
        .noise_p99_pct = 2.0,
        .steal = .{ .gated = false, .clean_pairs = 3, .excluded_pairs = 0, .max_pair_delta_jiffies = 0, .min_clean_pairs = 1 },
    };
    try writeCompare(testing.io, allocator, root, scenario, report);
    const path = try std.fmt.allocPrint(allocator, "{s}/compare.json", .{root});
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(64 * 1024));
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    const root_object = parsed.value.object;
    try testing.expectEqualStrings("xsprof/ab-compare/v1", root_object.get("schema").?.string);
    try testing.expectEqualStrings("PASS", root_object.get("decision").?.string);
    try testing.expectEqual(false, root_object.get("host_mutation").?.bool);
    const noise_value = root_object.get("noise").?.object.get("wakeup_p99_pct").?;
    const noise: f64 = switch (noise_value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(noise == 2.0);
    // The tail gate was not enabled: no p999 fields, so the document is
    // byte-compatible with pre-2.3 evidence.
    try testing.expect(root_object.get("deltas").?.object.get("wakeup_p999_pct") == null);
    try testing.expect(root_object.get("noise").?.object.get("wakeup_p999_pct") == null);
    try testing.expect(root_object.get("thresholds").?.object.get("wakeup_p999_max_regression_pct") == null);
}

test "compare and report carry the p999 tail gate when enabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..len]);
    var scenario = scenario_mod.Scenario{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .runs = 3,
        .image = "alpine",
        .cpus = 2,
        .memory_mib = 1024,
        .baseline = .{ .kernel_lib = "a", .mutations = &.{} },
        .candidate = .{ .kernel_lib = "b", .mutations = &.{} },
        .workload = .{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 },
        .capture = null,
        .decide = .{ .wakeup_p99_max_regression_pct = 10, .wakeup_p999_max_regression_pct = 30, .missed_deadline_max = 0, .throughput_min_ratio = null },
    };
    defer scenario.arena.deinit();
    const report = decision.Report{
        .decision = .fail,
        .reasons = &.{"candidate p999 wakeup latency regressed 50.0%"},
        .baseline = .{ .runs = 3, .samples = 2000, .missed = 0, .p50_us = 10, .p99_us = 100, .p999_us = 150, .max_us = 200 },
        .candidate = .{ .runs = 3, .samples = 1999, .missed = 0, .p50_us = 11, .p99_us = 101, .p999_us = 225, .max_us = 300 },
        .deltas = .{ .wakeup_p99_pct = 1.0, .wakeup_p999_pct = 50.0, .missed_deadlines = 0, .throughput_ratio = null },
        .noise_p99_pct = 2.0,
        .noise_p999_pct = 10.0,
        .steal = .{ .gated = false, .clean_pairs = 3, .excluded_pairs = 0, .max_pair_delta_jiffies = 0, .min_clean_pairs = 1 },
    };
    try writeCompare(testing.io, allocator, root, scenario, report);
    const path = try std.fmt.allocPrint(allocator, "{s}/compare.json", .{root});
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(64 * 1024));
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    const root_object = parsed.value.object;
    try testing.expect(root_object.get("deltas").?.object.get("wakeup_p999_pct") != null);
    try testing.expect(root_object.get("noise").?.object.get("wakeup_p999_pct") != null);
    try testing.expect(root_object.get("thresholds").?.object.get("wakeup_p999_max_regression_pct") != null);
    // Keys are ascending: p999 precedes p99 in the serialized text.
    const p999_at = std.mem.indexOf(u8, text, "\"wakeup_p999_pct\"").?;
    const p99_at = std.mem.indexOf(u8, text, "\"wakeup_p99_pct\"").?;
    try testing.expect(p999_at < p99_at);

    try writeReport(testing.io, allocator, root, scenario, report);
    const report_path = try std.fmt.allocPrint(allocator, "{s}/report.md", .{root});
    const report_text = try std.Io.Dir.cwd().readFileAlloc(testing.io, report_path, allocator, .limited(64 * 1024));
    try testing.expect(std.mem.indexOf(u8, report_text, "Baseline p999 noise floor: 10.0%") != null);
    try testing.expect(std.mem.indexOf(u8, report_text, "p999 delta: 50.0%") != null);
}
