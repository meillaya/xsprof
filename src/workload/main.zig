//! xsprof-workload: the lab VM's periodic-workload measurement agent.
//!
//! One periodic thread per requested slot is pinned to a CPU and woken with
//! absolute CLOCK_MONOTONIC deadlines; every wake records its late-to-run
//! microseconds in a bounded histogram. Optional spin threads create load.
//! The measured window starts after `--warmup-seconds`; the output is one
//! canonical `xsprof/workload/v1` JSON document.
//!
//! Built for x86_64-linux-musl and run only inside the lab VM. No allocation
//! happens in the hot loop; the histograms are allocated once at start.

const std = @import("std");
const json = @import("../core/json.zig");

const builtin = @import("builtin");
const contract = @import("../core/contract.zig");
const linux = std.os.linux;

pub const schema_version = contract.workload_schema_v2;
pub const hist_us = 4096;
pub const max_threads: u32 = 64;
pub const min_period_us: u32 = 100;
pub const max_period_us: u32 = 1_000_000;
pub const max_seconds: u32 = 600;
pub const max_warmup_seconds: u32 = 600;
pub const max_load_threads: u32 = 64;
pub const max_outliers: u32 = contract.max_outliers;

pub const Config = struct {
    threads: u32,
    period_us: u32,
    seconds: u32,
    warmup_seconds: u32,
    load_threads: u32,
    /// Schedule every thread against one shared epoch so they all wake on the
    /// same absolute deadlines. This is the wake-all herd; without it each
    /// thread sleeps on its own offset and the wakeups spread out.
    aligned_start: bool = false,
    /// Short-lived process churn: a compile/fork storm rather than the pure CPU
    /// pressure `load_threads` applies.
    fork_storm: u32 = 0,
};

pub const max_fork_storm: u32 = 16;

pub const ThreadResult = struct {
    id: u32,
    cpu: u32,
    samples: u64,
    missed: u64,
    max_us: u64,
};

/// One retained worst-latency observation. The ring keeps the `max_outliers`
/// largest `late_us` values seen across the run; the final document is sorted
/// by `deadline_ns` so the reader can join it to a scheduler capture window.
pub const OutlierSample = struct {
    /// The workload's own thread index (0..threads-1).
    thread_id: u32,
    /// The kernel thread id, which is what `sched_switch`/`sched_wakeup`
    /// record. Attribution joins on this, never on the index.
    tid: u32,
    cpu: u32,
    deadline_ns: u64,
    observed_ns: u64,
    late_us: u64,
};

fn usage(w: *std.Io.Writer) void {
    w.writeAll(
        \\usage: xsprof-workload --threads N --period-us U --seconds S
        \\       [--warmup-seconds W] [--load-threads L] [--fork-storm N]
        \\       [--aligned-start] --output PATH
        \\Measure periodic wake-to-run latency inside the lab VM. With
        \\--aligned-start every thread wakes on one shared absolute schedule.
        \\
    ) catch {};
}

fn fail(message: []const u8) noreturn {
    std.debug.print("xsprof-workload: {s}\n", .{message});
    std.process.exit(1);
}

fn nowNs() !u64 {
    var ts: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &ts);
    if (linux.errno(rc) != .SUCCESS) return error.ClockFailed;
    if (ts.sec < 0 or ts.nsec < 0) return error.ClockFailed;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn sleepUntil(deadline_ns: u64) !void {
    while (true) {
        var request = linux.timespec{
            .sec = @intCast(deadline_ns / std.time.ns_per_s),
            .nsec = @intCast(deadline_ns % std.time.ns_per_s),
        };
        const rc = linux.clock_nanosleep(.MONOTONIC, .{ .ABSTIME = true }, &request, null);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.SleepFailed,
        }
    }
}

/// Thread names are capped at 15 bytes by the kernel and are not namespaced,
/// so they are the one identity the guest workload and the scheduler capture
/// always agree on. Each measured slot gets a unique name.
pub fn threadName(slot: u32, buffer: *[16]u8) []const u8 {
    const text = std.fmt.bufPrint(buffer, "xsprof-w{d}", .{slot}) catch return "xsprof";
    return text;
}

