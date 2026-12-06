//! Correlate the workload's worst wakeups with the guest scheduler capture.
//!
//! The workload runner records the `max_outliers` worst wake-to-run latencies
//! (`xsprof/workload/v2`). The guest capture agent records `sched_switch` and
//! `sched_wakeup` events for the same window (`xsprof/event/v1`). This module
//! joins the two by guest monotonic time and task identity and labels each
//! retained outlier with the strongest cause the evidence actually supports.
//!
//! Attribution never invents a cause. A sample with no matching event keeps
//! `no_capture`; a sample whose events are present but ambiguous is reported as
//! such rather than guessed. The output is evidence: the A/B decision is still
//! made from aggregate percentiles in `decision.zig`.
//!
//! The capture window is streamed, never loaded whole: `window.ndjson` is
//! bounded at 1 GiB and the reader keeps only the events near a retained
//! outlier, so memory stays proportional to the outlier count.

const std = @import("std");
const event = @import("../core/event.zig");
const json = @import("../core/json.zig");

pub const schema_version = "xsprof/ab-attribution/v1";

/// Half-width of the window searched for a wakeup or a preempting switch
/// around a retained outlier's deadline.
pub const match_window_ns: u64 = 50_000;
/// Hard cap on capture events examined in one run. A longer window is reported
/// as truncated instead of silently analysed half-way.
pub const max_events: u64 = 5_000_000;
pub const max_line_bytes: usize = 64 * 1024;
const read_chunk_bytes = 256 * 1024;

pub const Class = enum {
    /// A `sched_wakeup` and the following dispatch were both observed: the
    /// latency is the scheduler's dispatch cost.
    dispatched,
    /// The task was woken but no dispatch was seen inside the dispatch window:
    /// it waited on a runqueue.
    runqueue_wait,
    /// The task was switched out near the deadline without a matching wakeup in
    /// the window: it was preempted while already runnable.
    preempted,
    /// The wakeup and the dispatch landed on different CPUs.
    migrated,
    /// No scheduler event matched the sample.
    no_capture,

    pub fn name(self: Class) []const u8 {
        return @tagName(self);
    }
};

pub const Coverage = enum {
    ok,
    /// Fewer events than a correlation attempt needs.
    insufficient,
    /// The capture window exceeded `max_events`.
    truncated,

    pub fn name(self: Coverage) []const u8 {
        return @tagName(self);
    }
};

pub const Outlier = struct {
    thread_id: u32,
    /// Kernel thread id. Recorded for the evidence, but never used to join:
    /// tracepoints report pids in the initial namespace while a guest may see
    /// its own, so the workload's tid need not equal the captured pid.
    tid: u32,
    cpu: u32,
    deadline_ns: u64,
    /// When the thread actually ran. The correlation window spans the deadline
    /// (when it should have run) to this instant plus a small slack, because a
    /// late wakeup happens *after* its deadline by exactly the latency we kept.
    observed_ns: u64,
    late_us: u64,
};

/// The task name `xsprof-workload` gives every measured slot. Task names are
/// not namespaced, so this is the identity both sides always agree on.
pub fn threadName(slot: u32, buffer: *[16]u8) []const u8 {
    const text = std.fmt.bufPrint(buffer, "xsprof-w{d}", .{slot}) catch return "xsprof";
    return text;
}

pub const Match = struct {
    thread_id: u32,
    tid: u32,
    deadline_ns: u64,
    late_us: u64,
    class: Class,
    matched_wakeup_ts_ns: ?u64,
    matched_switch_ts_ns: ?u64,
    /// The task that took the CPU from this one, when the sample was
    /// classified `preempted`. Kernel task names are bounded to 15 bytes and
    /// are not namespaced, so this is directly comparable across the guest.
    preemptor: ?[]const u8,
    /// Measured runqueue wait in nanoseconds from `sched_stat_wait`. `null`
    /// when the scenario did not capture that tracepoint — in which case a
    /// wait is only inferred from a missing dispatch, never invented.
    wait_ns: ?u64,
};

pub const Result = struct {
    coverage: Coverage,
    events: u64,
    lost: u64,
    matches: []const Match,
};

pub const Error = error{
    InvalidWindow,
    OutOfMemory,
    LineTooLong,
};

