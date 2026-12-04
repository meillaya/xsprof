//! `xsprof/ab-scenario/v1`: the bounded two-arm A/B scenario.
//!
//! Parsing happens once at the boundary. Sizes, field names, the sysctl
//! allowlist, capture tracepoints, and the decision thresholds are checked
//! here; unknown fields fail closed. The canonical writer emits the same
//! document byte-stably (keys ascending, compact separators), so
//! `lab/scenario.json` is reproducible from the input.

const std = @import("std");
const json = @import("../core/json.zig");

const Writer = std.Io.Writer;

pub const schema_version = "xsprof/ab-scenario/v1";
pub const max_scenario_bytes = 64 * 1024;
pub const max_depth = 32;
pub const max_kernel_lib_len = 1024;
pub const max_runs: u32 = 20;
pub const max_cpus: u32 = 64;
pub const max_memory_mib: u32 = 131072;
pub const min_memory_mib: u32 = 128;
pub const max_image_len = 128;
pub const max_mutations = 8;
pub const max_mutation_id_len = 64;
pub const max_sysctl_key_len = 128;
pub const max_sysctl_value_len = 32;
pub const max_tracepoints = 3;
pub const max_tracepoint_len = 64;
pub const max_threads: u32 = 64;
pub const min_period_us: u32 = 100;
pub const max_period_us: u32 = 1_000_000;
pub const max_seconds: u32 = 600;
pub const max_warmup_seconds: u32 = 600;
pub const max_missed_deadline_max: u64 = 1_000_000_000;
pub const max_regression_pct: u32 = 1000;

pub const supported_tracepoints = [_][]const u8{
    "sched/sched_switch",
    "sched/sched_wakeup",
    "sched/sched_migrate_task",
};

pub const sysctl_prefixes = [_][]const u8{ "kernel.sched_", "vm." };

pub const Error = error{ InvalidJson, InvalidScenario, OutOfMemory };

pub const ArmKind = enum {
    baseline,
    candidate,

    pub fn name(self: ArmKind) []const u8 {
        return switch (self) {
            .baseline => "baseline",
            .candidate => "candidate",
        };
    }
};

pub const Mutation = struct {
    id: []const u8,
    key: []const u8,
    value: []const u8,
};

pub const Arm = struct {
    kernel_lib: []const u8,
    mutations: []const Mutation,
};

pub const Workload = struct {
    threads: u32,
    period_us: u32,
    seconds: u32,
    warmup_seconds: u32,
    load_threads: u32,
};

pub const Capture = struct {
    tracepoints: []const []const u8,
};

pub const Decide = struct {
    wakeup_p99_max_regression_pct: u32,
    missed_deadline_max: u64,
    throughput_min_ratio: ?f64,
};

pub const Scenario = struct {
    arena: std.heap.ArenaAllocator,
    runs: u32,
    image: []const u8,
    cpus: u32,
    memory_mib: u32,
    baseline: Arm,
    candidate: Arm,
    workload: Workload,
    capture: ?Capture,
    decide: Decide,

    pub fn deinit(self: *Scenario) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn arm(self: *const Scenario, kind: ArmKind) Arm {
        return switch (kind) {
            .baseline => self.baseline,
            .candidate => self.candidate,
        };
    }
};

/// One-line rejection reason (first failure wins).
pub const Diag = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.len];
    }
};

fn fail(diag: *Diag, comptime fmt: []const u8, args: anytype) Error {
    var w = std.Io.Writer.fixed(&diag.buffer);
    w.print(fmt, args) catch {
        diag.len = diag.buffer.len;
        return error.InvalidScenario;
    };
    diag.len = w.buffered().len;
    return error.InvalidScenario;
}

fn field(value: std.json.Value, name: []const u8, diag: *Diag) Error!std.json.Value {
    return switch (value) {
        .object => |object| object.get(name) orelse fail(diag, "missing required field \"{s}\"", .{name}),
        else => fail(diag, "expected an object", .{}),
    };
}

