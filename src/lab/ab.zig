//! `xsprof lab ab SCENARIO --out DIR`: branch A/B experiments.
//!
//! One branchable source VM records the baseline window with no mutation, then
//! smolvm branches the running source into an independent CoW child. The child
//! gets the same capture after the scenario's allowlisted mutations are applied
//! and verified; the source stays unmutated. Both windows are kept, each gets
//! the normal incident bundle, and a standard `xsprof/compare/v1` report is
//! written from the same analysis path.
//!
//! Fail-closed: the M0 probe and out-dir guard run first, bpf scenarios are
//! refused rather than silently ignored, a branch that cannot start or never
//! becomes ready refuses with smolvm's own line, and both machines are
//! stopped/deleted on every path. There is no fabricated half of an A/B.

const std = @import("std");
const backend = @import("backend.zig");
const common = @import("common.zig");
const compare_mod = @import("../analyze/compare.zig");
const evidence = @import("evidence.zig");
const incident_bundle = @import("../incident/bundle.zig");
const journal = @import("../stream/journal.zig");
const markers_mod = @import("markers.zig");
const metrics_mod = @import("../analyze/metrics.zig");
const scenario_mod = @import("scenario.zig");
const smolvm = @import("smolvm.zig");
const state_paths = @import("../platform/state_paths.zig");

const readiness_attempts: usize = 40;
const readiness_delay_ms: u64 = 250;

pub const Options = struct {
    scenario_path: []const u8,
    out: []const u8,
    /// Injectable probe path for tests; production uses /dev/kvm.
    probe_options: backend.Options = .{},
    /// Injectable machine-name tag for deterministic tests; production uses
    /// the run clock in milliseconds.
    name_tag: ?[]const u8 = null,
};

pub const Summary = struct {
    out: []const u8,
    source_vm: []const u8,
    child_vm: []const u8,
    kernel: []const u8,
    mutations: usize,
    baseline_events: usize,
    branch_events: usize,
    baseline_bytes: u64,
    branch_bytes: u64,
};

pub const Result = union(enum) {
    ok: Summary,
    refused: []const u8,
};

fn refusedText(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Result {
    const text = try std.fmt.allocPrint(allocator, fmt, args);
    return .{ .refused = text };
}

/// The recorder command for one role. Tracepoint flags follow the scenario,
/// exactly like `lab run`, so a wakeup scenario captures wakeups in both arms.
fn recordCommand(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario, output: []const u8) ![]const u8 {
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    try text.writer.print("/share/xsprof-guest record --duration {d} --output /share/{s}", .{ scenario.seconds, output });
    if (common.hasTracepoint(scenario, "sched/sched_wakeup")) try text.writer.writeAll(" --wakeups");
    if (common.hasTracepoint(scenario, "sched/sched_migrate_task")) try text.writer.writeAll(" --migrations");
    return text.toOwnedSlice();
}

fn appendProof(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\set -eu
        \\mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true
        \\[ -e /sys/kernel/tracing/events/sched/sched_switch ] || { echo "XSPROF-FAIL tracefs" >&2; exit 41; }
        \\printf 'XSPROF kernel=%s\n' "$(uname -r)"
        \\printf 'XSPROF perf_event_paranoid=%s\n' "$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo -1)"
        \\
    );
}

fn appendRecorder(w: *std.Io.Writer, allocator: std.mem.Allocator, scenario: scenario_mod.Scenario, output: []const u8, role: []const u8) !void {
    const command = try recordCommand(allocator, scenario, output);
    try w.print("if ! {s} 2>/tmp/record.err; then\n", .{command});
    try w.print(
        "  echo \"xsprof-lab: {s} recorder failed: $(head -n 1 /tmp/record.err) " ++
            "(uid=$(id -u) perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid))\" >&2\n" ++
            "  exit 43\n" ++
            "fi\n",
        .{role},
    );
}

/// Baseline guest script: prove tracefs and record one unmutated window.
fn buildBaselineScript(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario) ![]const u8 {
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    const w = &text.writer;
    try appendProof(w);
    try appendRecorder(w, allocator, scenario, "baseline.ndjson", "baseline");
    try w.writeAll("echo XSPROF-OK\n");
    return text.toOwnedSlice();
}