const Acc = struct {
    wake_ts: ?u64 = null,
    wake_cpu: ?i32 = null,
    switch_prev_ts: ?u64 = null,
    switch_next_ts: ?u64 = null,
    switch_next_cpu: ?i32 = null,
    /// Who displaced this task, recorded from the switch that took the CPU
    /// away from it.
    preemptor: ?[]const u8 = null,
    /// Measured runnable-wait time from `sched_stat_wait`.
    wait_ns: ?u64 = null,
    saw_any: bool = false,
};

/// Index of the first outlier whose deadline is at or after `target`.
fn firstAtOrAfter(deadlines: []const u64, target: u64) usize {
    var low: usize = 0;
    var high: usize = deadlines.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (deadlines[middle] < target) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return low;
}

const Counter = struct {
    events: u64 = 0,
    lost: u64 = 0,
    overflow: bool = false,
    /// Longest deadline-to-observed span among the retained samples, so the
    /// binary search starts far enough back for the worst case.
    max_span_ns: u64 = 0,
};

/// Fold one NDJSON line into the per-outlier accumulators.
fn observe(
    line: []const u8,
    scratch: std.mem.Allocator,
    durable: std.mem.Allocator,
    deadlines: []const u64,
    outliers: []const Outlier,
    accs: []Acc,
    counter: *Counter,
    period_ns: u64,
) Error!void {
    if (line.len == 0) return;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, line, .{}) catch return error.InvalidWindow;
    if (std.meta.activeTag(parsed) != .object) return error.InvalidWindow;
    const entry = event.fromValue(scratch, parsed) catch return error.InvalidWindow;
    counter.events += 1;
    if (entry.kind == .marker) counter.lost += event.lossMagnitude(entry.detail);
    if (counter.events > max_events) {
        counter.overflow = true;
        return;
    }

    const ts = entry.ts_ns;
    const dispatch_slack = period_ns / 4;
    var wait_candidates: usize = 0;
    var wait_index: usize = 0;
    var wait_value: u64 = 0;
    // Any retained sample whose window can still contain this event starts no
    // earlier than `ts - reach_back`, where reach_back covers the worst latency
    // in this run plus the dispatch slack.
    const reach_back = counter.max_span_ns + dispatch_slack;
    var index = firstAtOrAfter(deadlines, ts -| reach_back);
    while (index < deadlines.len) : (index += 1) {
        const sample = outliers[index];
        // The deadline is the earliest instant this sample can produce events;
        // anything before it belongs to an earlier period.
        if (sample.deadline_ns > ts) break;
        const window_end = sample.observed_ns + dispatch_slack;
        if (ts > window_end) continue;
        var name_bytes: [16]u8 = undefined;
        const name = threadName(sample.thread_id, &name_bytes);
        const acc = &accs[index];
        switch (entry.kind) {
            .sched_wakeup => {
                if (!std.mem.eql(u8, entry.comm, name)) continue;
                const near = ts + match_window_ns >= sample.deadline_ns;
                if (!near) continue;
                if (acc.wake_ts == null or ts < acc.wake_ts.?) {
                    acc.wake_ts = ts;
                    acc.wake_cpu = entry.cpu;
                    acc.saw_any = true;
                }
            },
            .sched_stat_wait => {
                // This kernel's sched_stat_wait carries no task name, so the
                // only honest join is time: attribute the measurement when
                // exactly one retained sample's window contains it. With
                // several candidates the source is ambiguous and we leave it
                // unattributed rather than pick one.
                if (ts + match_window_ns < sample.deadline_ns) continue;
                if (ts > window_end + match_window_ns) continue;
                wait_candidates += 1;
                wait_index = index;
                wait_value = entry.b;
            },
            .sched_switch => {
                // `comm` names the task that starts running; `detail` names the
                // task that left the CPU (see `src/capture/live.zig`).
                if (std.mem.eql(u8, entry.detail, name)) {
                    if (acc.switch_prev_ts == null or ts < acc.switch_prev_ts.?) {
                        acc.switch_prev_ts = ts;
                        acc.saw_any = true;
                    }
                    // `comm` here is the task that ran next: the preemptor.
                    if (acc.preemptor == null and entry.comm.len != 0 and
                        !std.mem.eql(u8, entry.comm, name))
                    {
                        acc.preemptor = durable.dupe(u8, entry.comm) catch null;
                    }
                }
                if (std.mem.eql(u8, entry.comm, name) and ts + match_window_ns >= sample.observed_ns) {
                    if (acc.switch_next_ts == null or ts < acc.switch_next_ts.?) {
                        acc.switch_next_ts = ts;
                        acc.switch_next_cpu = entry.cpu;
                        acc.saw_any = true;
                    }
                }
            },
            else => {},
        }
    }
    if (wait_candidates == 1) {
        const acc = &accs[wait_index];
        if (acc.wait_ns == null or wait_value > acc.wait_ns.?) acc.wait_ns = wait_value;
    }
}

