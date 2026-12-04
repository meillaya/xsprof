//! `xsprof/lab-scenario/v1`: the bounded scenario file of lab mode.
//!
//! Parsing happens once at the boundary. Sizes, types, field names, and the
//! mutation allowlist are checked here, plus the optional guest bpftrace
//! programs, with a one-line diagnostic for every rejection; unknown fields
//! fail closed. The canonical writer emits the same document byte-stably
//! (keys ascending, compact separators) so `lab/scenario.json` in the
//! evidence bundle is reproducible from the input.

const std = @import("std");
const json = @import("../core/json.zig");

const Writer = std.Io.Writer;

pub const schema_version = "xsprof/lab-scenario/v1";
pub const max_scenario_bytes = 64 * 1024;
pub const max_depth = 32;
pub const max_image_len = 128;
pub const max_cpus: u32 = 64;
pub const max_memory_mib: u32 = 131072;
pub const max_argv = 32;
pub const max_arg_len = 1024;
pub const max_argv_bytes = 8 * 1024;
pub const max_seconds = 3600;
pub const max_tracepoints = 16;
pub const max_tracepoint_len = 64;
pub const max_mutations = 16;
pub const max_mutation_id_len = 64;
pub const max_sysctl_key_len = 128;
pub const max_sysctl_value_len = 32;
pub const max_bpf_programs = 8;
pub const max_bpf_id_len = 64;
pub const max_bpf_program_bytes = 8192;
pub const max_assert_entries = 16;
pub const max_assert_key_len = 64;

/// Tracepoints M0's guest recorder can actually collect. A scenario naming
/// any other event is refused before the VM boots instead of silently
/// recording something else.
pub const supported_tracepoints = [_][]const u8{
    "sched/sched_switch",
    "sched/sched_wakeup",
    "sched/sched_migrate_task",
};

/// Sysctls a scenario may write: `kernel.sched.*` and `vm.*`, by exact key.
pub const sysctl_prefixes = [_][]const u8{ "kernel.sched_", "vm." };

pub const Error = error{ InvalidJson, InvalidScenario, OutOfMemory };

pub const Mutation = struct {
    id: []const u8,
    key: []const u8,
    value: []const u8,
};

pub const BpfProgram = struct {
    id: []const u8,
    program: []const u8,
};

pub const AssertMax = struct {
    key: []const u8,
    value: i64,
};