fn setThreadName(slot: u32) void {
    var buffer: [16]u8 = undefined;
    const name = threadName(slot, &buffer);
    _ = linux.prctl(@backingInt(linux.PR.SET_NAME), @intFromPtr(name.ptr), 0, 0, 0);
}

fn pinToCpu(cpu: usize) void {
    var set: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
    const bits = @bitSizeOf(usize);
    const slot = cpu / bits;
    if (slot >= set.len) return;
    set[slot] |= @as(usize, 1) << @intCast(cpu % bits);
    linux.sched_setaffinity(0, &set) catch {};
}

const ThreadState = struct {
    config: Config,
    cpu: u32,
    id: u32,
    tid: u32 = 0,
    /// Shared absolute epoch when the run is aligned, otherwise 0 and each
    /// thread anchors on its own start time.
    epoch_ns: u64 = 0,
    hist: []u64,
    outliers: []OutlierSample,
    samples: u64 = 0,
    missed: u64 = 0,
    max_us: u64 = 0,
    outlier_count: u32 = 0,
    outlier_min: u32 = 0,
    outlier_evicted: u64 = 0,
};

/// Keep the `ring.len` worst observations without allocating or sorting in the
/// hot loop. Filling is O(1) amortised; a replacement rescans for the new
/// minimum only when it actually displaces an entry.
fn recordOutlier(state: *ThreadState, deadline_ns: u64, observed_ns: u64, late_us: u64) void {
    const ring = state.outliers;
    if (ring.len == 0) return;
    const sample = OutlierSample{
        .thread_id = state.id,
        .tid = state.tid,
        .cpu = state.cpu,
        .deadline_ns = deadline_ns,
        .observed_ns = observed_ns,
        .late_us = late_us,
    };
    if (state.outlier_count < ring.len) {
        const index = state.outlier_count;
        ring[index] = sample;
        state.outlier_count += 1;
        if (index == 0 or late_us < ring[state.outlier_min].late_us) state.outlier_min = index;
        return;
    }
    if (late_us <= ring[state.outlier_min].late_us) return;
    ring[state.outlier_min] = sample;
    state.outlier_evicted += 1;
    var min_index: u32 = 0;
    var min_late = ring[0].late_us;
    for (ring[1..state.outlier_count], 1..) |entry, index| {
        if (entry.late_us < min_late) {
            min_late = entry.late_us;
            min_index = @intCast(index);
        }
    }
    state.outlier_min = min_index;
}

fn recordSample(state: *ThreadState, deadline_ns: u64, observed_ns: u64, late_us: u64) void {
    state.samples += 1;
    if (late_us > state.max_us) state.max_us = late_us;
    if (late_us < hist_us - 1) {
        state.hist[late_us] += 1;
    } else {
        state.hist[hist_us - 1] += 1;
    }
    if (late_us > state.config.period_us) state.missed += 1;
    recordOutlier(state, deadline_ns, observed_ns, late_us);
}

fn periodicWorker(state: *ThreadState) void {
    pinToCpu(state.cpu);
    setThreadName(state.id);
    state.tid = @intCast(linux.gettid());
    const start = if (state.epoch_ns != 0) state.epoch_ns else (nowNs() catch return);
    const warmup_ns = @as(u64, state.config.warmup_seconds) * std.time.ns_per_s;
    const measure_start = start + warmup_ns;
    const end = start + @as(u64, state.config.seconds) * std.time.ns_per_s + warmup_ns;
    const period_ns = @as(u64, state.config.period_us) * std.time.ns_per_us;
    if (period_ns == 0) return;

    var slot: u64 = 1;
    while (true) : (slot += 1) {
        const deadline = start + slot * period_ns;
        if (deadline >= end) break;
        sleepUntil(deadline) catch return;
        const now = nowNs() catch return;
        if (now < measure_start) continue;
        const observed = if (now >= deadline) now else deadline;
        recordSample(state, deadline, observed, (observed - deadline) / std.time.ns_per_us);
    }
}

fn loadWorker(stop: *std.atomic.Value(bool), cpu: u32) void {
    pinToCpu(cpu);
    while (!stop.load(.acquire)) {
        std.atomic.spinLoopHint();
    }
}