fn classify(acc: Acc) Class {
    const wake = acc.wake_ts;
    const next = acc.switch_next_ts;
    if (wake != null and next != null) {
        if (acc.wake_cpu != null and acc.switch_next_cpu != null and acc.wake_cpu.? != acc.switch_next_cpu.?) {
            return .migrated;
        }
        return .dispatched;
    }
    if (wake != null) return .runqueue_wait;
    if (acc.switch_prev_ts != null) return .preempted;
    return .no_capture;
}

/// Stream `path` (an `xsprof/event/v1` NDJSON window) and attribute each
/// outlier. `outliers` must be sorted by ascending `deadline_ns`, which is the
/// order the workload document uses.
pub fn analyze(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    outliers: []const Outlier,
    period_us: u32,
) !Result {
    if (outliers.len == 0) {
        return .{ .coverage = .insufficient, .events = 0, .lost = 0, .matches = &.{} };
    }
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    const deadlines = try allocator.alloc(u64, outliers.len);
    defer allocator.free(deadlines);
    for (outliers, 0..) |sample, index| deadlines[index] = sample.deadline_ns;

    const accs = try allocator.alloc(Acc, outliers.len);
    defer allocator.free(accs);
    @memset(accs, .{});

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var counter: Counter = .{};
    for (outliers) |sample| {
        if (sample.observed_ns > sample.deadline_ns) {
            const span = sample.observed_ns - sample.deadline_ns;
            if (span > counter.max_span_ns) counter.max_span_ns = span;
        }
    }
    var file_buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &file_buffer);
    var chunk: [read_chunk_bytes]u8 = undefined;
    var pending = std.ArrayList(u8).empty;
    defer pending.deinit(allocator);
    const period_ns = @as(u64, period_us) * std.time.ns_per_us;

    while (true) {
        const count = try reader.interface.readSliceShort(&chunk);
        if (count == 0) break;
        var start: usize = 0;
        while (start < count) {
            const newline = std.mem.indexOfScalarPos(u8, chunk[0..count], start, '\n');
            const end = newline orelse count;
            if (end > start) {
                if (pending.items.len + (end - start) > max_line_bytes) return error.LineTooLong;
                try pending.appendSlice(allocator, chunk[start..end]);
            }
            if (newline == null) break;
            _ = scratch.reset(.retain_capacity);
            try observe(pending.items, scratch.allocator(), allocator, deadlines, outliers, accs, &counter, period_ns);
            if (counter.overflow) return .{
                .coverage = .truncated,
                .events = counter.events,
                .lost = counter.lost,
                .matches = try allocator.alloc(Match, 0),
            };
            pending.clearRetainingCapacity();
            start = end + 1;
        }
    }
    if (pending.items.len != 0) {
        _ = scratch.reset(.retain_capacity);
        try observe(pending.items, scratch.allocator(), allocator, deadlines, outliers, accs, &counter, period_ns);
    }

    const matches = try allocator.alloc(Match, outliers.len);
    const dispatch_slack = period_ns / 4;
    for (outliers, 0..) |sample, index| {
        const acc = accs[index];
        var class = classify(acc);
        // A measured wait that spans longer than a dispatch could hide is a
        // runqueue wait even if a later dispatch was captured.
        if (class == .dispatched) {
            if (acc.wait_ns) |waited| {
                if (waited > dispatch_slack) class = .runqueue_wait;
            }
        }
        matches[index] = .{
            .thread_id = sample.thread_id,
            .tid = sample.tid,
            .deadline_ns = sample.deadline_ns,
            .late_us = sample.late_us,
            .class = class,
            .matched_wakeup_ts_ns = acc.wake_ts,
            .matched_switch_ts_ns = acc.switch_next_ts orelse acc.switch_prev_ts,
            .preemptor = if (class == .preempted) acc.preemptor else null,
            .wait_ns = acc.wait_ns,
        };
    }
    const coverage: Coverage = if (counter.events < 10) .insufficient else .ok;
    return .{ .coverage = coverage, .events = counter.events, .lost = counter.lost, .matches = matches };
}

