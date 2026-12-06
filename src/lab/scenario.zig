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
pub const max_tracepoints = 4;
pub const max_tracepoint_len = 64;
pub const max_threads: u32 = 64;
pub const min_period_us: u32 = 100;
pub const max_period_us: u32 = 1_000_000;
pub const max_seconds: u32 = 600;
pub const max_warmup_seconds: u32 = 600;
pub const max_missed_deadline_max: u64 = 1_000_000_000;
pub const max_regression_pct: u32 = 1000;
pub const max_pair_delta_jiffies: u32 = 10_000;
pub const min_cgroup_us: u32 = 1_000;
pub const max_cgroup_us: u32 = 1_000_000;

pub const supported_tracepoints = [_][]const u8{
    "sched/sched_switch",
    "sched/sched_wakeup",
    "sched/sched_migrate_task",
    "sched/sched_stat_wait",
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
    /// Optional guest-only sched_ext scheduler object mounted into this arm's
    /// VM. The host hashes it and copies it to the share; only the guest agent
    /// loads it. `null` means the kernel's default scheduler classes.
    scheduler_artifact: ?[]const u8 = null,
};

/// Named measurement profiles. `periodic` is the existing single-sleeper
/// wake-to-run case; the others add contention that a real workload sees.
pub const Profile = enum {
    periodic,
    interactive_under_load,
    wake_all,
    cgroup_quota,

    pub fn name(self: Profile) []const u8 {
        return @tagName(self);
    }
};

pub const Workload = struct {
    threads: u32,
    period_us: u32,
    seconds: u32,
    warmup_seconds: u32,
    load_threads: u32,
    fork_storm: u32 = 0,
    profile: Profile = .periodic,
    /// cgroup v2 `cpu.max` quota and period in microseconds. Both are required
    /// together and only meaningful for the `cgroup_quota` profile.
    cgroup_quota_us: ?u32 = null,
    cgroup_period_us: ?u32 = null,
};

/// How guest-reported host steal time gates the statistical comparison.
///
/// Gating is on by default: a pair whose two arms were descheduled by the host
/// by very different amounts is dropped rather than allowed to pose as a
/// scheduler regression. `max_pair_delta_jiffies = 0` restores the pre-2.2
/// behaviour of comparing every pair.
pub const default_max_pair_delta_jiffies: u32 = 4;
pub const default_min_clean_pairs: u32 = 2;

pub const StealPolicy = struct {
    max_pair_delta_jiffies: u32 = default_max_pair_delta_jiffies,
    min_clean_pairs: u32 = default_min_clean_pairs,
};

pub const Capture = struct {
    tracepoints: []const []const u8,
};