pub const Scenario = struct {
    arena: std.heap.ArenaAllocator,
    image: []const u8,
    cpus: u32,
    memory_mib: u32,
    argv: []const []const u8,
    seconds: u32,
    tracepoints: []const []const u8,
    mutations: []const Mutation,
    /// Guest-only bpftrace programs. Empty is the M0 shape and is omitted
    /// from the canonical document, so existing scenarios keep their bytes.
    bpf: []const BpfProgram,
    assert_max: []const AssertMax,

    pub fn deinit(self: *Scenario) void {
        self.arena.deinit();
        self.* = undefined;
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

fn stringArray(allocator: std.mem.Allocator, value: std.json.Value, what: []const u8, max_items: usize, max_len: usize, diag: *Diag) Error![]const []const u8 {
    const array = switch (value) {
        .array => |items| items,
        else => return fail(diag, "{s} must be an array", .{what}),
    };
    if (array.items.len > max_items) return fail(diag, "{s} has {d} entries (at most {d})", .{ what, array.items.len, max_items });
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

/// Parse and validate one scenario document. On failure `diag` names the
/// first problem; nothing has been written or executed.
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
    try checkFields(root, &.{ "assert", "bpf", "capture", "mutations", "schema", "vm", "workload" }, "scenario", diag);

    const schema = try stringOf(try field(parsed, "schema", diag), "schema", diag);
    if (!std.mem.eql(u8, schema, schema_version)) return fail(diag, "schema must be \"{s}\"", .{schema_version});

    const vm = try expectObject(try field(parsed, "vm", diag), "vm", diag);
    try checkFields(vm, &.{ "cpus", "image", "memory_mib" }, "vm", diag);
    const image = try stringOf(try field(.{ .object = vm }, "image", diag), "vm.image", diag);
    if (image.len == 0 or image.len > max_image_len) return fail(diag, "vm.image length {d} is outside 1..{d}", .{ image.len, max_image_len });
    const cpus_i = try intOf(try field(.{ .object = vm }, "cpus", diag), "vm.cpus", diag);
    if (cpus_i < 1 or cpus_i > max_cpus) return fail(diag, "vm.cpus must be 1..{d}", .{max_cpus});
    const memory_i = try intOf(try field(.{ .object = vm }, "memory_mib", diag), "vm.memory_mib", diag);
    if (memory_i < 128 or memory_i > max_memory_mib) return fail(diag, "vm.memory_mib must be 128..{d}", .{max_memory_mib});

    const workload = try expectObject(try field(parsed, "workload", diag), "workload", diag);
    try checkFields(workload, &.{ "argv", "seconds" }, "workload", diag);
    const argv = try stringArray(arena.allocator(), try field(.{ .object = workload }, "argv", diag), "workload.argv", max_argv, max_arg_len, diag);
    var argv_bytes: usize = 0;
    for (argv) |arg| argv_bytes += arg.len;
    if (argv_bytes > max_argv_bytes) return fail(diag, "workload.argv totals {d} bytes (at most {d})", .{ argv_bytes, max_argv_bytes });
    const seconds_i = try intOf(try field(.{ .object = workload }, "seconds", diag), "workload.seconds", diag);
    if (seconds_i < 1 or seconds_i > max_seconds) return fail(diag, "workload.seconds must be 1..{d}", .{max_seconds});

    const capture = try expectObject(try field(parsed, "capture", diag), "capture", diag);
    try checkFields(capture, &.{"tracepoints"}, "capture", diag);
    const tracepoints = try stringArray(arena.allocator(), try field(.{ .object = capture }, "tracepoints", diag), "capture.tracepoints", max_tracepoints, max_tracepoint_len, diag);
    if (tracepoints.len == 0) return fail(diag, "capture.tracepoints must not be empty", .{});
    for (tracepoints, 0..) |tracepoint, index| {
        if (!isSupportedTracepoint(tracepoint)) {
            return fail(diag, "capture.tracepoints[{d}] \"{s}\" is not an M0 sched tracepoint", .{ index, tracepoint });
        }
    }

    var bpf: []const BpfProgram = &.{};
    if (root.get("bpf")) |bpf_value| {
        const bpf_array = switch (bpf_value) {
            .array => |items| items,
            else => return fail(diag, "bpf must be an array", .{}),
        };
        if (bpf_array.items.len == 0 or bpf_array.items.len > max_bpf_programs) {
            return fail(diag, "bpf has {d} entries (1..{d})", .{ bpf_array.items.len, max_bpf_programs });
        }
        const programs = try arena.allocator().alloc(BpfProgram, bpf_array.items.len);
        for (bpf_array.items, 0..) |item, index| {
            const program_object = try expectObject(item, "bpf program", diag);
            try checkFields(program_object, &.{ "id", "program" }, "bpf program", diag);
            const id = try stringOf(try field(item, "id", diag), "bpf.id", diag);
            if (!isIdentifier(id) or id.len > max_bpf_id_len) {
                return fail(diag, "bpf[{d}].id is not a 1..{d} identifier", .{ index, max_bpf_id_len });
            }
            for (programs[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.id, id)) return fail(diag, "duplicate bpf id \"{s}\"", .{id});
            }
            const program = try stringOf(try field(item, "program", diag), "bpf.program", diag);
            if (program.len == 0 or program.len > max_bpf_program_bytes) {
                return fail(diag, "bpf[{s}].program is {d} bytes (1..{d})", .{ id, program.len, max_bpf_program_bytes });
            }
            // A NUL cannot ride a shell heredoc or a text file; reject it at
            // the boundary instead of producing a truncated program.
            if (std.mem.indexOfScalar(u8, program, 0) != null) {
                return fail(diag, "bpf[{s}].program contains a NUL byte", .{id});
            }
            programs[index] = .{ .id = id, .program = program };
        }
        bpf = programs;
    }

    const mutations_value = try field(parsed, "mutations", diag);
    const mutations_array = switch (mutations_value) {
        .array => |items| items,
        else => return fail(diag, "mutations must be an array", .{}),
    };
    if (mutations_array.items.len == 0 or mutations_array.items.len > max_mutations) {
        return fail(diag, "mutations has {d} entries (1..{d})", .{ mutations_array.items.len, max_mutations });
    }
    const mutations = try arena.allocator().alloc(Mutation, mutations_array.items.len);
    for (mutations_array.items, 0..) |item, index| {
        const mutation = try expectObject(item, "mutation", diag);
        try checkFields(mutation, &.{ "id", "key", "kind", "value" }, "mutation", diag);
        const id = try stringOf(try field(item, "id", diag), "mutation.id", diag);
        if (!isIdentifier(id) or id.len > max_mutation_id_len) return fail(diag, "mutation[{d}].id is not a 1..{d} identifier", .{ index, max_mutation_id_len });
        for (mutations[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.id, id)) return fail(diag, "duplicate mutation id \"{s}\"", .{id});
        }
        const kind = try stringOf(try field(item, "kind", diag), "mutation.kind", diag);
        if (!std.mem.eql(u8, kind, "sysctl")) return fail(diag, "mutation[{d}].kind must be \"sysctl\"", .{index});
        const key = try stringOf(try field(item, "key", diag), "mutation.key", diag);
        if (key.len > max_sysctl_key_len or !isSysctlKey(key)) {
            return fail(diag, "mutation[{d}].key \"{s}\" is outside the allowlist (kernel.sched_* and vm.*)", .{ index, key });
        }
        for (mutations[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.key, key)) return fail(diag, "duplicate mutation key \"{s}\"", .{key});
        }
        const value = try stringOf(try field(item, "value", diag), "mutation.value", diag);
        if (!isSysctlValue(value)) return fail(diag, "mutation[{s}].value \"{s}\" is not a decimal sysctl value", .{ id, value });
        mutations[index] = .{ .id = id, .key = key, .value = value };
    }

    var assert_max = std.ArrayList(AssertMax).empty;
    if (root.get("assert")) |assert_value| {
        const assert_object = try expectObject(assert_value, "assert", diag);
        try checkFields(assert_object, &.{"max"}, "assert", diag);
        if (assert_object.get("max")) |max_value| {
            const max_object = try expectObject(max_value, "assert.max", diag);
            if (max_object.count() > max_assert_entries) return fail(diag, "assert.max has {d} entries (at most {d})", .{ max_object.count(), max_assert_entries });
            var it = max_object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (key.len == 0 or key.len > max_assert_key_len) return fail(diag, "assert.max key length {d} is outside 1..{d}", .{ key.len, max_assert_key_len });
                const value = try intOf(entry.value_ptr.*, "assert.max value", diag);
                try assert_max.append(arena.allocator(), .{ .key = key, .value = value });
            }
            std.mem.sort(AssertMax, assert_max.items, {}, struct {
                fn lessThan(_: void, a: AssertMax, b: AssertMax) bool {
                    return std.mem.order(u8, a.key, b.key) == .lt;
                }
            }.lessThan);
        }
    }
    const assert_slice = assert_max.items;

    return .{
        .arena = arena,
        .image = image,
        .cpus = @intCast(cpus_i),
        .memory_mib = @intCast(memory_i),
        .argv = argv,
        .seconds = @intCast(seconds_i),
        .tracepoints = tracepoints,
        .mutations = mutations,
        .bpf = bpf,
        .assert_max = assert_slice,
    };
}