fn classValue(class: Class) json.Value {
    return .{ .string = class.name() };
}

fn optText(value: ?[]const u8) json.Value {
    return if (value) |text| .{ .string = text } else .nul;
}

fn optUint(value: ?u64) json.Value {
    return if (value) |number| .{ .unsigned = number } else .nul;
}

/// Canonical `xsprof/ab-attribution/v1` document.
pub fn write(w: *std.Io.Writer, result: Result) !void {
    var sample_values = try std.heap.smp_allocator.alloc(json.Value, result.matches.len);
    defer std.heap.smp_allocator.free(sample_values);
    var sample_entries = try std.heap.smp_allocator.alloc([9]json.Entry, result.matches.len);
    defer std.heap.smp_allocator.free(sample_entries);
    for (result.matches, 0..) |match_, index| {
        sample_entries[index] = .{
            .{ .key = "class", .value = classValue(match_.class) },
            .{ .key = "deadline_ns", .value = .{ .unsigned = match_.deadline_ns } },
            .{ .key = "late_us", .value = .{ .unsigned = match_.late_us } },
            .{ .key = "matched_switch_ts_ns", .value = optUint(match_.matched_switch_ts_ns) },
            .{ .key = "matched_wakeup_ts_ns", .value = optUint(match_.matched_wakeup_ts_ns) },
            .{ .key = "preemptor", .value = optText(match_.preemptor) },
            .{ .key = "thread_id", .value = .{ .unsigned = match_.thread_id } },
            .{ .key = "tid", .value = .{ .unsigned = match_.tid } },
            .{ .key = "wait_ns", .value = optUint(match_.wait_ns) },
        };
        sample_values[index] = .{ .object = &sample_entries[index] };
    }
    try json.write(w, .{ .object = &.{
        .{ .key = "coverage", .value = .{ .string = result.coverage.name() } },
        .{ .key = "events", .value = .{ .unsigned = result.events } },
        .{ .key = "lost", .value = .{ .unsigned = result.lost } },
        .{ .key = "samples", .value = .{ .array = sample_values } },
        .{ .key = "schema", .value = .{ .string = schema_version } },
    } });
    try w.writeByte('\n');
}

const testing = std.testing;

/// The tests use tid == thread_id + 100 so a mismatch against the index shows.
fn outlier(thread_id: u32, cpu: u32, deadline_ns: u64, late_us: u64) Outlier {
    return .{
        .thread_id = thread_id,
        .tid = thread_id + 100,
        .cpu = cpu,
        .deadline_ns = deadline_ns,
        .observed_ns = deadline_ns + @as(u64, late_us) * std.time.ns_per_us,
        .late_us = late_us,
    };
}

fn analyzeText(
    allocator: std.mem.Allocator,
    text: []const u8,
    outliers: []const Outlier,
    period_us: u32,
) !Result {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const path = try std.fmt.allocPrint(allocator, "{s}/window.ndjson", .{buffer[0..len]});
    const file = try std.Io.Dir.createFileAbsolute(testing.io, path, .{ .truncate = true });
    try file.writeStreamingAll(testing.io, text);
    file.close(testing.io);
    return analyze(testing.io, allocator, path, outliers, period_us);
}

test "a wakeup plus a dispatch on one cpu is dispatched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"event":"sched_wakeup","host_mutation":false,"pid":9,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000000}
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"detail":"other","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1040000}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 40)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Coverage.insufficient, result.coverage);
    try testing.expectEqual(Class.dispatched, result.matches[0].class);
    try testing.expectEqual(@as(?u64, 1_040_000), result.matches[0].matched_switch_ts_ns);
}

test "a wakeup without a dispatch is a runqueue wait" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"event":"sched_wakeup","host_mutation":false,"pid":9,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000000}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 900)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.runqueue_wait, result.matches[0].class);
}