/// Branch guest script: read, apply, and verify every mutation, record one
/// window, then restore and verify every value. Same exit codes as `lab run`:
/// 41 no tracefs, 42 mutation, 43 recorder, 44 restore.
fn buildBranchScript(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario) ![]const u8 {
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    const w = &text.writer;
    try appendProof(w);
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try common.sysctlPath(allocator, mutation.key);
        try w.print("before{d}=$(cat {s})\n", .{ index, path });
    }
    try w.writeAll("restore_all() {\n");
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try common.sysctlPath(allocator, mutation.key);
        try w.print("  printf '%s\\n' \"$before{d}\" > {s}\n", .{ index, path });
    }
    try w.writeAll("}\ntrap restore_all EXIT\n");
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try common.sysctlPath(allocator, mutation.key);
        try w.print("printf 'XSPROF before{d}=%s\\n' \"$before{d}\"\n", .{ index, index });
        try w.print("printf '%s\\n' '{s}' > {s}\n", .{ mutation.value, path });
        try w.print("after{d}=$(cat {s})\n", .{ index, path });
        try w.print("printf 'XSPROF after{d}=%s\\n' \"$after{d}\"\n", .{ index, index });
        try w.print("[ \"$after{d}\" = '{s}' ] || {{ echo \"XSPROF-FAIL mutation{d}\" >&2; exit 42; }}\n", .{ index, mutation.value, index });
    }
    try appendRecorder(w, allocator, scenario, "branch.ndjson", "branch");
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try common.sysctlPath(allocator, mutation.key);
        try w.print("printf '%s\\n' \"$before{d}\" > {s}\n", .{ index, path });
        try w.print("restored{d}=$(cat {s})\n", .{ index, path });
        try w.print("printf 'XSPROF restored{d}=%s\\n' \"$restored{d}\"\n", .{ index, index });
        try w.print("[ \"$restored{d}\" = \"$before{d}\" ] || {{ echo \"XSPROF-FAIL restore{d}\" >&2; exit 44; }}\n", .{ index, index, index });
    }
    try w.writeAll("echo XSPROF-OK\n");
    return text.toOwnedSlice();
}

fn reasonForExit(term: std.process.Child.Term, stderr: []const u8, stdout: []const u8) []const u8 {
    const code = switch (term) {
        .exited => |value| value,
        else => return "the guest command was killed",
    };
    const detail = common.failureDetail(stderr, stdout);
    return switch (code) {
        41 => "the guest has no /sys/kernel/tracing/events/sched/sched_switch: smolvm ignored SMOLVM_LIB_DIR (stock kernel)",
        42 => if (detail.len != 0) detail else "a sysctl mutation did not take effect in the guest",
        43 => if (detail.len != 0) detail else "the guest recorder failed; no window was captured",
        44 => if (detail.len != 0) detail else "a sysctl was not restored in the guest",
        else => if (detail.len != 0) detail else "the guest command failed",
    };
}

/// Load one comparison input from a recorder window through the same analysis
/// path as `xsprof compare`.
fn loadRun(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !compare_mod.RunInput {
    const events = try journal.read(io, allocator, path);
    var index = metrics_mod.Index.init(allocator);
    defer index.deinit();
    try index.append(events);
    return .{
        .source = path,
        .metrics = try index.snapshot(allocator),
        .comms = try compare_mod.extractComms(allocator, &index),
    };
}

const Capture = struct {
    kernel: []const u8,
    window_bytes: u64,
    window_path: []const u8,
    mutations: []evidence.MutationRow,
};

const CaptureResult = union(enum) { ok: Capture, refused: []const u8 };

/// Derive the branch ledger from the guest's own before/after/restored
/// markers. Any missing marker, unapplied value, or unrestored value refuses;
/// the host never fills a mutation row from the scenario.
fn branchMutations(
    allocator: std.mem.Allocator,
    scenario: scenario_mod.Scenario,
    markers: *const markers_mod.Markers,
) !union(enum) { ok: []evidence.MutationRow, refused: []const u8 } {
    const rows = try allocator.alloc(evidence.MutationRow, scenario.mutations.len);
    for (scenario.mutations, 0..) |mutation, index| {
        const before_key = try std.fmt.allocPrint(allocator, "before{d}", .{index});
        const after_key = try std.fmt.allocPrint(allocator, "after{d}", .{index});
        const restored_key = try std.fmt.allocPrint(allocator, "restored{d}", .{index});
        const before = markers.get(before_key) orelse return .{ .refused = try std.fmt.allocPrint(allocator, "the branch guest did not report mutation {d}'s before value", .{index}) };
        const after = markers.get(after_key) orelse return .{ .refused = try std.fmt.allocPrint(allocator, "the branch guest did not report mutation {d}'s after value", .{index}) };
        const restored = markers.get(restored_key) orelse return .{ .refused = try std.fmt.allocPrint(allocator, "the branch guest did not report mutation {d}'s restored value", .{index}) };
        const applied = std.mem.eql(u8, after, mutation.value);
        const was_restored = std.mem.eql(u8, restored, before);
        rows[index] = .{
            .id = mutation.id,
            .key = mutation.key,
            .before = try allocator.dupe(u8, before),
            .after = try allocator.dupe(u8, after),
            .result = if (applied) "applied" else "failed",
            .restored = was_restored,
        };
        if (!applied) return .{ .refused = try allocator.dupe(u8, "a sysctl mutation did not take effect in the guest") };
        if (!was_restored) return .{ .refused = try allocator.dupe(u8, "a sysctl was not restored in the guest") };
    }
    return .{ .ok = rows };
}

/// Run one role's guest script and collect its window. A missing or empty
/// window is a refusal, never an empty arm. `mutations` is null for the
/// baseline and the scenario for the branch; the branch ledger must come from
/// the guest markers and every value must be applied and restored.
fn capture(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    machine: *const smolvm.Machine,
    script: []const u8,
    share_name: []const u8,
    out_path: []const u8,
    role: []const u8,
    scenario: ?scenario_mod.Scenario,
) !CaptureResult {
    var outcome = smolvm.run(io, allocator, env, try smolvm.execArgv(allocator, machine, script)) catch |err| {
        return .{ .refused = try std.fmt.allocPrint(allocator, "cannot run smolvm exec: {s}", .{@errorName(err)}) };
    };
    defer outcome.deinit(allocator);
    if (!outcome.success()) {
        return .{ .refused = try std.fmt.allocPrint(allocator, "the {s} capture failed: {s}", .{ role, reasonForExit(outcome.term, outcome.stderr, outcome.stdout) }) };
    }
    var markers = try markers_mod.Markers.parse(allocator, outcome.stdout);
    defer markers.deinit();
    if (markers.get("ok") == null) {
        return .{ .refused = try std.fmt.allocPrint(allocator, "the {s} guest did not report success", .{role}) };
    }
    const kernel = markers.get("kernel") orelse {
        return .{ .refused = try std.fmt.allocPrint(allocator, "the {s} guest did not report its kernel", .{role}) };
    };
    const perf_text = markers.get("perf_event_paranoid") orelse {
        return .{ .refused = try std.fmt.allocPrint(allocator, "the {s} guest did not report perf_event_paranoid", .{role}) };
    };
    _ = std.fmt.parseInt(i64, perf_text, 10) catch {
        return .{ .refused = try std.fmt.allocPrint(allocator, "the {s} guest reported an invalid perf_event_paranoid", .{role}) };
    };
    var mutations: []evidence.MutationRow = &.{};
    if (scenario) |branch_scenario| {
        switch (try branchMutations(allocator, branch_scenario, &markers)) {
            .ok => |rows| mutations = rows,
            .refused => |reason| return .{ .refused = reason },
        }
    }
    const share_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ machine.share_host, share_name });
    const window_bytes = evidence.collectWindow(io, share_path, out_path) catch |err| switch (err) {
        error.FileNotFound => return .{ .refused = try std.fmt.allocPrint(allocator, "the {s} guest produced no window", .{role}) },
        else => return .{ .refused = try std.fmt.allocPrint(allocator, "cannot collect the {s} window: {s}", .{ role, @errorName(err) }) },
    };
    if (window_bytes == 0) {
        return .{ .refused = try std.fmt.allocPrint(allocator, "the {s} guest produced an empty window", .{role}) };
    }
    return .{ .ok = .{
        .kernel = try allocator.dupe(u8, kernel),
        .window_bytes = window_bytes,
        .window_path = out_path,
        .mutations = mutations,
    } };
}