/// Canonical bytes: keys strictly ascending, compact separators, trailing
/// newline. This is the byte form saved as `lab/scenario.json`.
pub fn writeCanonical(w: *Writer, scenario: Scenario) Writer.Error!void {
    var tracepoint_values: [max_tracepoints]json.Value = undefined;
    for (scenario.tracepoints, 0..) |tracepoint, index| {
        tracepoint_values[index] = .{ .string = tracepoint };
    }
    var mutation_values: [max_mutations]json.Value = undefined;
    var mutation_entries: [max_mutations][4]json.Entry = undefined;
    for (scenario.mutations, 0..) |mutation, index| {
        mutation_entries[index] = .{
            .{ .key = "id", .value = .{ .string = mutation.id } },
            .{ .key = "key", .value = .{ .string = mutation.key } },
            .{ .key = "kind", .value = .{ .string = "sysctl" } },
            .{ .key = "value", .value = .{ .string = mutation.value } },
        };
        mutation_values[index] = .{ .object = &mutation_entries[index] };
    }
    var argv_values: [max_argv]json.Value = undefined;
    for (scenario.argv, 0..) |arg, index| {
        argv_values[index] = .{ .string = arg };
    }
    var bpf_values: [max_bpf_programs]json.Value = undefined;
    var bpf_entries: [max_bpf_programs][2]json.Entry = undefined;
    for (scenario.bpf, 0..) |program, index| {
        bpf_entries[index] = .{
            .{ .key = "id", .value = .{ .string = program.id } },
            .{ .key = "program", .value = .{ .string = program.program } },
        };
        bpf_values[index] = .{ .object = &bpf_entries[index] };
    }
    var top: [7]json.Entry = undefined;
    var n: usize = 0;
    if (scenario.assert_max.len != 0) {
        // The canonical form keeps assert.max as a plain object of numbers.
        var assert_object: [max_assert_entries]json.Entry = undefined;
        for (scenario.assert_max, 0..) |entry, index| {
            assert_object[index] = .{ .key = entry.key, .value = .{ .integer = entry.value } };
        }
        top[n] = .{ .key = "assert", .value = .{ .object = &[_]json.Entry{
            .{ .key = "max", .value = .{ .object = assert_object[0..scenario.assert_max.len] } },
        } } };
        n += 1;
    }
    if (scenario.bpf.len != 0) {
        top[n] = .{ .key = "bpf", .value = .{ .array = bpf_values[0..scenario.bpf.len] } };
        n += 1;
    }
    const capture_entry = [_]json.Entry{
        .{ .key = "tracepoints", .value = .{ .array = tracepoint_values[0..scenario.tracepoints.len] } },
    };
    top[n] = .{ .key = "capture", .value = .{ .object = &capture_entry } };
    n += 1;
    top[n] = .{ .key = "mutations", .value = .{ .array = mutation_values[0..scenario.mutations.len] } };
    n += 1;
    top[n] = .{ .key = "schema", .value = .{ .string = schema_version } };
    n += 1;
    const vm_entries = [_]json.Entry{
        .{ .key = "cpus", .value = .{ .unsigned = scenario.cpus } },
        .{ .key = "image", .value = .{ .string = scenario.image } },
        .{ .key = "memory_mib", .value = .{ .unsigned = scenario.memory_mib } },
    };
    top[n] = .{ .key = "vm", .value = .{ .object = &vm_entries } };
    n += 1;
    const workload_entries = [_]json.Entry{
        .{ .key = "argv", .value = .{ .array = argv_values[0..scenario.argv.len] } },
        .{ .key = "seconds", .value = .{ .unsigned = scenario.seconds } },
    };
    top[n] = .{ .key = "workload", .value = .{ .object = &workload_entries } };
    n += 1;
    try json.write(w, .{ .object = top[0..n] });
    try w.writeByte('\n');
}

