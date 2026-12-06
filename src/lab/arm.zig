//! One arm of one run: its own state dir, its own assembled SMOLVM_LIB_DIR,
//! its own VM. The guest applies that arm's mutations, starts the optional
//! recorder, runs the static workload, restores the sysctls, and leaves
//! workload.json plus the guest facts in the shared directory.

const std = @import("std");
const attribution = @import("attribution.zig");
const backend = @import("backend.zig");
const common = @import("common.zig");
const contract = @import("../core/contract.zig");
const decision = @import("decision.zig");
const evidence = @import("evidence.zig");
const scenario_mod = @import("scenario.zig");
const smolvm = @import("smolvm.zig");

pub const scheduler_share_name = "xsprof-scheduler";
pub const max_scheduler_bytes: u64 = 64 * 1024 * 1024;
pub const max_scheduler_state_bytes: u64 = 4 * 1024;
pub const max_workload_bytes: u64 = 2 * 1024 * 1024;
pub const max_window_bytes: u64 = 1024 * 1024 * 1024;

pub const Options = struct {
    scenario: *const scenario_mod.Scenario,
    arm: scenario_mod.ArmKind,
    run: u32,
    out_dir: []const u8,
    lab_root: []const u8,
    backend: backend.Backend,
    host_env: *const std.process.Environ.Map,
    kernel_lib: []const u8,
    kernel_sha256: [64]u8,
    guest_sha256: [64]u8,
    workload_sha256: [64]u8,
    /// Absolute path to this arm's sched_ext scheduler binary, when declared.
    scheduler_artifact: ?[]const u8 = null,
    /// Hex SHA-256 of `scheduler_artifact`, computed by the orchestrator.
    scheduler_sha256: ?[]const u8 = null,
    name_tag: []const u8,
};

pub const Result = union(enum) {
    ok: decision.RunRow,
    refused: []const u8,
};

/// What the guest document must agree with. `cpus` bounds an outlier's CPU id
/// to the VM's actual width rather than a global maximum.
pub const ParseOptions = struct {
    workload: scenario_mod.Workload,
    cpus: u32,
};

