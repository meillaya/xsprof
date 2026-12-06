//! `xsprof ab SCENARIO --out DIR`: the two-arm A/B product.
//!
//! Runs the same workload on a baseline and a candidate microVM, each booting
//! its own kernel library from its own state/lib directory, with optional
//! per-arm sysctl mutations. Runs are interleaved (the arm order alternates),
//! medians are compared against a baseline noise floor, and the lab writes
//! canonical per-run evidence, a compare document, and a short report.
//!
//! Every machine is stopped and deleted before its run returns; a refusal
//! leaves no partial PASS and no invented metric.

const std = @import("std");
const arm_mod = @import("arm.zig");
const backend = @import("backend.zig");
const common = @import("common.zig");
const decision = @import("decision.zig");
const evidence = @import("evidence.zig");
const scenario_mod = @import("scenario.zig");

pub const Options = struct {
    scenario_path: []const u8,
    out: []const u8,
    /// Injectable probe path for tests; production uses /dev/kvm.
    probe_options: backend.Options = .{},
    /// Injectable name tag for deterministic tests; production uses the clock.
    name_tag: ?[]const u8 = null,
};

pub const Summary = struct {
    out: []const u8,
    decision: decision.Decision,
    reasons: []const []const u8,
    baseline_kernel_sha256: [64]u8,
    candidate_kernel_sha256: [64]u8,
    baseline_p99_us: u64,
    candidate_p99_us: u64,
    noise_p99_pct: f64,
    wakeup_p99_pct: f64,
};

pub const Result = union(enum) {
    ok: Summary,
    refused: []const u8,
};