/// Fork/exit churn. Unlike the spin load threads this creates short-lived
/// tasks, which exercises wakeups, context switches, and the fork path rather
/// than occupying a CPU with arithmetic.
fn forkWorker(stop: *std.atomic.Value(bool)) void {
    while (!stop.load(.acquire)) {
        const rc = linux.fork();
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            else => {
                std.atomic.spinLoopHint();
                continue;
            },
        }
        if (rc == 0) linux.exit(0);
        var status: i32 = 0;
        _ = linux.waitpid(@intCast(rc), &status, 0);
    }
}

fn percentile(hist: []const u64, max_us: u64, permille: u64) u64 {
    var total: u64 = 0;
    for (hist) |count| total += count;
    if (total == 0) return 0;
    const rank = @divTrunc(total * permille + 999, 1000);
    var cumulative: u64 = 0;
    for (hist, 0..) |count, us| {
        cumulative += count;
        if (cumulative >= rank) {
            if (us == hist.len - 1 and max_us > us) return max_us;
            return @intCast(us);
        }
    }
    return max_us;
}

pub const Aggregate = struct {
    samples: u64,
    missed: u64,
    max_us: u64,
    p50_us: u64,
    p99_us: u64,
    p999_us: u64,
    elapsed_us: u64,
};

pub const Measurement = struct {
    results: []ThreadResult,
    aggregate: Aggregate,
    /// The retained worst observations, sorted by `deadline_ns`. Bounded by
    /// `max_outliers`; `outlier_evicted` counts observations displaced by the
    /// ring after it filled.
    outliers: []OutlierSample,
    outlier_evicted: u64,
    steal_before_jiffies: ?u64,
    steal_after_jiffies: ?u64,
};

/// Read the aggregate `steal` field of `/proc/stat` in jiffies. Guest-only:
/// this is the VM's own view of time it was taken away by the host.
fn readStealJiffies(io: std.Io) ?u64 {
    const file = std.Io.Dir.openFileAbsolute(io, "/proc/stat", .{}) catch return null;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const text = reader.interface.allocRemaining(std.heap.smp_allocator, .limited(4096)) catch return null;
    defer std.heap.smp_allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "cpu ")) continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse return null;
        var index: usize = 0;
        while (fields.next()) |field| : (index += 1) {
            if (index == 7) return std.fmt.parseInt(u64, field, 10) catch null;
        }
        return null;
    }
    return null;
}

fn outlierAscending(_: void, a: OutlierSample, b: OutlierSample) bool {
    return a.deadline_ns < b.deadline_ns;
}

fn outlierWorstFirst(_: void, a: OutlierSample, b: OutlierSample) bool {
    if (a.late_us != b.late_us) return a.late_us > b.late_us;
    if (a.deadline_ns != b.deadline_ns) return a.deadline_ns < b.deadline_ns;
    return a.thread_id < b.thread_id;
}