fn refusedText(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Result {
    return .{ .refused = try std.fmt.allocPrint(allocator, fmt, args) };
}

fn sysctlPath(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(allocator, "/proc/sys/");
    for (key) |c| try out.append(allocator, if (c == '.') '/' else c);
    return out.toOwnedSlice(allocator);
}

fn hasTracepoint(scenario: scenario_mod.Scenario, name: []const u8) bool {
    const capture = scenario.capture orelse return false;
    for (capture.tracepoints) |tracepoint| {
        if (std.mem.eql(u8, tracepoint, name)) return true;
    }
    return false;
}

fn recordCommand(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario) ![]const u8 {
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    const duration = scenario.workload.warmup_seconds + scenario.workload.seconds;
    try text.writer.print("/share/xsprof-guest record --duration {d} --output /share/window.ndjson", .{duration});
    if (hasTracepoint(scenario, "sched/sched_wakeup")) try text.writer.writeAll(" --wakeups");
    if (hasTracepoint(scenario, "sched/sched_migrate_task")) try text.writer.writeAll(" --migrations");
    if (hasTracepoint(scenario, "sched/sched_stat_wait")) try text.writer.writeAll(" --wait");
    return text.toOwnedSlice();
}

/// The guest script for one arm. Exit codes: 41 mutation, 42 workload,
/// 43 restore, 44 capture, 45 scheduler unavailable, 46 scheduler not healthy.
///
/// Order matters: the sched_ext scheduler is started before the capture
/// recorder so the recorded window describes the scheduler under test, and the
/// single EXIT trap always stops the scheduler before restoring sysctls.
fn buildScript(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario, arm: scenario_mod.ArmKind) ![]const u8 {
    const arm_config = scenario.arm(arm);
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    const w = &text.writer;
    const scheduler = arm_config.scheduler_artifact != null;
    const has_capture = scenario.capture != null;

    try w.writeAll(
        \\set -eu
        \\printf 'XSPROF kernel=%s\n' "$(uname -r)"
        \\printf 'XSPROF cmdline=%s\n' "$(cat /proc/cmdline 2>/dev/null || echo unknown)"
        \\
    );

    // 1. Read the sysctl originals and define the restore function.
    if (arm_config.mutations.len != 0) {
        for (arm_config.mutations, 0..) |mutation, index| {
            const path = try sysctlPath(allocator, mutation.key);
            try w.print("before{d}=$(cat {s})\n", .{ index, path });
        }
        try w.writeAll("restore_all() {\n");
        for (arm_config.mutations, 0..) |mutation, index| {
            const path = try sysctlPath(allocator, mutation.key);
            try w.print("  printf '%s\\n' \"$before{d}\" > {s}\n", .{ index, path });
        }
        try w.writeAll("}\n");
    }

    // 2. Scheduler capability checks and the stop function.
    if (scheduler) {
        try w.writeAll(
            \\[ -d /sys/kernel/sched_ext ] || { echo "xsprof-lab: this kernel has no sched_ext support (CONFIG_SCHED_CLASS_EXT)" >&2; exit 45; }
            \\[ -e /sys/kernel/btf/vmlinux ] || { echo "xsprof-lab: this kernel has no BTF, which sched_ext schedulers require" >&2; exit 45; }
            \\mkdir -p /sys/kernel/debug 2>/dev/null || true
            \\mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
            \\sched_stop() { if [ -n "${sched_pid:-}" ]; then kill "$sched_pid" 2>/dev/null || true; wait "$sched_pid" 2>/dev/null || true; fi; }
            \\
        );
    }

    // 3. One composed EXIT trap, whatever combination the arm uses.
    if (scheduler and arm_config.mutations.len != 0) {
        try w.writeAll("cleanup() { sched_stop; restore_all; }\ntrap cleanup EXIT\n");
    } else if (scheduler) {
        try w.writeAll("trap sched_stop EXIT\n");
    } else if (arm_config.mutations.len != 0) {
        try w.writeAll("trap restore_all EXIT\n");
    }

    // 4. Apply the sysctl mutations and verify each took effect.
    for (arm_config.mutations, 0..) |mutation, index| {
        const path = try sysctlPath(allocator, mutation.key);
        try w.print("printf 'XSPROF before{d}=%s\\n' \"$before{d}\"\n", .{ index, index });
        try w.print("printf '%s\\n' '{s}' > {s}\n", .{ mutation.value, path });
        try w.print("after{d}=$(cat {s})\n", .{ index, path });
        try w.print("printf 'XSPROF after{d}=%s\\n' \"$after{d}\"\n", .{ index, index });
        try w.print("[ \"$after{d}\" = '{s}' ] || {{ echo \"xsprof-lab: mutation {s} did not take effect\" >&2; exit 41; }}\n", .{ index, mutation.value, mutation.id });
    }

    // 5. Start the scheduler under test and require it to become enabled.
    if (scheduler) {
        try w.print(
            "printf 'XSPROF scheduler=%s\\n' '{s}'\n/share/{s} >/tmp/scheduler.log 2>&1 &\nsched_pid=$!\n",
            .{ arm_config.scheduler_artifact.?, scheduler_share_name },
        );
        try w.writeAll(
            \\/share/xsprof-guest scheduler-state --wait-enabled --output /share/scheduler-state.json || { echo "xsprof-lab: the scheduler did not reach enabled: $(tail -n 1 /tmp/scheduler.log 2>/dev/null)" >&2; exit 46; }
            \\
        );
    }

    // 6. Start the optional capture recorder.
    if (has_capture) {
        try w.writeAll(
            \\mkdir -p /sys/kernel/tracing 2>/dev/null || true
            \\mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true
            \\[ -e /sys/kernel/tracing/events/sched/sched_switch ] || { echo "xsprof-lab: capture requested but the guest has no sched/sched_switch tracepoint" >&2; exit 44; }
            \\
        );
        const command = try recordCommand(allocator, scenario);
        try w.print("{s} 2>/tmp/record.err &\nrec_pid=$!\n", .{command});
    }

    // 7. Run the workload, inside the quota cgroup when the profile asks.
    const aligned = scenario.workload.profile == .wake_all;
    if (scenario.workload.profile == .cgroup_quota) {
        try w.writeAll(
            \\CG=/sys/fs/cgroup/xsprof-lab
            \\[ -f /sys/fs/cgroup/cgroup.controllers ] || { echo "xsprof-lab: the guest has no cgroup v2; the cgroup_quota profile cannot throttle" >&2; exit 42; }
            \\mkdir -p "$CG" || { echo "xsprof-lab: cannot create $CG" >&2; exit 42; }
            \\
        );
        try w.print(
            "printf '{d} {d}\\n' > \"$CG/cpu.max\" || {{ echo \"xsprof-lab: cannot write cpu.max\" >&2; exit 42; }}\n",
            .{ scenario.workload.cgroup_quota_us.?, scenario.workload.cgroup_period_us.? },
        );
        // Join the cgroup before exec so the runner is throttled from its first
        // instruction; `shift` turns "$@" into the workload argv.
        try w.writeAll("if ! sh -c 'printf \"%s\\n\" $$ > \"$1/cgroup.procs\" || exit 90; shift; exec \"$@\"' xsprof-cgroup \"$CG\" /share/xsprof-workload");
    } else {
        try w.writeAll("if ! /share/xsprof-workload");
    }
    try w.print(
        " --threads {d} --period-us {d} --seconds {d} --warmup-seconds {d} --load-threads {d}",
        .{
            scenario.workload.threads,
            scenario.workload.period_us,
            scenario.workload.seconds,
            scenario.workload.warmup_seconds,
            scenario.workload.load_threads,
        },
    );
    if (scenario.workload.fork_storm != 0) {
        try w.print(" --fork-storm {d}", .{scenario.workload.fork_storm});
    }
    if (aligned) try w.writeAll(" --aligned-start");
    try w.writeAll(" --output /share/workload.json 2>/tmp/workload.err; then\n");
    try w.writeAll("  echo \"xsprof-lab: workload failed\" >&2\n  head -n 20 /tmp/workload.err >&2\n");
    if (has_capture) try w.writeAll("  kill -INT \"$rec_pid\" 2>/dev/null || true\n");
    try w.writeAll("  exit 42\nfi\n");

    // 8. Stop and verify the capture recorder.
    if (has_capture) {
        try w.writeAll(
            \\if ! wait "$rec_pid"; then
            \\  echo "xsprof-lab: capture recorder failed: $(head -n 1 /tmp/record.err)" >&2
            \\  exit 44
            \\fi
            \\
        );
    }

    // 9. Require the scheduler to have stayed enabled without ejecting tasks.
    if (scheduler) {
        try w.writeAll(
            \\/share/xsprof-guest scheduler-state --require-no-reject --output /share/scheduler-state.json || { echo "xsprof-lab: the scheduler was ejected or disabled during the run" >&2; exit 46; }
            \\sched_stop
            \\sched_pid=
            \\
        );
    }

    // 10. Restore and verify every sysctl.
    if (arm_config.mutations.len != 0) {
        for (arm_config.mutations, 0..) |mutation, index| {
            const path = try sysctlPath(allocator, mutation.key);
            try w.print("printf '%s\\n' \"$before{d}\" > {s}\n", .{ index, path });
            try w.print("restored{d}=$(cat {s})\n", .{ index, path });
            try w.print("printf 'XSPROF restored{d}=%s\\n' \"$restored{d}\"\n", .{ index, index });
            try w.print("[ \"$restored{d}\" = \"$before{d}\" ] || {{ echo \"xsprof-lab: mutation {s} was not restored\" >&2; exit 43; }}\n", .{ index, index, mutation.id });
        }
    }
    try w.writeAll("echo XSPROF-OK\n");
    return text.toOwnedSlice();
}

fn failureReason(allocator: std.mem.Allocator, term: std.process.Child.Term, stderr: []const u8, stdout: []const u8, arm: scenario_mod.ArmKind) ![]const u8 {
    const code = switch (term) {
        .exited => |value| value,
        else => return std.fmt.allocPrint(allocator, "the {s} guest was killed", .{arm.name()}),
    };
    const detail = common.failureDetail(stderr, stdout);
    const fallback = switch (code) {
        41 => "a sysctl mutation did not take effect in the guest",
        42 => "the guest workload failed",
        43 => "a sysctl mutation was not restored in the guest",
        44 => "the guest capture failed",
        45 => "the guest could not start the sched_ext scheduler",
        46 => "the sched_ext scheduler did not stay enabled and clean",
        else => "the guest command failed",
    };
    return std.fmt.allocPrint(allocator, "the {s} arm failed: {s}", .{ arm.name(), if (detail.len != 0) detail else fallback });
}

const Metrics = struct {
    samples: u64,
    missed: u64,
    p50_us: u64,
    p99_us: u64,
    p999_us: u64,
    max_us: u64,
    elapsed_us: u64,
    outliers: []const decision.Outlier = &.{},
    steal_delta_jiffies: ?u64 = null,
};

fn intField(object: std.json.ObjectMap, key: []const u8) !u64 {
    const value = object.get(key) orelse return error.MissingMetric;
    return switch (value) {
        .integer => |number| if (number >= 0) @intCast(number) else error.MissingMetric,
        else => error.MissingMetric,
    };
}

fn boolField(object: std.json.ObjectMap, key: []const u8) !bool {
    const value = object.get(key) orelse return error.MissingMetric;
    return switch (value) {
        .bool => |flag| flag,
        else => error.InvalidWorkload,
    };
}

fn optIntField(object: std.json.ObjectMap, key: []const u8) !?u64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .integer => |number| if (number >= 0) @intCast(number) else error.InvalidWorkload,
        else => error.InvalidWorkload,
    };
}