fn expectObject(value: std.json.Value, what: []const u8, diag: *Diag) Error!std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => fail(diag, "{s} must be an object", .{what}),
    };
}

fn checkFields(object: std.json.ObjectMap, allowed: []const []const u8, what: []const u8, diag: *Diag) Error!void {
    var it = object.iterator();
    while (it.next()) |entry| {
        var known = false;
        for (allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) {
                known = true;
                break;
            }
        }
        if (!known) return fail(diag, "unknown field \"{s}\" in {s}", .{ entry.key_ptr.*, what });
    }
}

fn stringOf(value: std.json.Value, what: []const u8, diag: *Diag) Error![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => fail(diag, "{s} must be a string", .{what}),
    };
}

fn intOf(value: std.json.Value, what: []const u8, diag: *Diag) Error!i64 {
    return switch (value) {
        .integer => |number| number,
        else => fail(diag, "{s} must be an integer", .{what}),
    };
}

fn ratioOf(value: std.json.Value, what: []const u8, diag: *Diag) Error!f64 {
    const number: f64 = switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => return fail(diag, "{s} must be a number", .{what}),
    };
    if (!std.math.isFinite(number) or number < 0.0 or number > 1.0) {
        return fail(diag, "{s} must be within 0..1", .{what});
    }
    return number;
}

fn isIdentifier(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

fn isSysctlKey(text: []const u8) bool {
    var allowed_prefix = false;
    for (sysctl_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix) and text.len > prefix.len) {
            allowed_prefix = true;
            break;
        }
    }
    if (!allowed_prefix) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_') return false;
    }
    return true;
}

fn isSysctlValue(text: []const u8) bool {
    if (text.len == 0 or text.len > max_sysctl_value_len) return false;
    var at: usize = 0;
    if (text[0] == '-') at = 1;
    if (at == text.len) return false;
    while (at < text.len) : (at += 1) {
        if (!std.ascii.isDigit(text[at])) return false;
    }
    return true;
}

fn isSupportedTracepoint(text: []const u8) bool {
    for (supported_tracepoints) |candidate| {
        if (std.mem.eql(u8, text, candidate)) return true;
    }
    return false;
}

fn stringArray(allocator: std.mem.Allocator, value: std.json.Value, what: []const u8, max_items: usize, max_len: usize, diag: *Diag) Error![]const []const u8 {
    const array = switch (value) {
        .array => |items| items,
        else => return fail(diag, "{s} must be an array", .{what}),
    };
    if (array.items.len == 0 or array.items.len > max_items) {
        return fail(diag, "{s} has {d} entries (1..{d})", .{ what, array.items.len, max_items });
    }
    var out = std.ArrayList([]const u8).empty;
    for (array.items, 0..) |item, index| {
        const text = try stringOf(item, what, diag);
        if (text.len == 0 or text.len > max_len) {
            return fail(diag, "{s}[{d}] length {d} is outside 1..{d}", .{ what, index, text.len, max_len });
        }
        try out.append(allocator, text);
    }
    return out.toOwnedSlice(allocator);
}