/// Run one measurement. The caller owns `results` and `outliers` (allocator
/// lifetime).
pub fn measure(io: std.Io, allocator: std.mem.Allocator, config: Config) !Measurement {
    if (config.threads == 0 or config.threads > max_threads) return error.InvalidConfig;
    if (config.period_us < min_period_us or config.period_us > max_period_us) return error.InvalidConfig;
    if (config.seconds == 0 or config.seconds > max_seconds) return error.InvalidConfig;
    if (config.warmup_seconds > max_warmup_seconds or config.warmup_seconds >= config.seconds) return error.InvalidConfig;
    if (config.load_threads > max_load_threads) return error.InvalidConfig;
    if (config.fork_storm > max_fork_storm) return error.InvalidConfig;

    const cpu_count: u32 = @intCast(@max(1, std.Thread.getCpuCount() catch 1));
    // One epoch for an aligned run: every thread then sleeps to the same
    // absolute deadlines and the wakeups collapse into a herd.
    const epoch_ns: u64 = if (config.aligned_start) (nowNs() catch 0) else 0;
    const states = try allocator.alloc(ThreadState, config.threads);
    defer allocator.free(states);
    var hists = try allocator.alloc(u64, config.threads * hist_us);
    defer allocator.free(hists);
    @memset(hists, 0);
    const rings = try allocator.alloc(OutlierSample, @as(usize, config.threads) * max_outliers);
    defer allocator.free(rings);
    for (states, 0..) |*state, index| {
        state.* = .{
            .config = config,
            .cpu = @intCast(index % cpu_count),
            .id = @intCast(index),
            .epoch_ns = epoch_ns,
            .hist = hists[index * hist_us ..][0..hist_us],
            .outliers = rings[index * max_outliers ..][0..max_outliers],
        };
    }

    const steal_before = readStealJiffies(io);

    const periodic = try allocator.alloc(std.Thread, config.threads);
    defer allocator.free(periodic);
    for (states, 0..) |*state, index| {
        periodic[index] = try std.Thread.spawn(.{}, periodicWorker, .{state});
    }

    var stop = std.atomic.Value(bool).init(false);
    const load = try allocator.alloc(std.Thread, config.load_threads);
    defer allocator.free(load);
    for (load, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, loadWorker, .{ &stop, @as(u32, @intCast((config.threads + index) % cpu_count)) });
    }

    const forks = try allocator.alloc(std.Thread, config.fork_storm);
    defer allocator.free(forks);
    for (forks) |*thread| {
        thread.* = try std.Thread.spawn(.{}, forkWorker, .{&stop});
    }

    for (periodic) |thread| thread.join();
    stop.store(true, .release);
    for (load) |thread| thread.join();
    for (forks) |thread| thread.join();

    const steal_after = readStealJiffies(io);

    const results = try allocator.alloc(ThreadResult, config.threads);
    const combined = try allocator.alloc(u64, hist_us);
    defer allocator.free(combined);
    @memset(combined, 0);
    var total: Aggregate = .{ .samples = 0, .missed = 0, .max_us = 0, .p50_us = 0, .p99_us = 0, .p999_us = 0, .elapsed_us = @as(u64, config.seconds) * std.time.us_per_s };
    var evicted: u64 = 0;
    for (states, 0..) |state, index| {
        results[index] = .{
            .id = state.id,
            .cpu = state.cpu,
            .samples = state.samples,
            .missed = state.missed,
            .max_us = state.max_us,
        };
        total.samples += state.samples;
        total.missed += state.missed;
        if (state.max_us > total.max_us) total.max_us = state.max_us;
        evicted += state.outlier_evicted;
        for (combined, state.hist) |*to, count| to.* += count;
    }
    total.p50_us = percentile(combined, total.max_us, 500);
    total.p99_us = percentile(combined, total.max_us, 990);
    total.p999_us = percentile(combined, total.max_us, 999);

    const gathered = try allocator.alloc(OutlierSample, @as(usize, config.threads) * max_outliers);
    defer allocator.free(gathered);
    var gathered_len: usize = 0;
    for (states) |state| {
        for (state.outliers[0..state.outlier_count]) |entry| {
            gathered[gathered_len] = entry;
            gathered_len += 1;
        }
    }
    std.mem.sort(OutlierSample, gathered[0..gathered_len], {}, outlierWorstFirst);
    const kept = @min(gathered_len, max_outliers);
    std.mem.sort(OutlierSample, gathered[0..kept], {}, outlierAscending);
    const outliers = try allocator.dupe(OutlierSample, gathered[0..kept]);

    return .{
        .results = results,
        .aggregate = total,
        .outliers = outliers,
        .outlier_evicted = evicted,
        .steal_before_jiffies = steal_before,
        .steal_after_jiffies = steal_after,
    };
}