const ReadyResult = union(enum) { ready: void, refused: []const u8 };

/// Bounded readiness probe for a child branched with `--no-wait-ready`.
fn waitReady(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    child: *const smolvm.Machine,
) !ReadyResult {
    var last_error: []const u8 = "the child did not answer";
    var attempt: usize = 0;
    while (attempt < readiness_attempts) : (attempt += 1) {
        var outcome = smolvm.run(io, allocator, env, try smolvm.execArgv(allocator, child, "true")) catch |err| {
            last_error = try std.fmt.allocPrint(allocator, "cannot run smolvm exec: {s}", .{@errorName(err)});
            std.Io.sleep(io, .fromMilliseconds(readiness_delay_ms), .awake) catch {};
            continue;
        };
        const success = outcome.success();
        if (!success) {
            last_error = try allocator.dupe(u8, common.failureDetail(outcome.stderr, outcome.stdout));
        }
        outcome.deinit(allocator);
        if (success) return .{ .ready = {} };
        std.Io.sleep(io, .fromMilliseconds(readiness_delay_ms), .awake) catch {};
    }
    return .{ .refused = last_error };
}

/// Run one A/B scenario. The caller owns the returned strings' arena.
pub fn run(io: std.Io, allocator: std.mem.Allocator, env: state_paths.Env, opts: Options) !Result {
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
    // The BPF lane is a single-VM feature in this milestone; ignoring the
    // programs would silently change what the scenario asked for.
    if (scenario.bpf.len != 0) {
        return refusedText(allocator, "lab ab does not run scenario bpftrace programs yet; use lab run", .{});
    }

    const probe = try backend.probe(io, allocator, env, opts.probe_options);
    const backend_info = switch (probe) {
        .ready => |info| info,
        .refused => |reason| return .{ .refused = try allocator.dupe(u8, reason.text()) },
    };

    const smolvm_path = try common.absolutePath(io, allocator, backend_info.smolvm);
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
    const state_dir = try common.join(allocator, lab_root, "state");
    const share_dir = try common.join(allocator, lab_root, "share");
    const lib_dir = try common.join(allocator, lab_root, "lib");
    const lab_dir = try common.join(allocator, out, "lab");
    const baseline_dir = try common.join(allocator, out, "baseline");
    const branch_dir = try common.join(allocator, out, "branch");
    try common.createDirs(io, &.{
        out,
        lab_root,
        state_dir,
        share_dir,
        lib_dir,
        lab_dir,
        baseline_dir,
        branch_dir,
        try common.join(allocator, lab_root, "home"),
        try common.join(allocator, lab_root, "tmp"),
    });

    try common.assembleLibDir(io, allocator, backend_info, lib_dir);
    const guest_path = try common.join(allocator, share_dir, "xsprof-guest");
    try common.copyFile(io, try common.absolutePath(io, allocator, backend_info.guest_bin), guest_path, true);

    const child_env = try smolvm.environment(allocator, env, lab_root);
    const now = @max(0, std.Io.Clock.now(.real, io).nanoseconds);
    const tag = opts.name_tag orelse try std.fmt.allocPrint(allocator, "{d}", .{@divTrunc(now, std.time.ns_per_ms)});
    const source = smolvm.Machine{
        .smolvm = smolvm_path,
        .state_dir = state_dir,
        .name = try std.fmt.allocPrint(allocator, "xsprof-ab-src-{s}", .{tag}),
        .image = scenario.image,
        .cpus = scenario.cpus,
        .memory_mib = scenario.memory_mib,
        .share_host = share_dir,
    };
    const child = smolvm.Machine{
        .smolvm = smolvm_path,
        .state_dir = state_dir,
        .name = try std.fmt.allocPrint(allocator, "xsprof-ab-child-{s}", .{tag}),
        .image = scenario.image,
        .cpus = scenario.cpus,
        .memory_mib = scenario.memory_mib,
        .share_host = share_dir,
    };

    // Both machines are cleaned on every path after the first create. Child
    // first: it depends on the source's checkpoint.
    var cleanup_needed = true;
    defer if (cleanup_needed) {
        common.stopAndDelete(io, allocator, &child, child_env);
        common.stopAndDelete(io, allocator, &source, child_env);
    };

    {
        var outcome = smolvm.run(io, allocator, child_env, try smolvm.createArgv(allocator, &source)) catch |err| {
            return refusedText(allocator, "cannot run smolvm create: {s}", .{@errorName(err)});
        };
        defer outcome.deinit(allocator);
        if (!outcome.success()) {
            return refusedText(allocator, "smolvm create failed: {s}", .{common.failureDetail(outcome.stderr, outcome.stdout)});
        }
    }
    {
        var outcome = smolvm.run(io, allocator, child_env, try smolvm.startBranchableArgv(allocator, &source)) catch |err| {
            return refusedText(allocator, "cannot run smolvm start: {s}", .{@errorName(err)});
        };
        defer outcome.deinit(allocator);
        if (!outcome.success()) {
            return refusedText(allocator, "smolvm start --branchable failed: {s}", .{common.failureDetail(outcome.stderr, outcome.stdout)});
        }
    }

    const baseline_script = try buildBaselineScript(allocator, scenario);
    const baseline = switch (try capture(io, allocator, child_env, &source, baseline_script, "baseline.ndjson", try common.join(allocator, out, "baseline.ndjson"), "baseline", null)) {
        .ok => |value| value,
        .refused => |reason| return .{ .refused = reason },
    };

    {
        var outcome = smolvm.run(io, allocator, child_env, try smolvm.branchArgv(allocator, &source, child.name)) catch |err| {
            return refusedText(allocator, "cannot run smolvm branch: {s}", .{@errorName(err)});
        };
        defer outcome.deinit(allocator);
        if (!outcome.success()) {
            // smolvm's own not-branchable text rides through unchanged.
            return refusedText(allocator, "smolvm branch failed: {s}", .{common.failureDetail(outcome.stderr, outcome.stdout)});
        }
    }
    switch (try waitReady(io, allocator, child_env, &child)) {
        .ready => {},
        .refused => |reason| return refusedText(allocator, "the branched child never became ready: {s}", .{reason}),
    }

    const branch_script = try buildBranchScript(allocator, scenario);
    const branch = switch (try capture(io, allocator, child_env, &child, branch_script, "branch.ndjson", try common.join(allocator, out, "branch.ndjson"), "branch", scenario)) {
        .ok => |value| value,
        .refused => |reason| return .{ .refused = reason },
    };
    if (!std.mem.eql(u8, baseline.kernel, branch.kernel)) {
        return refusedText(allocator, "the branch guest reports kernel {s}, the source {s}; refusing a cross-kernel A/B", .{ branch.kernel, baseline.kernel });
    }

    try evidence.writeScenario(io, allocator, lab_dir, scenario);

    // Each bundle directory is self-contained: copy its window next to the
    // summary so the summary's artifact names resolve inside that directory.
    // The copies go through the verified guest-file boundary as well, so the
    // bundled window is regular, stable, and within the same 1 GiB cap.
    const baseline_bundle_window = try common.join(allocator, baseline_dir, "window.ndjson");
    const branch_bundle_window = try common.join(allocator, branch_dir, "window.ndjson");
    _ = try common.copyGuestFile(io, baseline.window_path, baseline_bundle_window, evidence.max_guest_window_bytes);
    _ = try common.copyGuestFile(io, branch.window_path, branch_bundle_window, evidence.max_guest_window_bytes);
    const baseline_bundle = incident_bundle.writeWindow(io, allocator, .{
        .out = baseline_dir,
        .window = baseline_bundle_window,
        .source_dir = baseline_dir,
        .requested_ms = @as(u64, scenario.seconds) * 1000,
        .retained_ms = @as(u64, scenario.seconds) * 1000,
    }) catch |err| {
        return refusedText(allocator, "cannot write the baseline bundle: {s}", .{@errorName(err)});
    };
    const branch_bundle = incident_bundle.writeWindow(io, allocator, .{
        .out = branch_dir,
        .window = branch_bundle_window,
        .source_dir = branch_dir,
        .requested_ms = @as(u64, scenario.seconds) * 1000,
        .retained_ms = @as(u64, scenario.seconds) * 1000,
    }) catch |err| {
        return refusedText(allocator, "cannot write the branch bundle: {s}", .{@errorName(err)});
    };

    const baseline_input = [_]compare_mod.RunInput{try loadRun(io, allocator, baseline.window_path)};
    const branch_input = [_]compare_mod.RunInput{try loadRun(io, allocator, branch.window_path)};
    const report = compare_mod.build(allocator, &baseline_input, &branch_input, .{}) catch |err| {
        return refusedText(allocator, "cannot compare the two windows: {s}", .{@errorName(err)});
    };
    {
        const path = try common.join(allocator, lab_dir, "compare.json");
        var text = std.Io.Writer.Allocating.init(allocator);
        defer text.deinit();
        try compare_mod.writeJson(&text.writer, report);
        try text.writer.writeByte('\n');
        try writeBytes(io, path, text.written());
    }

    const baseline_sha = try common.sha256File(io, baseline.window_path);
    const branch_sha = try common.sha256File(io, branch.window_path);
    const branch_rows = try allocator.alloc(evidence.BranchRow, 2);
    branch_rows[0] = .{
        .role = "baseline",
        .vm = source.name,
        .kernel = baseline.kernel,
        .events = baseline_bundle.events,
        .window_bytes = baseline.window_bytes,
        .window_sha256 = try allocator.dupe(u8, &baseline_sha),
        .mutations = &.{},
    };
    const branch_mutation_ids = try allocator.alloc([]const u8, scenario.mutations.len);
    for (scenario.mutations, 0..) |mutation, index| branch_mutation_ids[index] = mutation.id;
    branch_rows[1] = .{
        .role = "branch",
        .vm = child.name,
        .kernel = branch.kernel,
        .events = branch_bundle.events,
        .window_bytes = branch.window_bytes,
        .window_sha256 = try allocator.dupe(u8, &branch_sha),
        .mutations = branch_mutation_ids,
    };
    try evidence.writeBranches(io, allocator, lab_dir, branch_rows);
    try evidence.writeMutations(io, allocator, lab_dir, branch.mutations);

    cleanup_needed = false;
    common.stopAndDelete(io, allocator, &child, child_env);
    common.stopAndDelete(io, allocator, &source, child_env);
    return .{ .ok = .{
        .out = out,
        .source_vm = source.name,
        .child_vm = child.name,
        .kernel = branch.kernel,
        .mutations = scenario.mutations.len,
        .baseline_events = baseline_bundle.events,
        .branch_events = branch_bundle.events,
        .baseline_bytes = baseline.window_bytes,
        .branch_bytes = branch.window_bytes,
    } };
}