fn parseArm(allocator: std.mem.Allocator, value: std.json.Value, what: []const u8, diag: *Diag) Error!Arm {
    const object = try expectObject(value, what, diag);
    try checkFields(object, &.{ "kernel_lib", "mutations" }, what, diag);
    const kernel_lib = try stringOf(try field(value, "kernel_lib", diag), what, diag);
    if (kernel_lib.len == 0 or kernel_lib.len > max_kernel_lib_len) {
        return fail(diag, "{s}.kernel_lib length {d} is outside 1..{d}", .{ what, kernel_lib.len, max_kernel_lib_len });
    }
    if (std.mem.indexOfScalar(u8, kernel_lib, 0) != null) {
        return fail(diag, "{s}.kernel_lib contains a NUL byte", .{what});
    }

    var mutations: []const Mutation = &.{};
    if (object.get("mutations")) |mutations_value| {
        const array = switch (mutations_value) {
            .array => |items| items,
            else => return fail(diag, "{s}.mutations must be an array", .{what}),
        };
        if (array.items.len == 0 or array.items.len > max_mutations) {
            return fail(diag, "{s}.mutations has {d} entries (1..{d})", .{ what, array.items.len, max_mutations });
        }
        const parsed = try allocator.alloc(Mutation, array.items.len);
        for (array.items, 0..) |item, index| {
            const mutation = try expectObject(item, "mutation", diag);
            try checkFields(mutation, &.{ "id", "key", "kind", "value" }, "mutation", diag);
            const id = try stringOf(try field(item, "id", diag), "mutation.id", diag);
            if (!isIdentifier(id) or id.len > max_mutation_id_len) {
                return fail(diag, "{s}.mutations[{d}].id is not a 1..{d} identifier", .{ what, index, max_mutation_id_len });
            }
            for (parsed[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.id, id)) return fail(diag, "duplicate mutation id \"{s}\" in {s}", .{ id, what });
            }
            const kind = try stringOf(try field(item, "kind", diag), "mutation.kind", diag);
            if (!std.mem.eql(u8, kind, "sysctl")) {
                return fail(diag, "{s}.mutations[{d}].kind must be \"sysctl\" (v0.1 applies sysctls only)", .{ what, index });
            }
            const key = try stringOf(try field(item, "key", diag), "mutation.key", diag);
            if (key.len > max_sysctl_key_len or !isSysctlKey(key)) {
                return fail(diag, "{s}.mutations[{d}].key \"{s}\" is outside the allowlist (kernel.sched_* and vm.*)", .{ what, index, key });
            }
            for (parsed[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.key, key)) return fail(diag, "duplicate mutation key \"{s}\" in {s}", .{ key, what });
            }
            const mutation_value = try stringOf(try field(item, "value", diag), "mutation.value", diag);
            if (!isSysctlValue(mutation_value)) {
                return fail(diag, "{s}.mutations[{s}].value \"{s}\" is not a decimal sysctl value", .{ what, id, mutation_value });
            }
            parsed[index] = .{ .id = id, .key = key, .value = mutation_value };
        }
        mutations = parsed;
    }
    return .{ .kernel_lib = kernel_lib, .mutations = mutations };
}