test "fixture parses and canonical bytes round-trip" {
    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "fixtures/lab/sched-tunable.scenario.json",
        std.testing.allocator,
        .limited(max_scenario_bytes),
    );
    defer std.testing.allocator.free(fixture);
    var diag: Diag = .{};
    var scenario = try parse(std.testing.allocator, fixture, &diag);
    defer scenario.deinit();
    try std.testing.expectEqualStrings("alpine", scenario.image);
    try std.testing.expectEqual(@as(u32, 4), scenario.cpus);
    try std.testing.expectEqual(@as(u32, 4096), scenario.memory_mib);
    try std.testing.expectEqual(@as(usize, 1), scenario.mutations.len);
    try std.testing.expectEqualStrings("kernel.sched_rr_timeslice_ms", scenario.mutations[0].key);
    try std.testing.expectEqualStrings("200", scenario.mutations[0].value);
    var buffer: [max_scenario_bytes + 128]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try writeCanonical(&w, scenario);
    try std.testing.expectEqualStrings(fixture, w.buffered());
}

test "unknown fields and unknown nested fields are rejected" {
    var diag: Diag = .{};
    const cases = [_][]const u8{
        \\{"capture":{"tracepoints":["sched/sched_switch"]},"extra":1,"mutations":[{"id":"m1","key":"vm.swappiness","kind":"sysctl","value":"1"}],"schema":"xsprof/lab-scenario/v1","vm":{"cpus":1,"image":"alpine","memory_mib":128},"workload":{"argv":[],"seconds":1}}
        ,
        \\{"capture":{"tracepoints":["sched/sched_switch"]},"mutations":[{"id":"m1","key":"vm.swappiness","kind":"sysctl","value":"1"}],"schema":"xsprof/lab-scenario/v1","vm":{"cpus":1,"image":"alpine","memory_mib":128,"gpu":true},"workload":{"argv":[],"seconds":1}}
        ,
    };
    for (cases) |text| {
        try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, text, &diag));
        try std.testing.expect(std.mem.indexOf(u8, diag.message(), "unknown field") != null);
    }
}