fn writeBytes(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

const testing = std.testing;

fn tmpRoot(tmp: *std.testing.TmpDir, allocator: std.mem.Allocator) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..len]);
}

fn writeExecutable(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
}

fn touchFile(io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    file.close(io);
}

/// Fake smolvm: the full branched lifecycle, the two guest scripts, and a call
/// log for cleanup assertions. `fail-branch` / `fail-branch-exec` next to the
/// script make the branch command or the branch capture fail.
const fake_smolvm =
    \\#!/bin/sh
    \\here=$(dirname "$0")
    \\if [ "$1" = "--version" ]; then echo "smolvm 1.38.3"; exit 0; fi
    \\state=$2
    \\cmd=$4
    \\log="$state/calls.log"
    \\name=""
    \\prev=""
    \\for arg in "$@"; do
    \\  if [ "$prev" = "--name" ]; then name=$arg; fi
    \\  prev=$arg
    \\done
    \\case "$cmd" in
    \\  create)
    \\    share=""
    \\    for arg in "$@"; do
    \\      case "$arg" in
    \\        *:/share) share=${arg%:/share} ;;
    \\      esac
    \\    done
    \\    printf '%s' "$share" > "$state/share"
    \\    printf 'create %s\n' "$name" >> "$log"
    \\    ;;
    \\  start)
    \\    case "$*" in
    \\      *--branchable*) printf 'start %s\n' "$name" >> "$log" ;;
    \\      *) echo "machine $name was not started as branchable" >&2; exit 1 ;;
    \\    esac
    \\    ;;
    \\  branch)
    \\    from=""
    \\    prev=""
    \\    for arg in "$@"; do
    \\      if [ "$prev" = "--from" ]; then from=$arg; fi
    \\      prev=$arg
    \\    done
    \\    if [ -f "$here/fail-branch" ]; then
    \\      echo "machine $from was not started as branchable" >&2
    \\      exit 1
    \\    fi
    \\    printf 'branch %s -> %s\n' "$from" "$name" >> "$log"
    \\    ;;
    \\  exec)
    \\    share=$(cat "$state/share")
    \\    case "$*" in
    \\      *baseline.ndjson*)
    \\        cp fixtures/real/scheduler-mix.ndjson "$share/baseline.ndjson"
    \\        printf 'XSPROF kernel=6.18.60\nXSPROF perf_event_paranoid=2\nXSPROF-OK\n'
    \\        ;;
    \\      *branch.ndjson*)
    \\        if [ -f "$here/fail-branch-exec" ]; then
    \\          echo "xsprof-lab: branch recorder failed: simulated" >&2
    \\          exit 1
    \\        fi
    \\        cp fixtures/real/vm-fragmented.ndjson "$share/branch.ndjson"
    \\        printf 'XSPROF kernel=6.18.60\nXSPROF perf_event_paranoid=2\n'
    \\        printf 'XSPROF before0=1000000\nXSPROF after0=200\nXSPROF restored0=1000000\n'
    \\        printf 'XSPROF-OK\n'
    \\        ;;
    \\      *) : ;;
    \\    esac
    \\    ;;
    \\  stop|delete)
    \\    printf '%s %s\n' "$cmd" "$name" >> "$log"
    \\    ;;
    \\esac
    \\exit 0