/// Parse and validate one scenario document. On failure `diag` names the first
/// problem; nothing has been written or executed.
pub fn parse(allocator: std.mem.Allocator, text: []const u8, diag: *Diag) Error!Scenario {
    diag.len = 0;
    if (text.len == 0 or text.len > max_scenario_bytes) {
        return fail(diag, "scenario is {d} bytes (1..{d})", .{ text.len, max_scenario_bytes });
    }
    if (!json.depthOk(text, max_depth)) return fail(diag, "scenario nests deeper than {d}", .{max_depth});
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch {
        return fail(diag, "scenario is not valid JSON", .{});
    };
    const root = try expectObject(parsed, "scenario", diag);
    try checkFields(root, &.{ "baseline", "candidate", "capture", "decide", "runs", "schema", "vm", "workload" }, "scenario", diag);

    const schema = try stringOf(try field(parsed, "schema", diag), "schema", diag);
    if (!std.mem.eql(u8, schema, schema_version)) return fail(diag, "schema must be \"{s}\"", .{schema_version});

    const runs_i = try intOf(try field(parsed, "runs", diag), "runs", diag);
    if (runs_i < 1 or runs_i > max_runs) return fail(diag, "runs must be 1..{d}", .{max_runs});

    const vm = try expectObject(try field(parsed, "vm", diag), "vm", diag);
    try checkFields(vm, &.{ "cpus", "image", "memory_mib" }, "vm", diag);
    const image = try stringOf(try field(.{ .object = vm }, "image", diag), "vm.image", diag);
    if (image.len == 0 or image.len > max_image_len) return fail(diag, "vm.image length {d} is outside 1..{d}", .{ image.len, max_image_len });
    const cpus_i = try intOf(try field(.{ .object = vm }, "cpus", diag), "vm.cpus", diag);
    if (cpus_i < 1 or cpus_i > max_cpus) return fail(diag, "vm.cpus must be 1..{d}", .{max_cpus});
    const memory_i = try intOf(try field(.{ .object = vm }, "memory_mib", diag), "vm.memory_mib", diag);
    if (memory_i < min_memory_mib or memory_i > max_memory_mib) {
        return fail(diag, "vm.memory_mib must be {d}..{d}", .{ min_memory_mib, max_memory_mib });
    }

    const baseline = try parseArm(arena.allocator(), try field(parsed, "baseline", diag), "baseline", diag);
    const candidate = try parseArm(arena.allocator(), try field(parsed, "candidate", diag), "candidate", diag);

    const workload_object = try expectObject(try field(parsed, "workload", diag), "workload", diag);
    try checkFields(workload_object, &.{ "load_threads", "period_us", "seconds", "threads", "warmup_seconds" }, "workload", diag);
    const threads_i = try intOf(try field(.{ .object = workload_object }, "threads", diag), "workload.threads", diag);
    if (threads_i < 1 or threads_i > max_threads) return fail(diag, "workload.threads must be 1..{d}", .{max_threads});
    const period_i = try intOf(try field(.{ .object = workload_object }, "period_us", diag), "workload.period_us", diag);
    if (period_i < min_period_us or period_i > max_period_us) {
        return fail(diag, "workload.period_us must be {d}..{d}", .{ min_period_us, max_period_us });
    }
    const seconds_i = try intOf(try field(.{ .object = workload_object }, "seconds", diag), "workload.seconds", diag);
    if (seconds_i < 1 or seconds_i > max_seconds) return fail(diag, "workload.seconds must be 1..{d}", .{max_seconds});
    const warmup_i = try intOf(try field(.{ .object = workload_object }, "warmup_seconds", diag), "workload.warmup_seconds", diag);
    if (warmup_i < 0 or warmup_i > max_warmup_seconds) return fail(diag, "workload.warmup_seconds must be 0..{d}", .{max_warmup_seconds});
    if (warmup_i >= seconds_i) return fail(diag, "workload.warmup_seconds must be less than workload.seconds", .{});
    const load_i = if (workload_object.get("load_threads")) |value|
        try intOf(value, "workload.load_threads", diag)
    else
        0;
    if (load_i < 0 or load_i > max_threads) return fail(diag, "workload.load_threads must be 0..{d}", .{max_threads});

    var capture: ?Capture = null;
    if (root.get("capture")) |capture_value| {
        const capture_object = try expectObject(capture_value, "capture", diag);
        try checkFields(capture_object, &.{"tracepoints"}, "capture", diag);
        const tracepoints = try stringArray(
            arena.allocator(),
            try field(capture_value, "tracepoints", diag),
            "capture.tracepoints",
            max_tracepoints,
            max_tracepoint_len,
            diag,
        );
        var has_switch = false;
        for (tracepoints, 0..) |tracepoint, index| {
            if (!isSupportedTracepoint(tracepoint)) {
                return fail(diag, "capture.tracepoints[{d}] \"{s}\" is not a sched tracepoint", .{ index, tracepoint });
            }
            if (std.mem.eql(u8, tracepoint, "sched/sched_switch")) has_switch = true;
        }
        if (!has_switch) return fail(diag, "capture.tracepoints must include sched/sched_switch", .{});
        capture = .{ .tracepoints = tracepoints };
    }

    const decide_object = try expectObject(try field(parsed, "decide", diag), "decide", diag);
    try checkFields(decide_object, &.{ "missed_deadline_max", "throughput_min_ratio", "wakeup_p99_max_regression_pct" }, "decide", diag);
    const missed_i = try intOf(try field(.{ .object = decide_object }, "missed_deadline_max", diag), "decide.missed_deadline_max", diag);
    if (missed_i < 0 or @as(u64, @intCast(missed_i)) > max_missed_deadline_max) {
        return fail(diag, "decide.missed_deadline_max must be 0..{d}", .{max_missed_deadline_max});
    }
    const regression_i = try intOf(try field(.{ .object = decide_object }, "wakeup_p99_max_regression_pct", diag), "decide.wakeup_p99_max_regression_pct", diag);
    if (regression_i < 0 or regression_i > max_regression_pct) {
        return fail(diag, "decide.wakeup_p99_max_regression_pct must be 0..{d}", .{max_regression_pct});
    }
    const throughput = if (decide_object.get("throughput_min_ratio")) |value|
        try ratioOf(value, "decide.throughput_min_ratio", diag)
    else
        null;

    return .{
        .arena = arena,
        .runs = @intCast(runs_i),
        .image = image,
        .cpus = @intCast(cpus_i),
        .memory_mib = @intCast(memory_i),
        .baseline = baseline,
        .candidate = candidate,
        .workload = .{
            .threads = @intCast(threads_i),
            .period_us = @intCast(period_i),
            .seconds = @intCast(seconds_i),
            .warmup_seconds = @intCast(warmup_i),
            .load_threads = @intCast(load_i),
        },
        .capture = capture,
        .decide = .{
            .wakeup_p99_max_regression_pct = @intCast(regression_i),
            .missed_deadline_max = @intCast(missed_i),
            .throughput_min_ratio = throughput,
        },
    };
}