/// Decode the optional `steal` block. A missing block (or a v1 document) means
/// steal was not measured; an object with unusable fields is invalid.
fn parseSteal(object: std.json.ObjectMap) !?u64 {
    const value = object.get("steal") orelse return null;
    const steal = switch (value) {
        .object => |inner| inner,
        else => return error.InvalidWorkload,
    };
    const delta = (try optIntField(steal, "delta_jiffies")) orelse return null;
    const before = try optIntField(steal, "before");
    const after = try optIntField(steal, "after");
    if (before != null and after != null and after.? < before.?) return error.InvalidWorkload;
    return delta;
}

/// Decode and bound the retained outlier array. Each entry must be internally
/// consistent: a CPU inside the VM, a thread slot the workload could have used,
/// a non-negative latency no larger than the reported maximum, and deadline
/// ordering (the guest sorts before writing).
fn parseOutliers(
    allocator: std.mem.Allocator,
    root: std.json.ObjectMap,
    cpus: u32,
    threads: u32,
    reported_max_us: u64,
) ![]const decision.Outlier {
    const value = root.get("outliers") orelse return &.{};
    const array = switch (value) {
        .array => |items| items,
        else => return error.InvalidWorkload,
    };
    if (array.items.len > contract.max_outlier_entries) return error.InvalidWorkload;
    if (array.items.len == 0) return &.{};
    const out = try allocator.alloc(decision.Outlier, array.items.len);
    var previous_deadline: u64 = 0;
    for (array.items, 0..) |item, index| {
        const object = switch (item) {
            .object => |inner| inner,
            else => return error.InvalidWorkload,
        };
        const entry = decision.Outlier{
            .thread_id = std.math.cast(u32, try intField(object, "thread_id")) orelse return error.InvalidWorkload,
            .tid = std.math.cast(u32, try intField(object, "tid")) orelse return error.InvalidWorkload,
            .cpu = std.math.cast(u32, try intField(object, "cpu")) orelse return error.InvalidWorkload,
            .deadline_ns = try intField(object, "deadline_ns"),
            .observed_ns = try intField(object, "observed_ns"),
            .late_us = try intField(object, "late_us"),
        };
        if (entry.thread_id >= threads) return error.InvalidWorkload;
        if (entry.tid == 0) return error.InvalidWorkload;
        if (entry.cpu >= cpus) return error.InvalidWorkload;
        if (entry.observed_ns < entry.deadline_ns) return error.InvalidWorkload;
        if (entry.late_us > reported_max_us) return error.InvalidWorkload;
        if (index != 0 and entry.deadline_ns < previous_deadline) return error.InvalidWorkload;
        previous_deadline = entry.deadline_ns;
        out[index] = entry;
    }
    return out;
}