;

const Fake = struct {
    root: []const u8,
    kvm: []const u8,
    kernel: []const u8,
    guest: []const u8,
    smolvm: []const u8,
};

fn setupFake(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) !Fake {
    const root = try tmpRoot(tmp, allocator);
    const kvm = try std.fmt.allocPrint(allocator, "{s}/kvm", .{root});
    const kernel = try std.fmt.allocPrint(allocator, "{s}/libkrunfw.so.5.5.0", .{root});
    const guest = try std.fmt.allocPrint(allocator, "{s}/xsprof-guest", .{root});
    const fake_smolvm_path = try std.fmt.allocPrint(allocator, "{s}/smolvm", .{root});
    try touchFile(testing.io, kvm);
    try touchFile(testing.io, kernel);
    try writeExecutable(testing.io, guest, "");
    try writeExecutable(testing.io, fake_smolvm_path, fake_smolvm);
    return .{ .root = root, .kvm = kvm, .kernel = kernel, .guest = guest, .smolvm = fake_smolvm_path };
}

fn makeEnv(allocator: std.mem.Allocator, fake: *const Fake) !state_paths.Env {
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    const host_path = std.process.Environ.getPosix(std.testing.environ, "PATH") orelse "/usr/bin:/bin";
    try map.put("PATH", host_path);
    try map.put("XSPROF_SMOLVM", fake.smolvm);
    try map.put("XSPROF_LAB_KERNEL_LIB", fake.kernel);
    try map.put("XSPROF_LAB_GUEST_BIN", fake.guest);
    return state_paths.Env.fromMap(map);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(max));
}