fn armValue(arm: Arm, mutations: []json.Value, entries: *[2]json.Entry) json.Value {
    var count: usize = 0;
    entries[count] = .{ .key = "kernel_lib", .value = .{ .string = arm.kernel_lib } };
    count += 1;
    if (arm.mutations.len != 0) {
        entries[count] = .{ .key = "mutations", .value = .{ .array = mutations[0..arm.mutations.len] } };
        count += 1;
    }
    return .{ .object = entries[0..count] };
}

/// Canonical bytes: keys strictly ascending, compact separators, trailing
/// newline. This is the byte form saved as `lab/scenario.json`.
pub fn writeCanonical(w: *Writer, scenario: Scenario) Writer.Error!void {
    var baseline_mutation_values: [max_mutations]json.Value = undefined;
    var baseline_mutation_entries: [max_mutations][4]json.Entry = undefined;
    for (scenario.baseline.mutations, 0..) |mutation, index| {
        baseline_mutation_entries[index] = .{
            .{ .key = "id", .value = .{ .string = mutation.id } },
            .{ .key = "key", .value = .{ .string = mutation.key } },
            .{ .key = "kind", .value = .{ .string = "sysctl" } },
            .{ .key = "value", .value = .{ .string = mutation.value } },
        };
        baseline_mutation_values[index] = .{ .object = &baseline_mutation_entries[index] };
    }
    var candidate_mutation_values: [max_mutations]json.Value = undefined;
    var candidate_mutation_entries: [max_mutations][4]json.Entry = undefined;
    for (scenario.candidate.mutations, 0..) |mutation, index| {
        candidate_mutation_entries[index] = .{
            .{ .key = "id", .value = .{ .string = mutation.id } },
            .{ .key = "key", .value = .{ .string = mutation.key } },
            .{ .key = "kind", .value = .{ .string = "sysctl" } },
            .{ .key = "value", .value = .{ .string = mutation.value } },
        };
        candidate_mutation_values[index] = .{ .object = &candidate_mutation_entries[index] };
    }
    var baseline_entries: [2]json.Entry = undefined;
    var candidate_entries: [2]json.Entry = undefined;
    var decide_entries: [3]json.Entry = undefined;
    var decide_count: usize = 0;
    decide_entries[decide_count] = .{ .key = "missed_deadline_max", .value = .{ .unsigned = scenario.decide.missed_deadline_max } };
    decide_count += 1;
    if (scenario.decide.throughput_min_ratio) |ratio| {
        decide_entries[decide_count] = .{ .key = "throughput_min_ratio", .value = .{ .float = ratio } };
        decide_count += 1;
    }
    decide_entries[decide_count] = .{ .key = "wakeup_p99_max_regression_pct", .value = .{ .unsigned = scenario.decide.wakeup_p99_max_regression_pct } };
    decide_count += 1;
    var workload_entries = [_]json.Entry{
        .{ .key = "load_threads", .value = .{ .unsigned = scenario.workload.load_threads } },
        .{ .key = "period_us", .value = .{ .unsigned = scenario.workload.period_us } },
        .{ .key = "seconds", .value = .{ .unsigned = scenario.workload.seconds } },
        .{ .key = "threads", .value = .{ .unsigned = scenario.workload.threads } },
        .{ .key = "warmup_seconds", .value = .{ .unsigned = scenario.workload.warmup_seconds } },
    };
    var vm_entries = [_]json.Entry{
        .{ .key = "cpus", .value = .{ .unsigned = scenario.cpus } },
        .{ .key = "image", .value = .{ .string = scenario.image } },
        .{ .key = "memory_mib", .value = .{ .unsigned = scenario.memory_mib } },
    };
    var tracepoint_values: [max_tracepoints]json.Value = undefined;
    var capture_entry: [1]json.Entry = undefined;
    var top: [8]json.Entry = undefined;
    var n: usize = 0;
    top[n] = .{ .key = "baseline", .value = armValue(scenario.baseline, &baseline_mutation_values, &baseline_entries) };
    n += 1;
    top[n] = .{ .key = "candidate", .value = armValue(scenario.candidate, &candidate_mutation_values, &candidate_entries) };
    n += 1;
    if (scenario.capture) |capture| {
        for (capture.tracepoints, 0..) |tracepoint, index| {
            tracepoint_values[index] = .{ .string = tracepoint };
        }
        capture_entry[0] = .{ .key = "tracepoints", .value = .{ .array = tracepoint_values[0..capture.tracepoints.len] } };
        top[n] = .{ .key = "capture", .value = .{ .object = &capture_entry } };
        n += 1;
    }
    top[n] = .{ .key = "decide", .value = .{ .object = decide_entries[0..decide_count] } };
    n += 1;
    top[n] = .{ .key = "runs", .value = .{ .unsigned = scenario.runs } };
    n += 1;
    top[n] = .{ .key = "schema", .value = .{ .string = schema_version } };
    n += 1;
    top[n] = .{ .key = "vm", .value = .{ .object = &vm_entries } };
    n += 1;
    top[n] = .{ .key = "workload", .value = .{ .object = &workload_entries } };
    n += 1;
    try json.write(w, .{ .object = top[0..n] });
    try w.writeByte('\n');
}