pub const Decide = struct {
    wakeup_p99_max_regression_pct: u32,
    /// Optional p999 tail gate, using the same threshold-and-noise rule as
    /// p99. Absent keeps the pre-2.3 decision unchanged.
    wakeup_p999_max_regression_pct: ?u32 = null,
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
    steal_policy: StealPolicy = .{},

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

/// The scheduler path is echoed into the guest's shell script and resolved on
/// the host. Restrict it to characters that are inert in a single-quoted shell
/// word so the marker line cannot break out of its quotes.
fn isArtifactPath(text: []const u8) bool {
    if (text.len == 0 or text[0] == '-') return false;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (c == '/' or c == '.' or c == '_' or c == '-') continue;
        return false;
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
    try checkFields(object, &.{ "kernel_lib", "mutations", "scheduler_artifact" }, what, diag);
    const kernel_lib = try stringOf(try field(value, "kernel_lib", diag), what, diag);
    if (kernel_lib.len == 0 or kernel_lib.len > max_kernel_lib_len) {
        return fail(diag, "{s}.kernel_lib length {d} is outside 1..{d}", .{ what, kernel_lib.len, max_kernel_lib_len });
    }
    if (std.mem.indexOfScalar(u8, kernel_lib, 0) != null) {
        return fail(diag, "{s}.kernel_lib contains a NUL byte", .{what});
    }

    var scheduler_artifact: ?[]const u8 = null;
    if (object.get("scheduler_artifact")) |artifact_value| {
        const artifact = try stringOf(artifact_value, "scheduler_artifact", diag);
        if (artifact.len == 0 or artifact.len > max_kernel_lib_len) {
            return fail(diag, "{s}.scheduler_artifact length {d} is outside 1..{d}", .{ what, artifact.len, max_kernel_lib_len });
        }
        if (std.mem.indexOfScalar(u8, artifact, 0) != null) {
            return fail(diag, "{s}.scheduler_artifact contains a NUL byte", .{what});
        }
        if (!isArtifactPath(artifact)) {
            return fail(diag, "{s}.scheduler_artifact \"{s}\" may only contain letters, digits, '/', '.', '_' and '-'", .{ what, artifact });
        }
        scheduler_artifact = artifact;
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
    return .{ .kernel_lib = kernel_lib, .mutations = mutations, .scheduler_artifact = scheduler_artifact };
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
    try checkFields(root, &.{ "baseline", "candidate", "capture", "decide", "runs", "schema", "steal_policy", "vm", "workload" }, "scenario", diag);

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
    try checkFields(workload_object, &.{ "cgroup_period_us", "cgroup_quota_us", "fork_storm", "load_threads", "period_us", "profile", "seconds", "threads", "warmup_seconds" }, "workload", diag);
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

    const profile = if (workload_object.get("profile")) |value| blk: {
        const name = try stringOf(value, "workload.profile", diag);
        if (std.mem.eql(u8, name, "periodic")) break :blk Profile.periodic;
        if (std.mem.eql(u8, name, "interactive_under_load")) break :blk Profile.interactive_under_load;
        if (std.mem.eql(u8, name, "wake_all")) break :blk Profile.wake_all;
        if (std.mem.eql(u8, name, "cgroup_quota")) break :blk Profile.cgroup_quota;
        return fail(diag, "workload.profile \"{s}\" is not a known profile", .{name});
    } else Profile.periodic;

    const quota = if (workload_object.get("cgroup_quota_us")) |value| try intOf(value, "workload.cgroup_quota_us", diag) else null;
    const quota_period = if (workload_object.get("cgroup_period_us")) |value| try intOf(value, "workload.cgroup_period_us", diag) else null;
    if ((quota == null) != (quota_period == null)) {
        return fail(diag, "workload.cgroup_quota_us and workload.cgroup_period_us must be set together", .{});
    }
    if (profile == .cgroup_quota and quota == null) {
        return fail(diag, "workload.profile \"cgroup_quota\" requires cgroup_quota_us and cgroup_period_us", .{});
    }
    if (profile != .cgroup_quota and quota != null) {
        return fail(diag, "workload.cgroup_quota_us is only meaningful with workload.profile \"cgroup_quota\"", .{});
    }
    if (quota) |value| {
        if (value < min_cgroup_us or value > max_cgroup_us) {
            return fail(diag, "workload.cgroup_quota_us must be {d}..{d}", .{ min_cgroup_us, max_cgroup_us });
        }
    }
    if (quota_period) |value| {
        if (value < min_cgroup_us or value > max_cgroup_us) {
            return fail(diag, "workload.cgroup_period_us must be {d}..{d}", .{ min_cgroup_us, max_cgroup_us });
        }
    }
    if (quota != null and quota.? >= quota_period.?) {
        return fail(diag, "workload.cgroup_quota_us must be below cgroup_period_us to throttle", .{});
    }
    const storm_i = if (workload_object.get("fork_storm")) |value| try intOf(value, "workload.fork_storm", diag) else 0;
    if (storm_i < 0 or storm_i > max_threads) return fail(diag, "workload.fork_storm must be 0..{d}", .{max_threads});
    if (profile == .interactive_under_load and load_i == 0 and storm_i == 0) {
        return fail(diag, "workload.profile \"interactive_under_load\" needs load_threads >= 1 or fork_storm >= 1", .{});
    }
    if (profile == .wake_all) {
        if (threads_i < 2) return fail(diag, "workload.profile \"wake_all\" needs threads >= 2", .{});
        if (period_i > 200) return fail(diag, "workload.profile \"wake_all\" needs period_us <= 200", .{});
    }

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
        var has_wait = false;
        for (tracepoints) |tracepoint| {
            if (std.mem.eql(u8, tracepoint, "sched/sched_stat_wait")) has_wait = true;
        }
        // sched_stat_wait only fires when the kernel's schedstats are on, and
        // that is a runtime sysctl. Requiring it as a declared, restored
        // mutation keeps the guest's only writes explicit.
        if (has_wait) {
            for ([_]struct { name: []const u8, arm: Arm }{
                .{ .name = "baseline", .arm = baseline },
                .{ .name = "candidate", .arm = candidate },
            }) |entry| {
                var enabled = false;
                for (entry.arm.mutations) |mutation| {
                    if (std.mem.eql(u8, mutation.key, "kernel.sched_schedstats") and
                        std.mem.eql(u8, mutation.value, "1")) enabled = true;
                }
                if (!enabled) {
                    return fail(diag, "capture of sched/sched_stat_wait requires {s}.mutations to set kernel.sched_schedstats to 1 (schedstats are off by default)", .{entry.name});
                }
            }
        }
        capture = .{ .tracepoints = tracepoints };
    }

    const decide_object = try expectObject(try field(parsed, "decide", diag), "decide", diag);
    try checkFields(decide_object, &.{ "missed_deadline_max", "throughput_min_ratio", "wakeup_p999_max_regression_pct", "wakeup_p99_max_regression_pct" }, "decide", diag);
    const missed_i = try intOf(try field(.{ .object = decide_object }, "missed_deadline_max", diag), "decide.missed_deadline_max", diag);
    if (missed_i < 0 or @as(u64, @intCast(missed_i)) > max_missed_deadline_max) {
        return fail(diag, "decide.missed_deadline_max must be 0..{d}", .{max_missed_deadline_max});
    }
    const regression_i = try intOf(try field(.{ .object = decide_object }, "wakeup_p99_max_regression_pct", diag), "decide.wakeup_p99_max_regression_pct", diag);
    if (regression_i < 0 or regression_i > max_regression_pct) {
        return fail(diag, "decide.wakeup_p99_max_regression_pct must be 0..{d}", .{max_regression_pct});
    }
    const regression_p999: ?u32 = if (decide_object.get("wakeup_p999_max_regression_pct")) |value| blk: {
        const p999_value = try intOf(value, "decide.wakeup_p999_max_regression_pct", diag);
        if (p999_value < 0 or p999_value > max_regression_pct) {
            return fail(diag, "decide.wakeup_p999_max_regression_pct must be 0..{d}", .{max_regression_pct});
        }
        break :blk @intCast(p999_value);
    } else null;
    const throughput = if (decide_object.get("throughput_min_ratio")) |value|
        try ratioOf(value, "decide.throughput_min_ratio", diag)
    else
        null;

    var steal_policy: StealPolicy = .{};
    if (root.get("steal_policy")) |policy_value| {
        const policy_object = try expectObject(policy_value, "steal_policy", diag);
        try checkFields(policy_object, &.{ "max_pair_delta_jiffies", "min_clean_pairs" }, "steal_policy", diag);
        var max_delta: i64 = default_max_pair_delta_jiffies;
        if (policy_object.get("max_pair_delta_jiffies")) |value| {
            max_delta = try intOf(value, "steal_policy.max_pair_delta_jiffies", diag);
            if (max_delta < 0 or max_delta > max_pair_delta_jiffies) {
                return fail(diag, "steal_policy.max_pair_delta_jiffies must be 0..{d}", .{max_pair_delta_jiffies});
            }
        }
        // A single-run scenario can never satisfy a two-pair default; clamp the
        // default to the run count so the policy stays satisfiable.
        var min_clean: i64 = @min(default_min_clean_pairs, runs_i);
        if (policy_object.get("min_clean_pairs")) |value| {
            min_clean = try intOf(value, "steal_policy.min_clean_pairs", diag);
            if (min_clean < 1 or min_clean > runs_i) {
                return fail(diag, "steal_policy.min_clean_pairs must be 1..{d} (the run count)", .{runs_i});
            }
        }
        steal_policy = .{ .max_pair_delta_jiffies = @intCast(max_delta), .min_clean_pairs = @intCast(min_clean) };
    }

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
            .fork_storm = @intCast(storm_i),
            .profile = profile,
            .cgroup_quota_us = if (quota) |value| @intCast(value) else null,
            .cgroup_period_us = if (quota_period) |value| @intCast(value) else null,
        },
        .capture = capture,
        .decide = .{
            .wakeup_p99_max_regression_pct = @intCast(regression_i),
            .wakeup_p999_max_regression_pct = regression_p999,
            .missed_deadline_max = @intCast(missed_i),
            .throughput_min_ratio = throughput,
        },
        .steal_policy = steal_policy,
    };
}