test "bounds and the sysctl allowlist are enforced" {
    var diag: Diag = .{};
    const oversized = "{\"capture\":{\"tracepoints\":[\"sched/sched_switch\"]},\"mutations\":[{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"sysctl\",\"value\":\"1\"}],\"schema\":\"xsprof/lab-scenario/v1\",\"vm\":{\"cpus\":1000,\"image\":\"alpine\",\"memory_mib\":4096},\"workload\":{\"argv\":[],\"seconds\":1}}";
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, oversized, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "vm.cpus") != null);

    const not_allowed = "{\"capture\":{\"tracepoints\":[\"sched/sched_switch\"]},\"mutations\":[{\"id\":\"m1\",\"key\":\"net.ipv4.ip_forward\",\"kind\":\"sysctl\",\"value\":\"1\"}],\"schema\":\"xsprof/lab-scenario/v1\",\"vm\":{\"cpus\":1,\"image\":\"alpine\",\"memory_mib\":128},\"workload\":{\"argv\":[],\"seconds\":1}}";
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, not_allowed, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "allowlist") != null);

    const bad_value = "{\"capture\":{\"tracepoints\":[\"sched/sched_switch\"]},\"mutations\":[{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"sysctl\",\"value\":\"high\"}],\"schema\":\"xsprof/lab-scenario/v1\",\"vm\":{\"cpus\":1,\"image\":\"alpine\",\"memory_mib\":128},\"workload\":{\"argv\":[],\"seconds\":1}}";
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, bad_value, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "decimal") != null);
}

test "oversized scenario and unsupported tracepoints are rejected" {
    var diag: Diag = .{};
    const too_big = try std.testing.allocator.alloc(u8, max_scenario_bytes + 1);
    defer std.testing.allocator.free(too_big);
    @memset(too_big, ' ');
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, too_big, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "65536") != null);

    const bad_tp = "{\"capture\":{\"tracepoints\":[\"tcp/tcp_connect\"]},\"mutations\":[{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"sysctl\",\"value\":\"1\"}],\"schema\":\"xsprof/lab-scenario/v1\",\"vm\":{\"cpus\":1,\"image\":\"alpine\",\"memory_mib\":128},\"workload\":{\"argv\":[],\"seconds\":1}}";
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, bad_tp, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "tracepoint") != null);
}

test "assert max canonicalizes sorted and typed" {
    const text = "{\"assert\":{\"max\":{\"offcpu.p95_us\":5000,\"cpu.usage\":90}},\"capture\":{\"tracepoints\":[\"sched/sched_switch\"]},\"mutations\":[{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"sysctl\",\"value\":\"1\"}],\"schema\":\"xsprof/lab-scenario/v1\",\"vm\":{\"cpus\":1,\"image\":\"alpine\",\"memory_mib\":128},\"workload\":{\"argv\":[],\"seconds\":1}}";
    var diag: Diag = .{};
    var scenario = try parse(std.testing.allocator, text, &diag);
    defer scenario.deinit();
    var buffer: [2048]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try writeCanonical(&w, scenario);
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "{\"assert\":{\"max\":{\"cpu.usage\":90,\"offcpu.p95_us\":5000}},"));
}

test "bpf fixture parses and canonical bytes round-trip" {
    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "fixtures/lab/bpf-sched.scenario.json",
        std.testing.allocator,
        .limited(max_scenario_bytes),
    );
    defer std.testing.allocator.free(fixture);
    var diag: Diag = .{};
    var scenario = try parse(std.testing.allocator, fixture, &diag);
    defer scenario.deinit();
    try std.testing.expectEqual(@as(usize, 2), scenario.bpf.len);
    try std.testing.expectEqualStrings("p1", scenario.bpf[0].id);
    try std.testing.expectEqualStrings("tracepoint:sched:sched_switch { @[comm] = count(); }\n", scenario.bpf[0].program);
    try std.testing.expectEqualStrings("p2", scenario.bpf[1].id);
    try std.testing.expectEqualStrings("kprobe:try_to_wake_up { @[comm] = count(); }\n", scenario.bpf[1].program);
    try std.testing.expectEqual(@as(usize, 1), scenario.mutations.len);
    var buffer: [max_scenario_bytes + 128]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try writeCanonical(&w, scenario);
    try std.testing.expectEqualStrings(fixture, w.buffered());
}