const testing = std.testing;

fn readFixture(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(max_scenario_bytes));
}

test "smoke fixture parses and canonical bytes round-trip" {
    const fixture = try readFixture(testing.allocator, "fixtures/ab/smoke.scenario.json");
    defer testing.allocator.free(fixture);
    var diag: Diag = .{};
    var scenario = try parse(testing.allocator, fixture, &diag);
    defer scenario.deinit();
    try testing.expectEqual(@as(u32, 5), scenario.runs);
    try testing.expectEqualStrings("alpine", scenario.image);
    try testing.expectEqual(@as(u32, 1), scenario.baseline.mutations.len);
    try testing.expectEqual(@as(u32, 2), scenario.candidate.mutations.len);
    try testing.expectEqual(@as(u32, 4), scenario.workload.threads);
    try testing.expectEqual(@as(u32, 1000), scenario.workload.period_us);
    try testing.expectEqual(@as(u32, 5), scenario.workload.seconds);
    try testing.expectEqual(@as(u32, 1), scenario.workload.warmup_seconds);
    try testing.expect(scenario.capture == null);
    try testing.expectEqual(@as(?f64, 0.95), scenario.decide.throughput_min_ratio);
    var buffer: [max_scenario_bytes + 128]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try writeCanonical(&w, scenario);
    try testing.expectEqualStrings(fixture, w.buffered());
}