fn armValue(arm: Arm, mutations: []json.Value, entries: *[3]json.Entry) json.Value {
    var count: usize = 0;
    entries[count] = .{ .key = "kernel_lib", .value = .{ .string = arm.kernel_lib } };
    count += 1;
    if (arm.mutations.len != 0) {
        entries[count] = .{ .key = "mutations", .value = .{ .array = mutations[0..arm.mutations.len] } };
        count += 1;
    }
    if (arm.scheduler_artifact) |artifact| {
        entries[count] = .{ .key = "scheduler_artifact", .value = .{ .string = artifact } };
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
    var baseline_entries: [3]json.Entry = undefined;
    var candidate_entries: [3]json.Entry = undefined;
    var decide_entries: [4]json.Entry = undefined;
    var decide_count: usize = 0;
    decide_entries[decide_count] = .{ .key = "missed_deadline_max", .value = .{ .unsigned = scenario.decide.missed_deadline_max } };
    decide_count += 1;
    if (scenario.decide.throughput_min_ratio) |ratio| {
        decide_entries[decide_count] = .{ .key = "throughput_min_ratio", .value = .{ .float = ratio } };
        decide_count += 1;
    }
    // Canonical keys are strictly ascending: "wakeup_p999..." sorts before
    // "wakeup_p99..." because '9' < '_'.
    if (scenario.decide.wakeup_p999_max_regression_pct) |value| {
        decide_entries[decide_count] = .{ .key = "wakeup_p999_max_regression_pct", .value = .{ .unsigned = value } };
        decide_count += 1;
    }
    decide_entries[decide_count] = .{ .key = "wakeup_p99_max_regression_pct", .value = .{ .unsigned = scenario.decide.wakeup_p99_max_regression_pct } };
    decide_count += 1;
    var workload_entries: [9]json.Entry = undefined;
    var workload_count: usize = 0;
    if (scenario.workload.cgroup_period_us) |value| {
        workload_entries[workload_count] = .{ .key = "cgroup_period_us", .value = .{ .unsigned = value } };
        workload_count += 1;
    }
    if (scenario.workload.cgroup_quota_us) |value| {
        workload_entries[workload_count] = .{ .key = "cgroup_quota_us", .value = .{ .unsigned = value } };
        workload_count += 1;
    }
    if (scenario.workload.fork_storm != 0) {
        workload_entries[workload_count] = .{ .key = "fork_storm", .value = .{ .unsigned = scenario.workload.fork_storm } };
        workload_count += 1;
    }
    workload_entries[workload_count] = .{ .key = "load_threads", .value = .{ .unsigned = scenario.workload.load_threads } };
    workload_count += 1;
    workload_entries[workload_count] = .{ .key = "period_us", .value = .{ .unsigned = scenario.workload.period_us } };
    workload_count += 1;
    if (scenario.workload.profile != .periodic) {
        workload_entries[workload_count] = .{ .key = "profile", .value = .{ .string = scenario.workload.profile.name() } };
        workload_count += 1;
    }
    workload_entries[workload_count] = .{ .key = "seconds", .value = .{ .unsigned = scenario.workload.seconds } };
    workload_count += 1;
    workload_entries[workload_count] = .{ .key = "threads", .value = .{ .unsigned = scenario.workload.threads } };
    workload_count += 1;
    workload_entries[workload_count] = .{ .key = "warmup_seconds", .value = .{ .unsigned = scenario.workload.warmup_seconds } };
    workload_count += 1;
    var vm_entries = [_]json.Entry{
        .{ .key = "cpus", .value = .{ .unsigned = scenario.cpus } },
        .{ .key = "image", .value = .{ .string = scenario.image } },
        .{ .key = "memory_mib", .value = .{ .unsigned = scenario.memory_mib } },
    };
    var tracepoint_values: [max_tracepoints]json.Value = undefined;
    var capture_entry: [1]json.Entry = undefined;
    var steal_entries: [2]json.Entry = undefined;
    var steal_count: usize = 0;
    if (scenario.steal_policy.max_pair_delta_jiffies != default_max_pair_delta_jiffies) {
        steal_entries[steal_count] = .{ .key = "max_pair_delta_jiffies", .value = .{ .unsigned = scenario.steal_policy.max_pair_delta_jiffies } };
        steal_count += 1;
    }
    if (scenario.steal_policy.min_clean_pairs != default_min_clean_pairs) {
        steal_entries[steal_count] = .{ .key = "min_clean_pairs", .value = .{ .unsigned = scenario.steal_policy.min_clean_pairs } };
        steal_count += 1;
    }
    var top: [9]json.Entry = undefined;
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
    if (steal_count != 0) {
        top[n] = .{ .key = "steal_policy", .value = .{ .object = steal_entries[0..steal_count] } };
        n += 1;
    }
    top[n] = .{ .key = "vm", .value = .{ .object = &vm_entries } };
    n += 1;
    top[n] = .{ .key = "workload", .value = .{ .object = workload_entries[0..workload_count] } };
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

test "the p999 tail gate parses, orders, and round-trips canonically" {
    var diag: Diag = .{};
    const text = "{\"baseline\":{\"kernel_lib\":\"a\"},\"candidate\":{\"kernel_lib\":\"b\"},\"decide\":{\"missed_deadline_max\":50,\"wakeup_p999_max_regression_pct\":30,\"wakeup_p99_max_regression_pct\":8},\"runs\":3,\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024},\"workload\":{\"load_threads\":0,\"period_us\":1000,\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}}\n";
    var scenario = try parse(testing.allocator, text, &diag);
    defer scenario.deinit();
    try testing.expectEqual(@as(?u32, 30), scenario.decide.wakeup_p999_max_regression_pct);

    var buffer: [max_scenario_bytes + 128]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try writeCanonical(&w, scenario);
    try testing.expectEqualStrings(text, w.buffered());

    // The canonical writer is caller-ordered: p999 must precede p99.
    const p999_at = std.mem.indexOf(u8, w.buffered(), "wakeup_p999_max_regression_pct").?;
    const p99_at = std.mem.indexOf(u8, w.buffered(), "\"wakeup_p99_max_regression_pct\"").?;
    try testing.expect(p999_at < p99_at);

    for ([_][]const u8{ "-1", "1001" }) |bad| {
        const replacement = try std.fmt.allocPrint(testing.allocator, "\"wakeup_p999_max_regression_pct\":{s}", .{bad});
        defer testing.allocator.free(replacement);
        const invalid = try std.mem.replaceOwned(
            u8,
            testing.allocator,
            text,
            "\"wakeup_p999_max_regression_pct\":30",
            replacement,
        );
        defer testing.allocator.free(invalid);
        try testing.expectError(error.InvalidScenario, parse(testing.allocator, invalid, &diag));
        try testing.expect(std.mem.indexOf(u8, diag.message(), "wakeup_p999_max_regression_pct") != null);
    }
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

test "profiles, steal policy and scheduler artifacts round-trip canonically" {
    const text =
        \\{"baseline":{"kernel_lib":"a"},"candidate":{"kernel_lib":"a","scheduler_artifact":"/srv/scx/scx_bpfland"},"decide":{"missed_deadline_max":0,"wakeup_p99_max_regression_pct":10},"runs":3,"schema":"xsprof/ab-scenario/v1","steal_policy":{"max_pair_delta_jiffies":6,"min_clean_pairs":3},"vm":{"cpus":4,"image":"alpine","memory_mib":2048},"workload":{"cgroup_period_us":200000,"cgroup_quota_us":100000,"load_threads":2,"period_us":1000,"profile":"cgroup_quota","seconds":5,"threads":4,"warmup_seconds":1}}
    ;
    var diag: Diag = .{};
    var scenario = try parse(testing.allocator, text, &diag);
    defer scenario.deinit();
    try testing.expectEqual(Profile.cgroup_quota, scenario.workload.profile);
    try testing.expectEqual(@as(?u32, 100000), scenario.workload.cgroup_quota_us);
    try testing.expectEqual(@as(u32, 6), scenario.steal_policy.max_pair_delta_jiffies);
    try testing.expectEqual(@as(u32, 3), scenario.steal_policy.min_clean_pairs);
    try testing.expectEqualStrings("/srv/scx/scx_bpfland", scenario.candidate.scheduler_artifact.?);
    try testing.expect(scenario.baseline.scheduler_artifact == null);

    var buffer: [max_scenario_bytes + 128]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try writeCanonical(&w, scenario);
    try testing.expectEqualStrings(text ++ "\n", w.buffered());
}

test "existing fixtures keep their canonical bytes when nothing new is set" {
    const fixture = try readFixture(testing.allocator, "fixtures/ab/smoke.scenario.json");
    defer testing.allocator.free(fixture);
    var diag: Diag = .{};
    var scenario = try parse(testing.allocator, fixture, &diag);
    defer scenario.deinit();
    try testing.expectEqual(Profile.periodic, scenario.workload.profile);
    try testing.expectEqual(@as(u32, 0), scenario.steal_policy.max_pair_delta_jiffies);
    try testing.expectEqual(@as(u32, 1), scenario.steal_policy.min_clean_pairs);
    try testing.expect(scenario.baseline.scheduler_artifact == null);
    var buffer: [max_scenario_bytes + 128]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try writeCanonical(&w, scenario);
    try testing.expectEqualStrings(fixture, w.buffered());
}

test "profile and cgroup contradictions fail closed" {
    var diag: Diag = .{};
    const template = "{{\"baseline\":{{\"kernel_lib\":\"a\"}},\"candidate\":{{\"kernel_lib\":\"b\"}},\"decide\":{{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":5}},\"runs\":3,\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024}},\"workload\":{s}}}";

    const unknown = try std.fmt.allocPrint(testing.allocator, template, .{"{\"period_us\":1000,\"profile\":\"bogus\",\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}"});
    defer testing.allocator.free(unknown);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, unknown, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "not a known profile") != null);

    const missing_quota = try std.fmt.allocPrint(testing.allocator, template, .{"{\"period_us\":1000,\"profile\":\"cgroup_quota\",\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}"});
    defer testing.allocator.free(missing_quota);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, missing_quota, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "cgroup_quota is only meaningful") != null or
        std.mem.indexOf(u8, diag.message(), "requires cgroup_quota_us") != null);

    const stray_quota = try std.fmt.allocPrint(testing.allocator, template, .{"{\"cgroup_period_us\":200000,\"cgroup_quota_us\":100000,\"period_us\":1000,\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}"});
    defer testing.allocator.free(stray_quota);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, stray_quota, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "only meaningful") != null);

    const thin_herd = try std.fmt.allocPrint(testing.allocator, template, .{"{\"period_us\":1000,\"profile\":\"wake_all\",\"seconds\":2,\"threads\":1,\"warmup_seconds\":0}"});
    defer testing.allocator.free(thin_herd);
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, thin_herd, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "threads >= 2") != null);
}