fn expectNonEmpty(path: []const u8) !void {
    const file = try std.Io.Dir.openFileAbsolute(testing.io, path, .{});
    defer file.close(testing.io);
    try testing.expect((try file.stat(testing.io)).size != 0);
}

test "baseline and branch scripts differ by mutation, trap, and window" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixture = try readFile(allocator, "fixtures/lab/ab-sched.scenario.json", scenario_mod.max_scenario_bytes);
    var diag: scenario_mod.Diag = .{};
    var scenario = try scenario_mod.parse(allocator, fixture, &diag);
    defer scenario.deinit();

    const baseline = try buildBaselineScript(allocator, scenario);
    try testing.expect(std.mem.indexOf(u8, baseline, "/share/baseline.ndjson --wakeups") != null);
    try testing.expect(std.mem.indexOf(u8, baseline, "restore_all") == null);
    try testing.expect(std.mem.indexOf(u8, baseline, "trap ") == null);
    try testing.expect(std.mem.indexOf(u8, baseline, "XSPROF after0=") == null);
    try testing.expect(std.mem.endsWith(u8, baseline, "echo XSPROF-OK\n"));

    const branch = try buildBranchScript(allocator, scenario);
    try testing.expect(std.mem.indexOf(u8, branch, "/share/branch.ndjson --wakeups") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "trap restore_all EXIT") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "before0=$(cat /proc/sys/kernel/sched_rr_timeslice_ms)") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "XSPROF after0=") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "XSPROF restored0=") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "exit 42") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "exit 44") != null);
    try testing.expect(std.mem.indexOf(u8, branch, "baseline.ndjson") == null);

    for ([_][]const u8{ baseline, branch }) |script| {
        var outcome = try std.process.run(allocator, testing.io, .{
            .argv = &.{ "sh", "-n", "-c", script },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try testing.expect(outcome.term.success());
    }
}

test "ab completes the branch lifecycle and writes exact branch evidence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fake = try setupFake(allocator, &tmp);
    const env = try makeEnv(allocator, &fake);
    const out = try std.fmt.allocPrint(allocator, "{s}/run", .{fake.root});

    const result = try run(testing.io, allocator, env, .{
        .scenario_path = "fixtures/lab/ab-sched.scenario.json",
        .out = out,
        .probe_options = .{ .kvm_path = fake.kvm },
        .name_tag = "test",
    });
    const summary = switch (result) {
        .ok => |ok| ok,
        .refused => |reason| {
            std.debug.print("ab refused: {s}\n", .{reason});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqualStrings("xsprof-ab-src-test", summary.source_vm);
    try testing.expectEqualStrings("xsprof-ab-child-test", summary.child_vm);
    try testing.expectEqual(@as(usize, 1), summary.mutations);
    try testing.expectEqual(@as(usize, 4000), summary.baseline_events);
    try testing.expectEqual(@as(usize, 4000), summary.branch_events);

    const baseline_fixture = try readFile(allocator, "fixtures/real/scheduler-mix.ndjson", 8 * 1024 * 1024);
    const branch_fixture = try readFile(allocator, "fixtures/real/vm-fragmented.ndjson", 8 * 1024 * 1024);
    var baseline_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(baseline_fixture, &baseline_digest, .{});
    var branch_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(branch_fixture, &branch_digest, .{});
    const baseline_sha = std.fmt.bytesToHex(baseline_digest, .lower);
    const branch_sha = std.fmt.bytesToHex(branch_digest, .lower);

    const branches_path = try std.fmt.allocPrint(allocator, "{s}/lab/branches.jsonl", .{out});
    const branches = try readFile(allocator, branches_path, 4096);
    const expected_branches = try std.fmt.allocPrint(
        allocator,
        "{{\"events\":4000,\"kernel\":\"6.18.60\",\"mutations\":[],\"role\":\"baseline\"," ++
            "\"vm\":\"xsprof-ab-src-test\",\"window_bytes\":{d},\"window_sha256\":\"{s}\"}}\n" ++
            "{{\"events\":4000,\"kernel\":\"6.18.60\",\"mutations\":[\"m1\"],\"role\":\"branch\"," ++
            "\"vm\":\"xsprof-ab-child-test\",\"window_bytes\":{d},\"window_sha256\":\"{s}\"}}\n",
        .{ baseline_fixture.len, baseline_sha[0..], branch_fixture.len, branch_sha[0..] },
    );
    try testing.expectEqualStrings(expected_branches, branches);

    const mutations_path = try std.fmt.allocPrint(allocator, "{s}/lab/mutations.jsonl", .{out});
    const mutations = try readFile(allocator, mutations_path, 4096);
    try testing.expectEqualStrings(
        "{\"after\":\"200\",\"before\":\"1000000\",\"id\":\"m1\"," ++
            "\"key\":\"kernel.sched_rr_timeslice_ms\",\"kind\":\"sysctl\"," ++
            "\"restored\":true,\"result\":\"applied\"}\n",
        mutations,
    );

    const scenario_fixture = try readFile(allocator, "fixtures/lab/ab-sched.scenario.json", scenario_mod.max_scenario_bytes);
    const scenario_path = try std.fmt.allocPrint(allocator, "{s}/lab/scenario.json", .{out});
    const scenario_text = try readFile(allocator, scenario_path, scenario_mod.max_scenario_bytes);
    try testing.expectEqualStrings(scenario_fixture, scenario_text);

    const compare_path = try std.fmt.allocPrint(allocator, "{s}/lab/compare.json", .{out});
    const compare_text = try readFile(allocator, compare_path, 1024 * 1024);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, compare_text, .{});
    const compare = parsed.value.object;
    try testing.expectEqualStrings("xsprof/compare/v1", compare.get("schema").?.string);
    try testing.expectEqual(@as(i64, 1), compare.get("base_runs").?.integer);
    try testing.expectEqual(@as(i64, 1), compare.get("candidate_runs").?.integer);
    try testing.expect(std.mem.endsWith(u8, compare.get("base_source").?.string, "/baseline.ndjson"));
    try testing.expect(std.mem.endsWith(u8, compare.get("candidate_source").?.string, "/branch.ndjson"));

    for ([_][]const u8{ "baseline.ndjson", "branch.ndjson" }) |name| {
        try expectNonEmpty(try std.fmt.allocPrint(allocator, "{s}/{s}", .{ out, name }));
    }
    for ([_][]const u8{ "baseline", "branch" }) |role| {
        for ([_][]const u8{ "window.ndjson", "summary.json", "report.html", "trace.json" }) |name| {
            try expectNonEmpty(try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ out, role, name }));
        }
    }

    const calls_path = try std.fmt.allocPrint(allocator, "{s}/.lab/state/calls.log", .{out});
    const calls = try readFile(allocator, calls_path, 4096);
    try testing.expectEqualStrings(
        "create xsprof-ab-src-test\n" ++
            "start xsprof-ab-src-test\n" ++
            "branch xsprof-ab-src-test -> xsprof-ab-child-test\n" ++
            "stop xsprof-ab-child-test\n" ++
            "delete xsprof-ab-child-test\n" ++
            "stop xsprof-ab-src-test\n" ++
            "delete xsprof-ab-src-test\n",
        calls,
    );
}