test "unknown fields are refused" {
    var diag: Diag = .{};
    const text = "{\"baseline\":{\"kernel_lib\":\"a\"},\"candidate\":{\"kernel_lib\":\"b\"},\"decide\":{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":5},\"extra\":1,\"runs\":3,\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024},\"workload\":{\"period_us\":1000,\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}}";
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, text, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "unknown field") != null);
}

test "bounds and the sysctl allowlist are enforced" {
    var diag: Diag = .{};
    const base = "{{\"baseline\":{s},\"candidate\":{{\"kernel_lib\":\"b\"}},\"decide\":{{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":5}},\"runs\":{d},\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024}},\"workload\":{{\"period_us\":1000,\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}}}}";
    const bad_key = try std.fmt.allocPrint(testing.allocator, base, .{
        "{\"kernel_lib\":\"a\",\"mutations\":[{\"id\":\"m1\",\"key\":\"net.ipv4.ip_forward\",\"kind\":\"sysctl\",\"value\":\"1\"}]}",
        @as(u32, 3),
    });
    defer testing.allocator.free(bad_key);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, bad_key, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "allowlist") != null);

    const bad_runs = try std.fmt.allocPrint(testing.allocator, base, .{ "{\"kernel_lib\":\"a\"}", @as(u32, 21) });
    defer testing.allocator.free(bad_runs);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, bad_runs, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "runs") != null);

    const bad_kind = try std.fmt.allocPrint(testing.allocator, base, .{
        "{\"kernel_lib\":\"a\",\"mutations\":[{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"bpf\",\"value\":\"1\"}]}",
        @as(u32, 3),
    });
    defer testing.allocator.free(bad_kind);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, bad_kind, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "sysctl") != null);
}

test "workload, capture, and decision bounds are enforced" {
    var diag: Diag = .{};
    const template = "{{\"baseline\":{{\"kernel_lib\":\"a\"}},\"candidate\":{{\"kernel_lib\":\"b\"}},\"capture\":{s},\"decide\":{{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":5}},\"runs\":3,\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024}},\"workload\":{{\"period_us\":{d},\"seconds\":2,\"threads\":2,\"warmup_seconds\":{d}}}}}";
    const bad_warmup = try std.fmt.allocPrint(testing.allocator, template, .{ "null", @as(u32, 1000), @as(u32, 2) });
    defer testing.allocator.free(bad_warmup);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, bad_warmup, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "warmup_seconds") != null);

    const bad_capture = try std.fmt.allocPrint(testing.allocator, template, .{ "{\"tracepoints\":[\"sched/sched_wakeup\"]}", @as(u32, 1000), @as(u32, 0) });
    defer testing.allocator.free(bad_capture);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, bad_capture, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "sched_switch") != null);

    const bad_period = try std.fmt.allocPrint(testing.allocator, template, .{ "null", @as(u32, 99), @as(u32, 0) });
    defer testing.allocator.free(bad_period);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, bad_period, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "period_us") != null);
}

test "duplicate mutation ids and keys are refused" {
    var diag: Diag = .{};
    const text = "{\"baseline\":{\"kernel_lib\":\"a\",\"mutations\":[{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"sysctl\",\"value\":\"1\"},{\"id\":\"m1\",\"key\":\"vm.overcommit_memory\",\"kind\":\"sysctl\",\"value\":\"1\"}]},\"candidate\":{\"kernel_lib\":\"b\"},\"decide\":{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":5},\"runs\":3,\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024},\"workload\":{\"period_us\":1000,\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}}";
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, text, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "duplicate mutation id") != null);
}

test "oversized scenario is refused" {
    var diag: Diag = .{};
    const big = try testing.allocator.alloc(u8, max_scenario_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, big, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "65536") != null);
}