fn writeMeasurement(w: *std.Io.Writer, config: Config, measurement: Measurement) !void {
    var thread_values = try std.heap.smp_allocator.alloc(json.Value, measurement.results.len);
    defer std.heap.smp_allocator.free(thread_values);
    var thread_entries = try std.heap.smp_allocator.alloc([5]json.Entry, measurement.results.len);
    defer std.heap.smp_allocator.free(thread_entries);
    for (measurement.results, 0..) |result, index| {
        thread_entries[index] = .{
            .{ .key = "cpu", .value = .{ .unsigned = result.cpu } },
            .{ .key = "id", .value = .{ .unsigned = result.id } },
            .{ .key = "max_us", .value = .{ .unsigned = result.max_us } },
            .{ .key = "missed", .value = .{ .unsigned = result.missed } },
            .{ .key = "samples", .value = .{ .unsigned = result.samples } },
        };
        thread_values[index] = .{ .object = &thread_entries[index] };
    }
    const aggregate = [_]json.Entry{
        .{ .key = "elapsed_us", .value = .{ .unsigned = measurement.aggregate.elapsed_us } },
        .{ .key = "max_us", .value = .{ .unsigned = measurement.aggregate.max_us } },
        .{ .key = "missed", .value = .{ .unsigned = measurement.aggregate.missed } },
        .{ .key = "p50_us", .value = .{ .unsigned = measurement.aggregate.p50_us } },
        .{ .key = "p999_us", .value = .{ .unsigned = measurement.aggregate.p999_us } },
        .{ .key = "p99_us", .value = .{ .unsigned = measurement.aggregate.p99_us } },
        .{ .key = "samples", .value = .{ .unsigned = measurement.aggregate.samples } },
    };
    const config_entries = [_]json.Entry{
        .{ .key = "aligned_start", .value = .{ .boolean = config.aligned_start } },
        .{ .key = "fork_storm", .value = .{ .unsigned = config.fork_storm } },
        .{ .key = "load_threads", .value = .{ .unsigned = config.load_threads } },
        .{ .key = "period_us", .value = .{ .unsigned = config.period_us } },
        .{ .key = "seconds", .value = .{ .unsigned = config.seconds } },
        .{ .key = "threads", .value = .{ .unsigned = config.threads } },
        .{ .key = "warmup_seconds", .value = .{ .unsigned = config.warmup_seconds } },
    };
    var outlier_values = try std.heap.smp_allocator.alloc(json.Value, measurement.outliers.len);
    defer std.heap.smp_allocator.free(outlier_values);
    var outlier_entries = try std.heap.smp_allocator.alloc([6]json.Entry, measurement.outliers.len);
    defer std.heap.smp_allocator.free(outlier_entries);
    for (measurement.outliers, 0..) |entry, index| {
        outlier_entries[index] = .{
            .{ .key = "cpu", .value = .{ .unsigned = entry.cpu } },
            .{ .key = "deadline_ns", .value = .{ .unsigned = entry.deadline_ns } },
            .{ .key = "late_us", .value = .{ .unsigned = entry.late_us } },
            .{ .key = "observed_ns", .value = .{ .unsigned = entry.observed_ns } },
            .{ .key = "thread_id", .value = .{ .unsigned = entry.thread_id } },
            .{ .key = "tid", .value = .{ .unsigned = entry.tid } },
        };
        outlier_values[index] = .{ .object = &outlier_entries[index] };
    }
    const outlier_config = [_]json.Entry{
        .{ .key = "evicted", .value = .{ .unsigned = measurement.outlier_evicted } },
        .{ .key = "k", .value = .{ .unsigned = max_outliers } },
    };
    const elapsed_us = measurement.aggregate.elapsed_us;
    var steal_before: json.Value = .nul;
    var steal_after: json.Value = .nul;
    var steal_delta: u64 = 0;
    if (measurement.steal_before_jiffies) |before| {
        steal_before = .{ .unsigned = before };
        if (measurement.steal_after_jiffies) |after| {
            steal_after = .{ .unsigned = after };
            if (after >= before) steal_delta = after - before;
        }
    }
    const steal_entries = [_]json.Entry{
        .{ .key = "after", .value = steal_after },
        .{ .key = "before", .value = steal_before },
        .{ .key = "delta_jiffies", .value = .{ .unsigned = steal_delta } },
        .{ .key = "elapsed_us", .value = .{ .unsigned = elapsed_us } },
    };
    try json.write(w, .{ .object = &.{
        .{ .key = "aggregate", .value = .{ .object = &aggregate } },
        .{ .key = "config", .value = .{ .object = &config_entries } },
        .{ .key = "host_mutation", .value = .{ .boolean = false } },
        .{ .key = "outlier_config", .value = .{ .object = &outlier_config } },
        .{ .key = "outliers", .value = .{ .array = outlier_values } },
        .{ .key = "schema", .value = .{ .string = schema_version } },
        .{ .key = "steal", .value = .{ .object = &steal_entries } },
        .{ .key = "threads", .value = .{ .array = thread_values } },
    } });
}