/// Validate the guest's workload document against the scenario. A missing or
/// inconsistent metric refuses; the host never fills one in. Both schema
/// versions are accepted: v1 carries aggregates only, v2 adds the retained
/// outliers and the steal block.
fn parseWorkload(allocator: std.mem.Allocator, bytes: []const u8, opts: ParseOptions) !Metrics {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{}) catch return error.InvalidWorkload;
    const root = switch (parsed) {
        .object => |object| object,
        else => return error.InvalidWorkload,
    };
    const schema_value = root.get("schema") orelse return error.InvalidWorkload;
    const schema = switch (schema_value) {
        .string => |text| text,
        else => return error.InvalidWorkload,
    };
    const is_v2 = std.mem.eql(u8, schema, contract.workload_schema_v2);
    if (!is_v2 and !std.mem.eql(u8, schema, contract.workload_schema_v1)) return error.InvalidWorkload;
    const host_mutation_value = root.get("host_mutation") orelse return error.InvalidWorkload;
    const host_mutation = switch (host_mutation_value) {
        .bool => |value| value,
        else => return error.InvalidWorkload,
    };
    if (host_mutation) return error.InvalidWorkload;

    const config = switch (root.get("config") orelse return error.MissingMetric) {
        .object => |object| object,
        else => return error.InvalidWorkload,
    };
    const expected = opts.workload;
    if (try intField(config, "threads") != @as(u64, expected.threads)) return error.InvalidWorkload;
    if (try intField(config, "period_us") != @as(u64, expected.period_us)) return error.InvalidWorkload;
    if (try intField(config, "seconds") != @as(u64, expected.seconds)) return error.InvalidWorkload;
    if (try intField(config, "warmup_seconds") != @as(u64, expected.warmup_seconds)) return error.InvalidWorkload;
    if (try intField(config, "load_threads") != @as(u64, expected.load_threads)) return error.InvalidWorkload;
    // v2 pins the scheduling shape too: an aligned run is the wake-all herd.
    if (is_v2) {
        if (try boolField(config, "aligned_start") != (expected.profile == .wake_all)) return error.InvalidWorkload;
        if (try intField(config, "fork_storm") != @as(u64, expected.fork_storm)) return error.InvalidWorkload;
    }

    const aggregate = switch (root.get("aggregate") orelse return error.MissingMetric) {
        .object => |object| object,
        else => return error.InvalidWorkload,
    };
    const metrics = Metrics{
        .samples = try intField(aggregate, "samples"),
        .missed = try intField(aggregate, "missed"),
        .p50_us = try intField(aggregate, "p50_us"),
        .p99_us = try intField(aggregate, "p99_us"),
        .p999_us = try intField(aggregate, "p999_us"),
        .max_us = try intField(aggregate, "max_us"),
        .elapsed_us = try intField(aggregate, "elapsed_us"),
    };
    if (metrics.samples == 0) return error.MissingMetric;
    if (metrics.missed > metrics.samples) return error.InvalidWorkload;
    if (metrics.p50_us > metrics.p99_us or metrics.p99_us > metrics.p999_us or metrics.p999_us > metrics.max_us) {
        return error.InvalidWorkload;
    }
    if (metrics.max_us > 60 * std.time.us_per_s) return error.InvalidWorkload;
    if (metrics.elapsed_us != @as(u64, expected.seconds) * std.time.us_per_s) return error.InvalidWorkload;
    const slots = @as(u64, expected.seconds) * std.time.us_per_s / @as(u64, expected.period_us) + 2;
    const max_samples = @as(u64, expected.threads) * slots;
    if (metrics.samples > max_samples) return error.InvalidWorkload;

    var outliers: []const decision.Outlier = &.{};
    var steal: ?u64 = null;
    if (is_v2) {
        outliers = try parseOutliers(allocator, root, opts.cpus, expected.threads, metrics.max_us);
        steal = try parseSteal(root);
        if (outliers.len != 0) {
            const retainer = switch (root.get("outlier_config") orelse return error.InvalidWorkload) {
                .object => |object| object,
                else => return error.InvalidWorkload,
            };
            const k = try intField(retainer, "k");
            if (k == 0 or k > contract.max_outliers) return error.InvalidWorkload;
        }
    }
    return .{
        .samples = metrics.samples,
        .missed = metrics.missed,
        .p50_us = metrics.p50_us,
        .p99_us = metrics.p99_us,
        .p999_us = metrics.p999_us,
        .max_us = metrics.max_us,
        .elapsed_us = metrics.elapsed_us,
        .outliers = outliers,
        .steal_delta_jiffies = steal,
    };
}

/// The guest exits 46 when the scheduler was unhealthy, but the host proves the
/// same claim from the bytes it copied rather than trusting the exit code alone.
fn validateSchedulerState(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{}) catch return error.InvalidSchedulerState;
    const object = switch (parsed) {
        .object => |inner| inner,
        else => return error.InvalidSchedulerState,
    };
    const enabled = switch (object.get("enabled") orelse return error.InvalidSchedulerState) {
        .bool => |value| value,
        else => return error.InvalidSchedulerState,
    };
    if (!enabled) return error.SchedulerNotEnabled;
    switch (object.get("nr_rejected") orelse return error.InvalidSchedulerState) {
        .null => {},
        .integer => |count| if (count != 0) return error.SchedulerEjectedTasks,
        else => return error.InvalidSchedulerState,
    }
}

