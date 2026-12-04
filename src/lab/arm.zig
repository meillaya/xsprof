//! One arm of one run: its own state dir, its own assembled SMOLVM_LIB_DIR,
//! its own VM. The guest applies that arm's mutations, starts the optional
//! recorder, runs the static workload, restores the sysctls, and leaves
//! workload.json plus the guest facts in the shared directory.

const std = @import("std");
const backend = @import("backend.zig");
const common = @import("common.zig");
const decision = @import("decision.zig");
const evidence = @import("evidence.zig");
const scenario_mod = @import("scenario.zig");
const smolvm = @import("smolvm.zig");

pub const max_workload_bytes: u64 = 1024 * 1024;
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
    name_tag: []const u8,
};

pub const Result = union(enum) {
    ok: decision.RunRow,
    refused: []const u8,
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
    return text.toOwnedSlice();
}

/// The guest script for one arm. Exit codes: 41 mutation, 42 workload,
/// 43 restore, 44 capture.
fn buildScript(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario, arm: scenario_mod.ArmKind) ![]const u8 {
    const arm_config = scenario.arm(arm);
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll(
        \\set -eu
        \\printf 'XSPROF kernel=%s\n' "$(uname -r)"
        \\printf 'XSPROF cmdline=%s\n' "$(cat /proc/cmdline 2>/dev/null || echo unknown)"
        \\
    );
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
        try w.writeAll("}\ntrap restore_all EXIT\n");
        for (arm_config.mutations, 0..) |mutation, index| {
            const path = try sysctlPath(allocator, mutation.key);
            try w.print("printf 'XSPROF before{d}=%s\\n' \"$before{d}\"\n", .{ index, index });
            try w.print("printf '%s\\n' '{s}' > {s}\n", .{ mutation.value, path });
            try w.print("after{d}=$(cat {s})\n", .{ index, path });
            try w.print("printf 'XSPROF after{d}=%s\\n' \"$after{d}\"\n", .{ index, index });
            try w.print("[ \"$after{d}\" = '{s}' ] || {{ echo \"xsprof-lab: mutation {s} did not take effect\" >&2; exit 41; }}\n", .{ index, mutation.value, mutation.id });
        }
    }
    if (scenario.capture != null) {
        try w.writeAll(
            \\mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true
            \\[ -e /sys/kernel/tracing/events/sched/sched_switch ] || { echo "xsprof-lab: capture requested but the guest has no sched/sched_switch tracepoint" >&2; exit 44; }
            \\
        );
        const command = try recordCommand(allocator, scenario);
        try w.print("{s} 2>/tmp/record.err &\nrec_pid=$!\n", .{command});
    }
    try w.print(
        "if ! /share/xsprof-workload --threads {d} --period-us {d} --seconds {d} --warmup-seconds {d} --load-threads {d} --output /share/workload.json 2>/tmp/workload.err; then\n",
        .{
            scenario.workload.threads,
            scenario.workload.period_us,
            scenario.workload.seconds,
            scenario.workload.warmup_seconds,
            scenario.workload.load_threads,
        },
    );
    try w.writeAll("  echo \"xsprof-lab: workload failed: $(head -n 1 /tmp/workload.err)\" >&2\n");
    if (scenario.capture != null) try w.writeAll("  kill -INT \"$rec_pid\" 2>/dev/null || true\n");
    try w.writeAll("  exit 42\nfi\n");
    if (scenario.capture != null) {
        try w.writeAll(
            \\if ! wait "$rec_pid"; then
            \\  echo "xsprof-lab: capture recorder failed: $(head -n 1 /tmp/record.err)" >&2
            \\  exit 44
            \\fi
            \\
        );
    }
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
};

fn intField(object: std.json.ObjectMap, key: []const u8) !u64 {
    const value = object.get(key) orelse return error.MissingMetric;
    return switch (value) {
        .integer => |number| if (number >= 0) @intCast(number) else error.MissingMetric,
        else => error.MissingMetric,
    };
}

/// Validate the guest's workload document against the scenario. A missing or
/// inconsistent metric refuses; the host never fills one in.
fn parseWorkload(allocator: std.mem.Allocator, bytes: []const u8, expected: scenario_mod.Workload) !Metrics {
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
    if (!std.mem.eql(u8, schema, "xsprof/workload/v1")) return error.InvalidWorkload;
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
    if (try intField(config, "threads") != @as(u64, expected.threads)) return error.InvalidWorkload;
    if (try intField(config, "period_us") != @as(u64, expected.period_us)) return error.InvalidWorkload;
    if (try intField(config, "seconds") != @as(u64, expected.seconds)) return error.InvalidWorkload;
    if (try intField(config, "warmup_seconds") != @as(u64, expected.warmup_seconds)) return error.InvalidWorkload;
    if (try intField(config, "load_threads") != @as(u64, expected.load_threads)) return error.InvalidWorkload;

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
    return metrics;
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
    const metrics = parseWorkload(allocator, workload_bytes, opts.scenario.workload) catch |err| {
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
    } };
}

const testing = std.testing;

test "workload parser refuses missing metrics and inconsistent values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const expected = scenario_mod.Workload{ .threads = 2, .period_us = 1000, .seconds = 2, .warmup_seconds = 0, .load_threads = 0 };
    const text =
        \\{"aggregate":{"elapsed_us":2000000,"max_us":120,"missed":0,"p50_us":10,"p99_us":40,"p999_us":80,"samples":4000},"config":{"load_threads":0,"period_us":1000,"seconds":2,"threads":2,"warmup_seconds":0},"host_mutation":false,"schema":"xsprof/workload/v1","threads":[]}
    ;
    const ok = try parseWorkload(allocator, text, expected);
    try testing.expectEqual(@as(u64, 4000), ok.samples);
    const wrong = try std.mem.replaceOwned(u8, allocator, text, "\"samples\":4000", "\"samples\":0");
    try testing.expectError(error.MissingMetric, parseWorkload(allocator, wrong, expected));
    const inconsistent = try std.mem.replaceOwned(u8, allocator, text, "\"p99_us\":40", "\"p99_us\":90");
    try testing.expectError(error.InvalidWorkload, parseWorkload(allocator, inconsistent, expected));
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