test "a failed branch refuses with smolvm's line and leaves no machine" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fake = try setupFake(allocator, &tmp);
    const env = try makeEnv(allocator, &fake);
    try touchFile(testing.io, try std.fmt.allocPrint(allocator, "{s}/fail-branch", .{fake.root}));
    const out = try std.fmt.allocPrint(allocator, "{s}/run", .{fake.root});

    const result = try run(testing.io, allocator, env, .{
        .scenario_path = "fixtures/lab/ab-sched.scenario.json",
        .out = out,
        .probe_options = .{ .kvm_path = fake.kvm },
        .name_tag = "test",
    });
    try testing.expect(std.meta.activeTag(result) == .refused);
    try testing.expect(std.mem.indexOf(u8, result.refused, "smolvm branch failed") != null);
    try testing.expect(std.mem.indexOf(u8, result.refused, "not started as branchable") != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(testing.io, try std.fmt.allocPrint(allocator, "{s}/lab/branches.jsonl", .{out}), .{}));

    const calls = try readFile(allocator, try std.fmt.allocPrint(allocator, "{s}/.lab/state/calls.log", .{out}), 4096);
    try testing.expect(std.mem.indexOf(u8, calls, "stop xsprof-ab-src-test") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "delete xsprof-ab-src-test") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "branch xsprof-ab-src-test") == null);
}