fn writeOutput(io: std.Io, path: []const u8, config: Config, measurement: Measurement) !void {
    const file = if (path.len != 0 and path[0] == '/')
        try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true })
    else
        try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writeMeasurement(&writer.interface, config, measurement);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

pub fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 2 and (std.mem.eql(u8, args[1], "help") or std.mem.eql(u8, args[1], "--help"))) {
        var text: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&text);
        usage(&w);
        var out_buffer: [512]u8 = undefined;
        var out = std.Io.File.Writer.init(.stdout(), init.io, &out_buffer);
        try out.interface.writeAll(w.buffered());
        try out.interface.flush();
        return;
    }

    var threads: ?u32 = null;
    var period_us: ?u32 = null;
    var seconds: ?u32 = null;
    var warmup: u32 = 0;
    var load_threads: u32 = 0;
    var aligned_start = false;
    var fork_storm: u32 = 0;
    var output: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--threads")) {
            if (i + 1 >= args.len) fail("--threads requires a number");
            i += 1;
            threads = std.fmt.parseInt(u32, args[i], 10) catch fail("--threads must be an integer");
        } else if (std.mem.eql(u8, args[i], "--period-us")) {
            if (i + 1 >= args.len) fail("--period-us requires a number");
            i += 1;
            period_us = std.fmt.parseInt(u32, args[i], 10) catch fail("--period-us must be an integer");
        } else if (std.mem.eql(u8, args[i], "--seconds")) {
            if (i + 1 >= args.len) fail("--seconds requires a number");
            i += 1;
            seconds = std.fmt.parseInt(u32, args[i], 10) catch fail("--seconds must be an integer");
        } else if (std.mem.eql(u8, args[i], "--warmup-seconds")) {
            if (i + 1 >= args.len) fail("--warmup-seconds requires a number");
            i += 1;
            warmup = std.fmt.parseInt(u32, args[i], 10) catch fail("--warmup-seconds must be an integer");
        } else if (std.mem.eql(u8, args[i], "--load-threads")) {
            if (i + 1 >= args.len) fail("--load-threads requires a number");
            i += 1;
            load_threads = std.fmt.parseInt(u32, args[i], 10) catch fail("--load-threads must be an integer");
        } else if (std.mem.eql(u8, args[i], "--fork-storm")) {
            if (i + 1 >= args.len) fail("--fork-storm requires a number");
            i += 1;
            fork_storm = std.fmt.parseInt(u32, args[i], 10) catch fail("--fork-storm must be an integer");
        } else if (std.mem.eql(u8, args[i], "--aligned-start")) {
            aligned_start = true;
        } else if (std.mem.eql(u8, args[i], "--output")) {
            if (i + 1 >= args.len) fail("--output requires a path");
            i += 1;
            output = args[i];
        } else {
            fail("unknown option");
        }
    }
    const config = Config{
        .threads = threads orelse fail("--threads is required"),
        .period_us = period_us orelse fail("--period-us is required"),
        .seconds = seconds orelse fail("--seconds is required"),
        .warmup_seconds = warmup,
        .load_threads = load_threads,
        .aligned_start = aligned_start,
        .fork_storm = fork_storm,
    };
    const path = output orelse fail("--output is required");
    const measurement = measure(init.io, init.gpa, config) catch |err| {
        std.debug.print("xsprof-workload: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer init.gpa.free(measurement.results);
    defer init.gpa.free(measurement.outliers);
    writeOutput(init.io, path, config, measurement) catch |err| {
        std.debug.print("xsprof-workload: output failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

const testing = std.testing;

test "histogram percentiles are ordered and bounded" {
    const hist = [_]u64{ 10, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const p50 = percentile(&hist, 9, 500);
    const p99 = percentile(&hist, 9, 990);
    try testing.expectEqual(@as(u64, 0), p50);
    try testing.expectEqual(@as(u64, 0), p99);
    var tail = std.mem.zeroes([16]u64);
    tail[10] = 1;
    try testing.expectEqual(@as(u64, 10), percentile(&tail, 10, 500));
    try testing.expectEqual(@as(u64, 10), percentile(&tail, 10, 999));
}

test "a one-second measurement produces canonical bounded JSON" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/workload.json", .{buffer[0..len]});
    defer testing.allocator.free(path);

    const config = Config{ .threads = 1, .period_us = 1000, .seconds = 1, .warmup_seconds = 0, .load_threads = 0 };
    const measurement = try measure(testing.io, testing.allocator, config);
    defer testing.allocator.free(measurement.results);
    defer testing.allocator.free(measurement.outliers);
    try testing.expect(measurement.aggregate.samples > 0);
    try testing.expect(measurement.aggregate.missed <= measurement.aggregate.samples);
    try testing.expect(measurement.aggregate.p50_us <= measurement.aggregate.p99_us);
    try testing.expect(measurement.aggregate.p99_us <= measurement.aggregate.p999_us);
    try testing.expect(measurement.aggregate.p999_us <= measurement.aggregate.max_us);
    try testing.expectEqual(@as(u64, 1_000_000), measurement.aggregate.elapsed_us);

    try writeOutput(testing.io, path, config, measurement);
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings(schema_version, root.get("schema").?.string);
    try testing.expectEqual(false, root.get("host_mutation").?.bool);
    try testing.expectEqual(@as(i64, 1), root.get("config").?.object.get("threads").?.integer);
    try testing.expect(root.get("aggregate").?.object.get("samples").?.integer > 0);
    try testing.expect(root.get("outliers").?.array.items.len <= max_outliers);
    try testing.expectEqual(@as(i64, max_outliers), root.get("outlier_config").?.object.get("k").?.integer);
    const steal = root.get("steal").?.object;
    try testing.expect(steal.get("delta_jiffies") != null);
}

test "the outlier ring keeps the worst samples and evicts deterministically" {
    var ring = std.mem.zeroes([5]OutlierSample);
    var state = ThreadState{
        .config = .{ .threads = 1, .period_us = 1000, .seconds = 1, .warmup_seconds = 0, .load_threads = 0 },
        .cpu = 0,
        .id = 7,
        .hist = undefined,
        .outliers = &ring,
    };
    for ([_]u64{ 5, 1, 9, 3, 7 }) |late| recordOutlier(&state, late, late * 2, late);
    try testing.expectEqual(@as(u32, 5), state.outlier_count);
    try testing.expectEqual(@as(u64, 0), state.outlier_evicted);
    // Filling 5 slots with 5,1,9,3,7 keeps all five; the minimum is 1.
    try testing.expectEqual(@as(u64, 1), ring[state.outlier_min].late_us);

    // A 4 beats the minimum 1; a 2 does not.
    recordOutlier(&state, 4, 8, 4);
    try testing.expectEqual(@as(u64, 1), state.outlier_evicted);
    try testing.expectEqual(@as(u64, 3), ring[state.outlier_min].late_us);
    recordOutlier(&state, 2, 4, 2);
    try testing.expectEqual(@as(u64, 1), state.outlier_evicted);

    var keep: [5]u64 = undefined;
    for (ring, 0..) |entry, index| keep[index] = entry.late_us;
    std.mem.sort(u64, &keep, {}, std.sort.asc(u64));
    try testing.expectEqualSlices(u64, &.{ 3, 4, 5, 7, 9 }, &keep);
}

test "worst-first then deadline-ascending selection is deterministic" {
    const samples = [_]OutlierSample{
        .{ .thread_id = 0, .tid = 500, .cpu = 0, .deadline_ns = 100, .observed_ns = 300, .late_us = 30 },
        .{ .thread_id = 1, .tid = 501, .cpu = 1, .deadline_ns = 200, .observed_ns = 900, .late_us = 70 },
        .{ .thread_id = 2, .tid = 502, .cpu = 0, .deadline_ns = 300, .observed_ns = 450, .late_us = 45 },
    };
    var copy = samples;
    std.mem.sort(OutlierSample, &copy, {}, outlierWorstFirst);
    try testing.expectEqual(@as(u32, 1), copy[0].thread_id);
    std.mem.sort(OutlierSample, copy[0..2], {}, outlierAscending);
    try testing.expect(copy[0].deadline_ns <= copy[1].deadline_ns);
}