fn refusedText(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Result {
    return .{ .refused = try std.fmt.allocPrint(allocator, fmt, args) };
}

fn mutationSetsEqual(a: scenario_mod.Arm, b: scenario_mod.Arm) bool {
    if (a.mutations.len != b.mutations.len) return false;
    for (a.mutations) |mutation| {
        var found = false;
        for (b.mutations) |other| {
            if (std.mem.eql(u8, mutation.key, other.key) and std.mem.eql(u8, mutation.value, other.value)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// Resolve a scheduler artifact and refuse one that cannot be a scheduler
/// before any output directory or VM exists: it must be a readable regular
/// file inside the size bound. The arm re-checks the staged copy.
fn resolveSchedulerArtifact(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: ?[]const u8,
) !?[]const u8 {
    const raw = path orelse return null;
    const absolute = try common.absolutePath(io, allocator, raw);
    const stat = std.Io.Dir.cwd().statFile(io, absolute, .{ .follow_symlinks = false }) catch
        return error.SchedulerArtifactUnreadable;
    if (stat.kind != .file) return error.SchedulerArtifactNotAFile;
    if (stat.size > arm_mod.max_scheduler_bytes) return error.SchedulerArtifactTooLarge;
    return absolute;
}

fn rowLessThan(_: void, a: decision.RunRow, b: decision.RunRow) bool {
    if (a.run != b.run) return a.run < b.run;
    if (a.arm == b.arm) return false;
    return a.arm == .baseline;
}

/// Run one A/B scenario. The caller owns the returned strings' arena.
pub fn run(io: std.Io, allocator: std.mem.Allocator, env: *const std.process.Environ.Map, opts: Options) !Result {
    const scenario_text = std.Io.Dir.cwd().readFileAlloc(io, opts.scenario_path, allocator, .limited(scenario_mod.max_scenario_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return refusedText(allocator, "scenario is larger than {d} bytes", .{scenario_mod.max_scenario_bytes}),
        error.FileNotFound => return refusedText(allocator, "scenario not found: {s}", .{opts.scenario_path}),
        else => return err,
    };
    var diag: scenario_mod.Diag = .{};
    var scenario = scenario_mod.parse(allocator, scenario_text, &diag) catch {
        return .{ .refused = try allocator.dupe(u8, diag.message()) };
    };
    defer scenario.deinit();

    const baseline_kernel = try common.absolutePath(io, allocator, scenario.baseline.kernel_lib);
    const candidate_kernel = try common.absolutePath(io, allocator, scenario.candidate.kernel_lib);
    const probe = try backend.probe(io, allocator, env, .{ .baseline = baseline_kernel, .candidate = candidate_kernel }, opts.probe_options);
    const backend_info = switch (probe) {
        .ready => |info| info,
        .refused => |reason| return .{ .refused = try allocator.dupe(u8, reason.text()) },
    };

    const baseline_sha = common.sha256File(io, baseline_kernel) catch |err| {
        return refusedText(allocator, "cannot hash the baseline kernel library: {s}", .{@errorName(err)});
    };
    const candidate_sha = common.sha256File(io, candidate_kernel) catch |err| {
        return refusedText(allocator, "cannot hash the candidate kernel library: {s}", .{@errorName(err)});
    };
    const baseline_scheduler = resolveSchedulerArtifact(io, allocator, scenario.baseline.scheduler_artifact) catch |err| {
        return refusedText(allocator, "the baseline scheduler artifact is unusable: {s}", .{@errorName(err)});
    };
    const candidate_scheduler = resolveSchedulerArtifact(io, allocator, scenario.candidate.scheduler_artifact) catch |err| {
        return refusedText(allocator, "the candidate scheduler artifact is unusable: {s}", .{@errorName(err)});
    };
    const baseline_scheduler_sha: ?[]const u8 = if (baseline_scheduler) |path| blk: {
        const digest = common.sha256File(io, path) catch |err| {
            return refusedText(allocator, "cannot hash the baseline scheduler artifact: {s}", .{@errorName(err)});
        };
        break :blk try allocator.dupe(u8, &digest);
    } else null;
    const candidate_scheduler_sha: ?[]const u8 = if (candidate_scheduler) |path| blk: {
        const digest = common.sha256File(io, path) catch |err| {
            return refusedText(allocator, "cannot hash the candidate scheduler artifact: {s}", .{@errorName(err)});
        };
        break :blk try allocator.dupe(u8, &digest);
    } else null;

    const same_scheduler = if (baseline_scheduler_sha != null and candidate_scheduler_sha != null)
        std.mem.eql(u8, baseline_scheduler_sha.?, candidate_scheduler_sha.?)
    else
        baseline_scheduler_sha == null and candidate_scheduler_sha == null;
    if (std.mem.eql(u8, &baseline_sha, &candidate_sha) and
        mutationSetsEqual(scenario.baseline, scenario.candidate) and same_scheduler)
    {
        return refusedText(allocator, "baseline and candidate are identical (same kernel library hash, mutations and scheduler): nothing to compare", .{});
    }

    const guest_bin = try common.absolutePath(io, allocator, backend_info.guest_bin);
    const workload_bin = try common.absolutePath(io, allocator, backend_info.workload_bin);
    const guest_sha = common.sha256File(io, guest_bin) catch |err| {
        return refusedText(allocator, "cannot hash the guest agent: {s}", .{@errorName(err)});
    };
    const workload_sha = common.sha256File(io, workload_bin) catch |err| {
        return refusedText(allocator, "cannot hash the workload runner: {s}", .{@errorName(err)});
    };

    const out = try common.absolutePath(io, allocator, opts.out);
    const out_exists = blk: {
        std.Io.Dir.accessAbsolute(io, out, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return refusedText(allocator, "cannot use output directory {s}", .{out}),
        };
        break :blk true;
    };
    if (out_exists) return refusedText(allocator, "output directory already exists: {s}", .{out});

    const lab_root = try common.join(allocator, out, ".lab");
    const lab_dir = try common.join(allocator, out, "lab");
    try common.createDirs(io, &.{
        out,
        lab_root,
        lab_dir,
        try common.join(allocator, out, "baseline"),
        try common.join(allocator, out, "candidate"),
    });
    try evidence.writeScenario(io, allocator, lab_dir, scenario);

    const now = @max(0, std.Io.Clock.now(.real, io).nanoseconds);
    const tag = opts.name_tag orelse try std.fmt.allocPrint(allocator, "{d}", .{@divTrunc(now, std.time.ns_per_ms)});

    var rows = std.ArrayList(decision.RunRow).empty;
    var baseline_kernel_seen: ?[]const u8 = null;
    var candidate_kernel_seen: ?[]const u8 = null;

    var run_index: u32 = 1;
    while (run_index <= scenario.runs) : (run_index += 1) {
        const baseline_first = (run_index % 2) == 1;
        var order = [_]scenario_mod.ArmKind{ .baseline, .candidate };
        if (!baseline_first) order = .{ .candidate, .baseline };
        for (order) |arm_kind| {
            const result = try arm_mod.run(io, allocator, .{
                .scenario = &scenario,
                .arm = arm_kind,
                .run = run_index,
                .out_dir = out,
                .lab_root = lab_root,
                .backend = backend_info,
                .host_env = env,
                .kernel_lib = if (arm_kind == .baseline) baseline_kernel else candidate_kernel,
                .kernel_sha256 = if (arm_kind == .baseline) baseline_sha else candidate_sha,
                .guest_sha256 = guest_sha,
                .workload_sha256 = workload_sha,
                .scheduler_artifact = if (arm_kind == .baseline) baseline_scheduler else candidate_scheduler,
                .scheduler_sha256 = if (arm_kind == .baseline) baseline_scheduler_sha else candidate_scheduler_sha,
                .name_tag = tag,
            });
            const row = switch (result) {
                .ok => |value| value,
                .refused => |reason| return .{ .refused = reason },
            };
            const seen = switch (arm_kind) {
                .baseline => &baseline_kernel_seen,
                .candidate => &candidate_kernel_seen,
            };
            if (seen.*) |expected_kernel| {
                if (!std.mem.eql(u8, expected_kernel, row.kernel)) {
                    return refusedText(
                        allocator,
                        "the {s} arm reported kernel {s} in run {d} but {s} earlier; its kernel library was not applied consistently",
                        .{ arm_kind.name(), row.kernel, run_index, expected_kernel },
                    );
                }
            } else {
                seen.* = row.kernel;
            }
            try rows.append(allocator, row);
        }
    }

    std.mem.sort(decision.RunRow, rows.items, {}, rowLessThan);
    const report = decision.evaluate(allocator, scenario, rows.items) catch |err| {
        return refusedText(allocator, "the evidence cannot support the requested decision: {s}", .{@errorName(err)});
    };
    try evidence.writeEvidence(io, allocator, lab_dir, rows.items);
    try evidence.writeCompare(io, allocator, lab_dir, scenario, report);
    try evidence.writeReport(io, allocator, out, scenario, report);

    return .{ .ok = .{
        .out = out,
        .decision = report.decision,
        .reasons = report.reasons,
        .baseline_kernel_sha256 = baseline_sha,
        .candidate_kernel_sha256 = candidate_sha,
        .baseline_p99_us = report.baseline.p99_us,
        .candidate_p99_us = report.candidate.p99_us,
        .noise_p99_pct = report.noise_p99_pct,
        .wakeup_p99_pct = report.deltas.wakeup_p99_pct,
    } };
}

const testing = std.testing;

test "identical arms and identical mutation sets are recognised" {
    const arm_a = scenario_mod.Arm{ .kernel_lib = "a", .mutations = &.{.{ .id = "m1", .key = "vm.swappiness", .value = "10" }} };
    const arm_b = scenario_mod.Arm{ .kernel_lib = "b", .mutations = &.{.{ .id = "m2", .key = "vm.swappiness", .value = "10" }} };
    const arm_c = scenario_mod.Arm{ .kernel_lib = "c", .mutations = &.{.{ .id = "m1", .key = "vm.swappiness", .value = "20" }} };
    try testing.expect(mutationSetsEqual(arm_a, arm_b));
    try testing.expect(!mutationSetsEqual(arm_a, arm_c));
    try testing.expect(!mutationSetsEqual(arm_a, .{ .kernel_lib = "d", .mutations = &.{} }));
}

test {
    _ = @import("ab_test.zig");
}