test "a switch-out without a wakeup is preemption" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":7,"b":103,"c":0,"comm":"other","cpu":0,"detail":"xsprof-w3","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000010}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 10)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.preempted, result.matches[0].class);
    try testing.expectEqual(@as(?u64, 1_000_010), result.matches[0].matched_switch_ts_ns);
}

test "a wakeup and dispatch on different cpus is a migration" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"event":"sched_wakeup","host_mutation":false,"pid":9,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000000}
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":2,"detail":"other","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1060000}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 60)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.migrated, result.matches[0].class);
}

test "another task's events do not attribute, even with a colliding pid" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Same pid/tid fields as the matching case above, different task name: the
    // join is by name, so this must not attribute.
    const text =
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w4","cpu":0,"event":"sched_wakeup","host_mutation":false,"pid":9,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000000}
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w4","cpu":0,"detail":"other","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1040000}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 40)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.no_capture, result.matches[0].class);
}

test "a loss marker and a malformed line are both handled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":0,"b":0,"c":0,"cpu":-1,"detail":"dropped=7","event":"marker","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 40)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(@as(u64, 7), result.lost);
    try testing.expectEqual(Class.no_capture, result.matches[0].class);

    try testing.expectError(error.InvalidWindow, analyzeText(allocator, "{\"nope\":1}\n", &samples, 1000));
}

test "attribution document is canonical" {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try write(&writer, .{
        .coverage = .ok,
        .events = 12,
        .lost = 0,
        .matches = &.{.{
            .thread_id = 1,
            .tid = 101,
            .deadline_ns = 5,
            .late_us = 40,
            .class = .dispatched,
            .matched_wakeup_ts_ns = 5,
            .matched_switch_ts_ns = 9,
            .preemptor = null,
            .wait_ns = null,
        }},
    });
    try testing.expectEqualStrings(
        "{\"coverage\":\"ok\",\"events\":12,\"lost\":0,\"samples\":[{\"class\":\"dispatched\",\"deadline_ns\":5," ++
            "\"late_us\":40,\"matched_switch_ts_ns\":9,\"matched_wakeup_ts_ns\":5,\"preemptor\":null," ++
            "\"thread_id\":1,\"tid\":101,\"wait_ns\":null}]," ++
            "\"schema\":\"xsprof/ab-attribution/v1\"}\n",
        writer.buffered(),
    );
}

test "a preemption names the task that took the cpu" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":7,"b":103,"c":0,"comm":"kworker/0:2","cpu":0,"detail":"xsprof-w3","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000010}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 10)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.preempted, result.matches[0].class);
    try testing.expectEqualStrings("kworker/0:2", result.matches[0].preemptor.?);
}

test "a dispatched sample names no preemptor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"event":"sched_wakeup","host_mutation":false,"pid":9,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000000}
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"detail":"other","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1040000}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 40)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.dispatched, result.matches[0].class);
    try testing.expectEqual(@as(?[]const u8, null), result.matches[0].preemptor);
}

test "a measured wait turns a dispatch into a runqueue wait" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Woken and dispatched within the window, but the kernel measured a 900 us
    // runnable wait: the dispatch we see is late, not prompt.
    const text =
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"event":"sched_wakeup","host_mutation":false,"pid":9,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000000}
        \\{"a":103,"b":900000,"c":0,"comm":"xsprof-w3","cpu":0,"event":"sched_stat_wait","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000100}
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"detail":"other","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1900000}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 900)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.runqueue_wait, result.matches[0].class);
    try testing.expectEqual(@as(?u64, 900_000), result.matches[0].wait_ns);
}

test "without the wait tracepoint no wait is invented" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text =
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"event":"sched_wakeup","host_mutation":false,"pid":9,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1000000}
        \\{"a":103,"b":0,"c":0,"comm":"xsprof-w3","cpu":0,"detail":"other","event":"sched_switch","host_mutation":false,"pid":-1,"schema":"xsprof/event/v1","tid":-1,"ts_ns":1040000}
        \\
    ;
    const samples = [_]Outlier{outlier(3, 0, 1_000_000, 40)};
    const result = try analyzeText(allocator, text, &samples, 1000);
    try testing.expectEqual(Class.dispatched, result.matches[0].class);
    try testing.expectEqual(@as(?u64, null), result.matches[0].wait_ns);
}