test "a failed branch capture refuses and still cleans both machines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fake = try setupFake(allocator, &tmp);
    const env = try makeEnv(allocator, &fake);
    try touchFile(testing.io, try std.fmt.allocPrint(allocator, "{s}/fail-branch-exec", .{fake.root}));
    const out = try std.fmt.allocPrint(allocator, "{s}/run", .{fake.root});

    const result = try run(testing.io, allocator, env, .{
        .scenario_path = "fixtures/lab/ab-sched.scenario.json",
        .out = out,
        .probe_options = .{ .kvm_path = fake.kvm },
        .name_tag = "test",
    });
    try testing.expect(std.meta.activeTag(result) == .refused);
    try testing.expect(std.mem.indexOf(u8, result.refused, "the branch capture failed") != null);
    try testing.expect(std.mem.indexOf(u8, result.refused, "simulated") != null);

    const calls = try readFile(allocator, try std.fmt.allocPrint(allocator, "{s}/.lab/state/calls.log", .{out}), 4096);
    try testing.expect(std.mem.indexOf(u8, calls, "stop xsprof-ab-child-test") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "delete xsprof-ab-child-test") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "stop xsprof-ab-src-test") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "delete xsprof-ab-src-test") != null);
}

test "a bpf scenario refuses before the board is created" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fake = try setupFake(allocator, &tmp);
    const env = try makeEnv(allocator, &fake);
    const out = try std.fmt.allocPrint(allocator, "{s}/run", .{fake.root});

    const result = try run(testing.io, allocator, env, .{
        .scenario_path = "fixtures/lab/bpf-sched.scenario.json",
        .out = out,
        .probe_options = .{ .kvm_path = fake.kvm },
        .name_tag = "test",
    });
    try testing.expect(std.meta.activeTag(result) == .refused);
    try testing.expect(std.mem.indexOf(u8, result.refused, "bpftrace") != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(testing.io, out, .{}));
}

test "branch ledger refuses an unapplied, unrestored, or missing mutation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixture = try readFile(allocator, "fixtures/lab/ab-sched.scenario.json", scenario_mod.max_scenario_bytes);
    var diag: scenario_mod.Diag = .{};
    var scenario = try scenario_mod.parse(allocator, fixture, &diag);
    defer scenario.deinit();
    var markers = markers_mod.Markers{ .map = std.StringHashMap([]const u8).init(allocator) };
    defer markers.deinit();
    try markers.map.put("before0", "1000000");
    try markers.map.put("restored0", "1000000");

    try markers.map.put("after0", "999");
    switch (try branchMutations(allocator, scenario, &markers)) {
        .ok => return error.TestUnexpectedResult,
        .refused => |reason| try testing.expect(std.mem.indexOf(u8, reason, "did not take effect") != null),
    }

    try markers.map.put("after0", "200");
    try markers.map.put("restored0", "999");
    switch (try branchMutations(allocator, scenario, &markers)) {
        .ok => return error.TestUnexpectedResult,
        .refused => |reason| try testing.expect(std.mem.indexOf(u8, reason, "was not restored") != null),
    }

    _ = markers.map.remove("after0");
    switch (try branchMutations(allocator, scenario, &markers)) {
        .ok => return error.TestUnexpectedResult,
        .refused => |reason| try testing.expect(std.mem.indexOf(u8, reason, "did not report mutation 0's after value") != null),
    }
}