/// Join the retained worst wakeups to the capture window and persist the
/// result. A window that cannot be correlated is a refusal, not a silent
/// PASS: the scenario asked for capture and the evidence does not support it.
fn attributeOutliers(
    io: std.Io,
    allocator: std.mem.Allocator,
    window_path: []const u8,
    run_dir: []const u8,
    metrics: Metrics,
    opts: Options,
) !void {
    if (metrics.outliers.len == 0) return;
    const samples = try allocator.alloc(attribution.Outlier, metrics.outliers.len);
    for (metrics.outliers, 0..) |entry, index| {
        samples[index] = .{
            .thread_id = entry.thread_id,
            .tid = entry.tid,
            .cpu = entry.cpu,
            .deadline_ns = entry.deadline_ns,
            .observed_ns = entry.observed_ns,
            .late_us = entry.late_us,
        };
    }
    const result = attribution.analyze(io, allocator, window_path, samples, opts.scenario.workload.period_us) catch |err| {
        return switch (err) {
            error.InvalidWindow => error.InvalidAttributionWindow,
            error.LineTooLong => error.InvalidAttributionWindow,
            else => err,
        };
    };
    try evidence.writeAttribution(io, allocator, run_dir, result);
}

fn writeBytes(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

/// Run one arm/run. The machine is stopped and deleted on every path.
pub fn run(io: std.Io, allocator: std.mem.Allocator, opts: Options) !Result {
    const work = try std.fmt.allocPrint(allocator, "{s}/{s}-run-{d}", .{ opts.lab_root, opts.arm.name(), opts.run });
    const state_dir = try common.join(allocator, work, "state");
    const share_dir = try common.join(allocator, work, "share");
    const lib_dir = try common.join(allocator, work, "lib");
    const work_dirs = [_][]const u8{
        work,
        state_dir,
        share_dir,
        lib_dir,
        try common.join(allocator, work, "home"),
        try common.join(allocator, work, "tmp"),
    };
    try common.createDirs(io, &work_dirs);

    const smolvm_path = try common.absolutePath(io, allocator, opts.backend.smolvm);
    const kernel_lib = try common.absolutePath(io, allocator, opts.kernel_lib);
    try common.assembleLibDir(io, allocator, smolvm_path, kernel_lib, lib_dir);

    const guest_source = try common.absolutePath(io, allocator, opts.backend.guest_bin);
    const workload_source = try common.absolutePath(io, allocator, opts.backend.workload_bin);
    const guest_path = try common.join(allocator, share_dir, "xsprof-guest");
    const workload_path = try common.join(allocator, share_dir, "xsprof-workload");
    try common.copyFile(io, guest_source, guest_path, true);
    try common.copyFile(io, workload_source, workload_path, true);
    if (opts.scheduler_artifact) |artifact| {
        const stat = std.Io.Dir.cwd().statFile(io, artifact, .{ .follow_symlinks = false }) catch |err| {
            return refusedText(allocator, "cannot stat the {s} scheduler artifact: {s}", .{ opts.arm.name(), @errorName(err) });
        };
        if (stat.kind != .file) return refusedText(allocator, "the {s} scheduler artifact is not a regular file", .{opts.arm.name()});
        if (stat.size > max_scheduler_bytes) {
            return refusedText(allocator, "the {s} scheduler artifact is larger than {d} bytes", .{ opts.arm.name(), max_scheduler_bytes });
        }
        const dest = try common.join(allocator, share_dir, scheduler_share_name);
        common.copyFile(io, artifact, dest, true) catch |err| {
            return refusedText(allocator, "cannot stage the {s} scheduler artifact: {s}", .{ opts.arm.name(), @errorName(err) });
        };
        // Re-hash the staged copy so the evidence names the bytes the guest ran,
        // not the bytes the host happened to hash earlier.
        const staged = common.sha256File(io, dest) catch |err| {
            return refusedText(allocator, "cannot hash the staged scheduler artifact: {s}", .{@errorName(err)});
        };
        if (opts.scheduler_sha256) |expected| {
            if (!std.mem.eql(u8, &staged, expected)) {
                return refusedText(allocator, "the {s} scheduler artifact changed while it was staged", .{opts.arm.name()});
            }
        }
    }

    const child_env = try smolvm.environment(allocator, opts.host_env, work, lib_dir);
    const machine = smolvm.Machine{
        .smolvm = smolvm_path,
        .state_dir = state_dir,
        .name = try std.fmt.allocPrint(allocator, "xsprof-ab-{s}-r{d}-{s}", .{ opts.arm.name(), opts.run, opts.name_tag }),
        .image = opts.scenario.image,
        .cpus = opts.scenario.cpus,
        .memory_mib = opts.scenario.memory_mib,
        .share_host = share_dir,
    };
    defer common.stopAndDelete(io, allocator, &machine, child_env);

    {
        var outcome = smolvm.run(io, allocator, child_env, try smolvm.createArgv(allocator, &machine)) catch |err| {
            return refusedText(allocator, "cannot run smolvm create: {s}", .{@errorName(err)});
        };
        defer outcome.deinit(allocator);
        if (!outcome.success()) return refusedText(allocator, "smolvm create failed for the {s} arm: {s}", .{ opts.arm.name(), common.failureDetail(outcome.stderr, outcome.stdout) });
    }
    {
        var outcome = smolvm.run(io, allocator, child_env, try smolvm.startArgv(allocator, &machine)) catch |err| {
            return refusedText(allocator, "cannot run smolvm start: {s}", .{@errorName(err)});
        };
        defer outcome.deinit(allocator);
        if (!outcome.success()) return refusedText(allocator, "smolvm start failed for the {s} arm: {s}", .{ opts.arm.name(), common.failureDetail(outcome.stderr, outcome.stdout) });
    }

    const script = try buildScript(allocator, opts.scenario.*, opts.arm);
    var outcome = smolvm.run(io, allocator, child_env, try smolvm.execArgv(allocator, &machine, script)) catch |err| {
        return refusedText(allocator, "cannot run smolvm exec: {s}", .{@errorName(err)});
    };
    defer outcome.deinit(allocator);
    if (!outcome.success()) return .{ .refused = try failureReason(allocator, outcome.term, outcome.stderr, outcome.stdout, opts.arm) };

    var markers = try @import("markers.zig").Markers.parse(allocator, outcome.stdout);
    defer markers.deinit();
    if (markers.get("ok") == null) return refusedText(allocator, "the {s} guest did not report success", .{opts.arm.name()});
    const kernel = markers.get("kernel") orelse return refusedText(allocator, "the {s} guest did not report its kernel", .{opts.arm.name()});
    const cmdline = markers.get("cmdline") orelse "unknown";

    const arm_config = opts.scenario.arm(opts.arm);
    var mutation_facts = try allocator.alloc(evidence.MutationFact, arm_config.mutations.len);
    for (arm_config.mutations, 0..) |mutation, index| {
        const before_key = try std.fmt.allocPrint(allocator, "before{d}", .{index});
        const after_key = try std.fmt.allocPrint(allocator, "after{d}", .{index});
        const restored_key = try std.fmt.allocPrint(allocator, "restored{d}", .{index});
        const before = markers.get(before_key) orelse return refusedText(allocator, "the {s} guest did not report mutation {d}'s before value", .{ opts.arm.name(), index });
        const after = markers.get(after_key) orelse return refusedText(allocator, "the {s} guest did not report mutation {d}'s after value", .{ opts.arm.name(), index });
        const restored = markers.get(restored_key) orelse return refusedText(allocator, "the {s} guest did not report mutation {d}'s restored value", .{ opts.arm.name(), index });
        const applied = std.mem.eql(u8, after, mutation.value);
        const was_restored = std.mem.eql(u8, restored, before);
        if (!applied) return refusedText(allocator, "the {s} arm did not apply mutation \"{s}\"", .{ opts.arm.name(), mutation.id });
        if (!was_restored) return refusedText(allocator, "the {s} arm did not restore mutation \"{s}\"", .{ opts.arm.name(), mutation.id });
        mutation_facts[index] = .{
            .id = mutation.id,
            .key = mutation.key,
            .before = try allocator.dupe(u8, before),
            .after = try allocator.dupe(u8, after),
            .restored = was_restored,
        };
    }

    const run_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/run-{d}", .{ opts.out_dir, opts.arm.name(), opts.run });
    try common.ensureDirAbsolute(io, run_dir);
    const workload_share = try common.join(allocator, share_dir, "workload.json");
    const workload_bytes = common.readGuestFileAlloc(io, allocator, workload_share, max_workload_bytes) catch |err| {
        return refusedText(allocator, "the {s} arm produced no usable workload.json: {s}", .{ opts.arm.name(), @errorName(err) });
    };
    const metrics = parseWorkload(allocator, workload_bytes, .{
        .workload = opts.scenario.workload,
        .cpus = opts.scenario.cpus,
    }) catch |err| {
        return refusedText(allocator, "the {s} workload evidence is invalid: {s}", .{ opts.arm.name(), @errorName(err) });
    };
    const workload_out = try common.join(allocator, run_dir, "workload.json");
    try writeBytes(io, workload_out, workload_bytes);

    if (opts.scenario.capture != null) {
        const window_share = try common.join(allocator, share_dir, "window.ndjson");
        const window_out = try common.join(allocator, run_dir, "window.ndjson");
        _ = common.copyGuestFile(io, window_share, window_out, max_window_bytes) catch |err| {
            return refusedText(allocator, "the {s} arm produced no usable capture window: {s}", .{ opts.arm.name(), @errorName(err) });
        };
        attributeOutliers(io, allocator, window_out, run_dir, metrics, opts) catch |err| {
            return refusedText(allocator, "the {s} capture window cannot be attributed: {s}", .{ opts.arm.name(), @errorName(err) });
        };
    }

    if (opts.scheduler_artifact != null) {
        const state_share = try common.join(allocator, share_dir, "scheduler-state.json");
        const state_bytes = common.readGuestFileAlloc(io, allocator, state_share, max_scheduler_state_bytes) catch |err| {
            return refusedText(allocator, "the {s} arm produced no usable scheduler-state.json: {s}", .{ opts.arm.name(), @errorName(err) });
        };
        validateSchedulerState(allocator, state_bytes) catch |err| {
            return refusedText(allocator, "the {s} arm did not prove a healthy scheduler: {s}", .{ opts.arm.name(), @errorName(err) });
        };
        try evidence.writeScheduler(io, allocator, run_dir, state_bytes);
    }

    try evidence.writeGuest(io, allocator, run_dir, .{
        .arm = opts.arm,
        .run = opts.run,
        .vm = machine.name,
        .image = opts.scenario.image,
        .kernel = kernel,
        .kernel_lib = kernel_lib,
        .kernel_sha256 = &opts.kernel_sha256,
        .workload_sha256 = &opts.workload_sha256,
        .agent_sha256 = &opts.guest_sha256,
        .cmdline = cmdline,
        .mutations = mutation_facts,
        .scheduler_artifact_sha256 = opts.scheduler_sha256 orelse "",
    });
    return .{ .ok = .{
        .arm = opts.arm,
        .run = opts.run,
        .kernel = try allocator.dupe(u8, kernel),
        .kernel_sha256 = try allocator.dupe(u8, &opts.kernel_sha256),
        .workload_sha256 = try allocator.dupe(u8, &opts.workload_sha256),
        .samples = metrics.samples,
        .missed = metrics.missed,
        .p50_us = metrics.p50_us,
        .p99_us = metrics.p99_us,
        .p999_us = metrics.p999_us,
        .max_us = metrics.max_us,
        .elapsed_us = metrics.elapsed_us,
        .outliers = metrics.outliers,
        .steal_delta_jiffies = metrics.steal_delta_jiffies,
    } };
}

const testing = std.testing;

test "workload parser refuses missing metrics and inconsistent values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const expected = scenario_mod.Workload{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 };
    const opts = ParseOptions{ .workload = expected, .cpus = 4 };
    const text =
        \\{"aggregate":{"elapsed_us":2000000,"max_us":120,"missed":0,"p50_us":10,"p99_us":40,"p999_us":80,"samples":4000},"config":{"load_threads":0,"period_us":1000,"seconds":2,"threads":2,"warmup_seconds":0},"host_mutation":false,"schema":"xsprof/workload/v1","threads":[]}
    ;
    const ok = try parseWorkload(allocator, text, opts);
    try testing.expectEqual(@as(u64, 4000), ok.samples);
    try testing.expectEqual(@as(usize, 0), ok.outliers.len);
    try testing.expectEqual(@as(?u64, null), ok.steal_delta_jiffies);
    const wrong = try std.mem.replaceOwned(u8, allocator, text, "\"samples\":4000", "\"samples\":0");
    try testing.expectError(error.MissingMetric, parseWorkload(allocator, wrong, opts));
    const inconsistent = try std.mem.replaceOwned(u8, allocator, text, "\"p99_us\":40", "\"p99_us\":90");
    try testing.expectError(error.InvalidWorkload, parseWorkload(allocator, inconsistent, opts));
}

