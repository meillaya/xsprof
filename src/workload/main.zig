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
const linux = std.os.linux;

pub const schema_version = "xsprof/workload/v1";
pub const hist_us = 4096;
pub const max_threads: u32 = 64;
pub const min_period_us: u32 = 100;
pub const max_period_us: u32 = 1_000_000;
pub const max_seconds: u32 = 600;
pub const max_warmup_seconds: u32 = 600;
pub const max_load_threads: u32 = 64;

pub const Config = struct {
    threads: u32,
    period_us: u32,
    seconds: u32,
    warmup_seconds: u32,
    load_threads: u32,
};

pub const ThreadResult = struct {
    id: u32,
    cpu: u32,
    samples: u64,
    missed: u64,
    max_us: u64,
};

fn usage(w: *std.Io.Writer) void {
    w.writeAll(
        \\usage: xsprof-workload --threads N --period-us U --seconds S
        \\       [--warmup-seconds W] [--load-threads L] --output PATH
        \\Measure periodic wake-to-run latency inside the lab VM.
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
    if (deadline_ns < std.time.ns_per_s) return;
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
    hist: []u64,
    samples: u64 = 0,
    missed: u64 = 0,
    max_us: u64 = 0,
};

fn recordSample(state: *ThreadState, late_us: u64) void {
    state.samples += 1;
    if (late_us > state.max_us) state.max_us = late_us;
    if (late_us < hist_us - 1) {
        state.hist[late_us] += 1;
    } else {
        state.hist[hist_us - 1] += 1;
    }
    if (late_us > state.config.period_us) state.missed += 1;
}

fn periodicWorker(state: *ThreadState) void {
    pinToCpu(state.cpu);
    const start = nowNs() catch return;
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
        recordSample(state, (now - deadline) / std.time.ns_per_us);
    }
}

fn loadWorker(stop: *std.atomic.Value(bool), cpu: u32) void {
    pinToCpu(cpu);
    while (!stop.load(.acquire)) {
        std.atomic.spinLoopHint();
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
};

/// Run one measurement. The caller owns `results` (allocator lifetime).
pub fn measure(allocator: std.mem.Allocator, config: Config) !Measurement {
    if (config.threads == 0 or config.threads > max_threads) return error.InvalidConfig;
    if (config.period_us < min_period_us or config.period_us > max_period_us) return error.InvalidConfig;
    if (config.seconds == 0 or config.seconds > max_seconds) return error.InvalidConfig;
    if (config.warmup_seconds > max_warmup_seconds or config.warmup_seconds >= config.seconds) return error.InvalidConfig;
    if (config.load_threads > max_load_threads) return error.InvalidConfig;

    const cpu_count: u32 = @intCast(@max(1, std.Thread.getCpuCount() catch 1));
    const states = try allocator.alloc(ThreadState, config.threads);
    defer allocator.free(states);
    var hists = try allocator.alloc(u64, config.threads * hist_us);
    defer allocator.free(hists);
    @memset(hists, 0);
    for (states, 0..) |*state, index| {
        state.* = .{
            .config = config,
            .cpu = @intCast(index % cpu_count),
            .id = @intCast(index),
            .hist = hists[index * hist_us ..][0..hist_us],
        };
    }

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

    for (periodic) |thread| thread.join();
    stop.store(true, .release);
    for (load) |thread| thread.join();

    const results = try allocator.alloc(ThreadResult, config.threads);
    const combined = try allocator.alloc(u64, hist_us);
    defer allocator.free(combined);
    @memset(combined, 0);
    var total: Aggregate = .{ .samples = 0, .missed = 0, .max_us = 0, .p50_us = 0, .p99_us = 0, .p999_us = 0, .elapsed_us = @as(u64, config.seconds) * std.time.us_per_s };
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
        for (combined, state.hist) |*to, count| to.* += count;
    }
    total.p50_us = percentile(combined, total.max_us, 500);
    total.p99_us = percentile(combined, total.max_us, 990);
    total.p999_us = percentile(combined, total.max_us, 999);
    return .{ .results = results, .aggregate = total };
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
        .{ .key = "load_threads", .value = .{ .unsigned = config.load_threads } },
        .{ .key = "period_us", .value = .{ .unsigned = config.period_us } },
        .{ .key = "seconds", .value = .{ .unsigned = config.seconds } },
        .{ .key = "threads", .value = .{ .unsigned = config.threads } },
        .{ .key = "warmup_seconds", .value = .{ .unsigned = config.warmup_seconds } },
    };
    try json.write(w, .{ .object = &.{
        .{ .key = "aggregate", .value = .{ .object = &aggregate } },
        .{ .key = "config", .value = .{ .object = &config_entries } },
        .{ .key = "host_mutation", .value = .{ .boolean = false } },
        .{ .key = "schema", .value = .{ .string = schema_version } },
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
    };
    const path = output orelse fail("--output is required");
    const measurement = measure(init.gpa, config) catch |err| {
        std.debug.print("xsprof-workload: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer init.gpa.free(measurement.results);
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
    const measurement = try measure(testing.allocator, config);
    defer testing.allocator.free(measurement.results);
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
}