test "bpf section bounds, ids, and fields are rejected" {
    var diag: Diag = .{};
    const template = "{{\"bpf\":[{s}],\"capture\":{{\"tracepoints\":[\"sched/sched_switch\"]}},\"mutations\":[{{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"sysctl\",\"value\":\"1\"}}],\"schema\":\"xsprof/lab-scenario/v1\",\"vm\":{{\"cpus\":1,\"image\":\"alpine\",\"memory_mib\":128}},\"workload\":{{\"argv\":[],\"seconds\":1}}}}";

    const duplicate = try std.fmt.allocPrint(std.testing.allocator, template, .{
        "{\"id\":\"p1\",\"program\":\"BEGIN {}\"},{\"id\":\"p1\",\"program\":\"END {}\"}",
    });
    defer std.testing.allocator.free(duplicate);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, duplicate, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "duplicate bpf id") != null);

    const empty = try std.fmt.allocPrint(std.testing.allocator, template, .{""});
    defer std.testing.allocator.free(empty);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, empty, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "bpf has 0 entries") != null);

    const empty_program = try std.fmt.allocPrint(std.testing.allocator, template, .{
        "{\"id\":\"p1\",\"program\":\"\"}",
    });
    defer std.testing.allocator.free(empty_program);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, empty_program, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "program is 0 bytes") != null);

    const extra_field = try std.fmt.allocPrint(std.testing.allocator, template, .{
        "{\"id\":\"p1\",\"program\":\"BEGIN {}\",\"attach\":\"x\"}",
    });
    defer std.testing.allocator.free(extra_field);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, extra_field, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "unknown field \"attach\"") != null);

    const bad_id = try std.fmt.allocPrint(std.testing.allocator, template, .{
        "{\"id\":\"../p1\",\"program\":\"BEGIN {}\"}",
    });
    defer std.testing.allocator.free(bad_id);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, bad_id, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "identifier") != null);

    const nul = try std.fmt.allocPrint(std.testing.allocator, template, .{
        "{\"id\":\"p1\",\"program\":\"BEGIN {\\u0000}\"}",
    });
    defer std.testing.allocator.free(nul);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, nul, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "NUL") != null);
}

test "bpf program count and size caps are enforced" {
    var diag: Diag = .{};
    const template = "{{\"bpf\":[{s}],\"capture\":{{\"tracepoints\":[\"sched/sched_switch\"]}},\"mutations\":[{{\"id\":\"m1\",\"key\":\"vm.swappiness\",\"kind\":\"sysctl\",\"value\":\"1\"}}],\"schema\":\"xsprof/lab-scenario/v1\",\"vm\":{{\"cpus\":1,\"image\":\"alpine\",\"memory_mib\":128}},\"workload\":{{\"argv\":[],\"seconds\":1}}}}";

    var many = std.ArrayList(u8).empty;
    defer many.deinit(std.testing.allocator);
    for (0..max_bpf_programs + 1) |index| {
        if (index != 0) try many.append(std.testing.allocator, ',');
        var entry: [64]u8 = undefined;
        try many.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&entry, "{{\"id\":\"p{d}\",\"program\":\"BEGIN {{}}\"}}", .{index}));
    }
    const nine = try std.fmt.allocPrint(std.testing.allocator, template, .{many.items});
    defer std.testing.allocator.free(nine);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, nine, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "bpf has 9 entries") != null);

    const oversized_program = try std.testing.allocator.alloc(u8, max_bpf_program_bytes + 1);
    defer std.testing.allocator.free(oversized_program);
    @memset(oversized_program, 'a');
    const oversized_entry = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":\"p1\",\"program\":\"{s}\"}}", .{oversized_program});
    defer std.testing.allocator.free(oversized_entry);
    const oversized = try std.fmt.allocPrint(std.testing.allocator, template, .{oversized_entry});
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(error.InvalidScenario, parse(std.testing.allocator, oversized, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "8193 bytes") != null);
}