test "a v2 document carries bounded outliers and a steal delta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const expected = scenario_mod.Workload{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 };
    const opts = ParseOptions{ .workload = expected, .cpus = 4 };
    const text =
        \\{"aggregate":{"elapsed_us":2000000,"max_us":120,"missed":0,"p50_us":10,"p99_us":40,"p999_us":80,"samples":4000},"config":{"aligned_start":false,"fork_storm":0,"load_threads":0,"period_us":1000,"seconds":2,"threads":2,"warmup_seconds":0},"host_mutation":false,"outlier_config":{"evicted":0,"k":256},"outliers":[{"cpu":1,"deadline_ns":1000,"late_us":90,"observed_ns":1090,"thread_id":1,"tid":4242}],"schema":"xsprof/workload/v2","steal":{"after":12,"before":4,"delta_jiffies":8,"elapsed_us":2000000},"threads":[]}
    ;
    const ok = try parseWorkload(allocator, text, opts);
    try testing.expectEqual(@as(usize, 1), ok.outliers.len);
    try testing.expectEqual(@as(u32, 1), ok.outliers[0].thread_id);
    try testing.expectEqual(@as(?u64, 8), ok.steal_delta_jiffies);

    // A CPU id outside the VM width is a tampered document.
    const bad_cpu = try std.mem.replaceOwned(u8, allocator, text, "\"cpu\":1", "\"cpu\":9");
    try testing.expectError(error.InvalidWorkload, parseWorkload(allocator, bad_cpu, opts));
    // A thread slot the workload never spawned is likewise invalid.
    const bad_thread = try std.mem.replaceOwned(u8, allocator, text, "\"thread_id\":1", "\"thread_id\":7");
    try testing.expectError(error.InvalidWorkload, parseWorkload(allocator, bad_thread, opts));
    // An observed time before its deadline is impossible.
    const bad_clock = try std.mem.replaceOwned(u8, allocator, text, "\"observed_ns\":1090", "\"observed_ns\":900");
    try testing.expectError(error.InvalidWorkload, parseWorkload(allocator, bad_clock, opts));
    // A steal delta that implies a counter going backwards is refused.
    const bad_steal = try std.mem.replaceOwned(u8, allocator, text, "\"after\":12", "\"after\":2");
    try testing.expectError(error.InvalidWorkload, parseWorkload(allocator, bad_steal, opts));
}