test "an unsafe scheduler artifact path is refused" {
    var diag: Diag = .{};
    const text = "{\"baseline\":{\"kernel_lib\":\"a\",\"scheduler_artifact\":\"/srv/$(id)\"} ,\"candidate\":{\"kernel_lib\":\"b\"},\"decide\":{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":5},\"runs\":3,\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024},\"workload\":{\"period_us\":1000,\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}}";
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, text, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "may only contain") != null);
}

test "every committed fixture round-trips through the canonical writer" {
    const fixtures = [_][]const u8{
        "fixtures/ab/smoke.scenario.json",
        "fixtures/ab/contention.scenario.json",
        "fixtures/ab/sched-ext.scenario.json",
        "fixtures/ab/scx-lavd.scenario.json",
    };
    for (fixtures) |path| {
        const text = try readFixture(testing.allocator, path);
        defer testing.allocator.free(text);
        var diag: Diag = .{};
        var scenario = parse(testing.allocator, text, &diag) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, diag.message() });
            return err;
        };
        defer scenario.deinit();
        var buffer: [max_scenario_bytes + 128]u8 = undefined;
        var w = Writer.fixed(&buffer);
        try writeCanonical(&w, scenario);
        try testing.expectEqualStrings(text, w.buffered());
    }
}

test "interactive_under_load requires load threads" {
    var diag: Diag = .{};
    const template = "{\"baseline\":{\"kernel_lib\":\"a\"},\"candidate\":{\"kernel_lib\":\"b\"},\"decide\":{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":5},\"runs\":3,\"schema\":\"xsprof/ab-scenario/v1\",\"vm\":{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024},\"workload\":{\"period_us\":1000,\"profile\":\"interactive_under_load\",\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}}";
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, template, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "load_threads >= 1") != null);

    const with_load = try std.mem.replaceOwned(u8, testing.allocator, template, "\"profile\":\"interactive_under_load\"", "\"load_threads\":2,\"profile\":\"interactive_under_load\"");
    defer testing.allocator.free(with_load);
    var scenario = try parse(testing.allocator, with_load, &diag);
    defer scenario.deinit();
    try testing.expectEqual(Profile.interactive_under_load, scenario.workload.profile);
}

test "measuring runqueue wait requires an explicit schedstats mutation" {
    var diag: Diag = .{};
    const without =
        \\{"baseline":{"kernel_lib":"a"},"candidate":{"kernel_lib":"b"},"capture":{"tracepoints":["sched/sched_switch","sched/sched_stat_wait"]},"decide":{"missed_deadline_max":0,"wakeup_p99_max_regression_pct":5},"runs":3,"schema":"xsprof/ab-scenario/v1","vm":{"cpus":2,"image":"alpine","memory_mib":1024},"workload":{"period_us":1000,"seconds":2,"threads":2,"warmup_seconds":0}}
    ;
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, without, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "sched_schedstats") != null);

    const with = try std.mem.replaceOwned(
        u8,
        testing.allocator,
        without,
        "\"kernel_lib\":\"a\"",
        "\"kernel_lib\":\"a\",\"mutations\":[{\"id\":\"m1\",\"key\":\"kernel.sched_schedstats\",\"kind\":\"sysctl\",\"value\":\"1\"}]",
    );
    defer testing.allocator.free(with);
    // Only the baseline is satisfied: the candidate still has to declare it.
    try testing.expectError(error.InvalidScenario, parse(testing.allocator, with, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "candidate") != null);
}