test "baseline and candidate scripts differ only by arm mutations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenario_mod.Scenario{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .runs = 2,
        .image = "alpine",
        .cpus = 2,
        .memory_mib = 1024,
        .baseline = .{ .kernel_lib = "a", .mutations = &.{} },
        .candidate = .{ .kernel_lib = "b", .mutations = &.{.{ .id = "m1", .key = "vm.swappiness", .value = "10" }} },
        .workload = .{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 },
        .capture = null,
        .decide = .{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null },
    };
    defer scenario.arena.deinit();
    const baseline = try buildScript(allocator, scenario, .baseline);
    const candidate = try buildScript(allocator, scenario, .candidate);
    try testing.expect(std.mem.indexOf(u8, baseline, "restore_all") == null);
    try testing.expect(std.mem.indexOf(u8, candidate, "restore_all") != null);
    try testing.expect(std.mem.indexOf(u8, candidate, "/proc/sys/vm/swappiness") != null);
    try testing.expect(std.mem.indexOf(u8, baseline, "--threads 2 --period-us 1000 --seconds 2") != null);
    for ([_][]const u8{ baseline, candidate }) |script| {
        var process = try std.process.run(allocator, testing.io, .{
            .argv = &.{ "sh", "-n", "-c", script },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        defer allocator.free(process.stdout);
        defer allocator.free(process.stderr);
        try testing.expect(process.term.success());
    }
}

test "a scheduler arm starts scx before capture and stops it before restore" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = scenario_mod.Scenario{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .runs = 2,
        .image = "alpine",
        .cpus = 2,
        .memory_mib = 1024,
        .baseline = .{ .kernel_lib = "a", .mutations = &.{} },
        .candidate = .{
            .kernel_lib = "a",
            .mutations = &.{.{ .id = "m1", .key = "kernel.sched_rr_timeslice_ms", .value = "50" }},
            .scheduler_artifact = "/srv/scx/scx_bpfland",
        },
        .workload = .{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 },
        .capture = .{ .tracepoints = &.{ "sched/sched_switch", "sched/sched_wakeup" } },
        .decide = .{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null },
    };
    defer scenario.arena.deinit();
    const script = try buildScript(allocator, scenario, .candidate);

    // One EXIT trap that stops the scheduler before restoring sysctls.
    try testing.expect(std.mem.indexOf(u8, script, "cleanup() { sched_stop; restore_all; }") != null);
    try testing.expect(std.mem.indexOf(u8, script, "trap cleanup EXIT") != null);
    try testing.expect(std.mem.indexOf(u8, script, "trap restore_all EXIT") == null);

    // The scheduler must be running before the recorder starts.
    const start = std.mem.indexOf(u8, script, "/share/xsprof-scheduler").?;
    const enabled = std.mem.indexOf(u8, script, "--wait-enabled").?;
    const record = std.mem.indexOf(u8, script, "xsprof-guest record").?;
    try testing.expect(start < enabled and enabled < record);

    // The health re-check happens after the workload and before the restore.
    const healthy = std.mem.indexOf(u8, script, "--require-no-reject").?;
    const restored = std.mem.indexOf(u8, script, "XSPROF restored0").?;
    try testing.expect(healthy < restored);

    // An arm without a scheduler never mentions the scx machinery.
    const baseline = try buildScript(allocator, scenario, .baseline);
    try testing.expect(std.mem.indexOf(u8, baseline, "sched_ext") == null);
    try testing.expect(std.mem.indexOf(u8, baseline, "sched_stop") == null);

    for ([_][]const u8{ script, baseline }) |body| {
        var process = try std.process.run(allocator, testing.io, .{
            .argv = &.{ "sh", "-n", "-c", body },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        defer allocator.free(process.stdout);
        defer allocator.free(process.stderr);
        if (!process.term.success()) {
            std.debug.print("shell syntax error: {s}\n", .{process.stderr});
            return error.TestUnexpectedResult;
        }
    }
}

fn profileScenario(profile: scenario_mod.Profile) scenario_mod.Scenario {
    return .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .runs = 2,
        .image = "alpine",
        .cpus = 2,
        .memory_mib = 1024,
        .baseline = .{ .kernel_lib = "a", .mutations = &.{} },
        .candidate = .{ .kernel_lib = "b", .mutations = &.{} },
        .workload = .{
            .threads = 2,
            .period_us = 1000,
            .seconds = 2,
            .warmup_seconds = 0,
            .load_threads = 0,
            .profile = profile,
            .cgroup_quota_us = if (profile == .cgroup_quota) 50000 else null,
            .cgroup_period_us = if (profile == .cgroup_quota) 100000 else null,
        },
        .capture = null,
        .decide = .{ .wakeup_p99_max_regression_pct = 10, .missed_deadline_max = 0, .throughput_min_ratio = null },
    };
}

fn expectShellSyntax(allocator: std.mem.Allocator, body: []const u8) !void {
    var process = try std.process.run(allocator, testing.io, .{
        .argv = &.{ "sh", "-n", "-c", body },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer allocator.free(process.stdout);
    defer allocator.free(process.stderr);
    if (!process.term.success()) {
        std.debug.print("--- generated script ---\n{s}\n------------------------\n", .{body});
        return error.TestUnexpectedResult;
    }
}

test "the cgroup_quota profile runs the workload inside a throttled cgroup" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = profileScenario(.cgroup_quota);
    defer scenario.arena.deinit();
    const script = try buildScript(allocator, scenario, .baseline);

    try testing.expect(std.mem.indexOf(u8, script, "cgroup.controllers") != null);
    try testing.expect(std.mem.indexOf(u8, script, "printf '50000 100000\\n' > \"$CG/cpu.max\"") != null);
    try testing.expect(std.mem.indexOf(u8, script, "cgroup.procs") != null);
    try testing.expect(std.mem.indexOf(u8, script, "xsprof-cgroup") != null);
    // The runner must be exec'd, not left as a child of a throttled shell.
    try testing.expect(std.mem.indexOf(u8, script, "shift; exec \"$@\"") != null);
    try testing.expect(std.mem.indexOf(u8, script, "--aligned-start") == null);
    try expectShellSyntax(allocator, script);
}

test "the wake_all profile aligns every thread on one epoch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = profileScenario(.wake_all);
    defer scenario.arena.deinit();
    const script = try buildScript(allocator, scenario, .baseline);
    try testing.expect(std.mem.indexOf(u8, script, "--aligned-start") != null);
    try testing.expect(std.mem.indexOf(u8, script, "cgroup") == null);
    try expectShellSyntax(allocator, script);
}

test "a periodic arm passes neither the herd flag nor a cgroup" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scenario = profileScenario(.periodic);
    defer scenario.arena.deinit();
    const script = try buildScript(allocator, scenario, .baseline);
    try testing.expect(std.mem.indexOf(u8, script, "--aligned-start") == null);
    try testing.expect(std.mem.indexOf(u8, script, "cpu.max") == null);
    try expectShellSyntax(allocator, script);
}
