//! Canonical lab evidence files: scenario.json, guest.json, mutations.jsonl,
//! and the copied window. Every document uses the core canonical writer
//! (keys strictly ascending, compact separators); integers stay integers and
//! sysctl values stay strings. The incident bundle files are written by
//! `src/incident/bundle.zig`'s window path, not re-implemented here.

const std = @import("std");
const json = @import("../core/json.zig");
const bpf_mod = @import("bpf.zig");
const scenario_mod = @import("scenario.zig");

const Writer = std.Io.Writer;

pub const GuestFacts = struct {
    image: []const u8,
    kernel: []const u8,
    mutation_result: []const u8,
    perf_event_paranoid: i64,
    tracefs: []const u8,
    vm: []const u8,
};

pub const MutationRow = struct {
    id: []const u8,
    key: []const u8,
    before: []const u8,
    after: []const u8,
    result: []const u8,
    restored: bool,
};

pub const BranchRow = struct {
    role: []const u8,
    vm: []const u8,
    kernel: []const u8,
    events: usize,
    window_bytes: u64,
    window_sha256: []const u8,
    mutations: []const []const u8,
};

fn createFile(io: std.Io, path: []const u8) !std.Io.File {
    return std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
}

fn writeAll(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try createFile(io, path);
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

/// `lab/scenario.json`: the canonical form of the scenario that ran.
pub fn writeScenario(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, scenario: scenario_mod.Scenario) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/scenario.json", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    try scenario_mod.writeCanonical(&text.writer, scenario);
    try writeAll(io, path, text.written());
}

/// `lab/guest.json`: the guest facts proven by the run.
pub fn writeGuest(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, facts: GuestFacts) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/guest.json", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    try json.write(&text.writer, .{ .object = &.{
        .{ .key = "image", .value = .{ .string = facts.image } },
        .{ .key = "kernel", .value = .{ .string = facts.kernel } },
        .{ .key = "mutation_result", .value = .{ .string = facts.mutation_result } },
        .{ .key = "perf_event_paranoid", .value = .{ .integer = facts.perf_event_paranoid } },
        .{ .key = "tracefs", .value = .{ .string = facts.tracefs } },
        .{ .key = "vm", .value = .{ .string = facts.vm } },
    } });
    try text.writer.writeByte('\n');
    try writeAll(io, path, text.written());
}

/// `lab/mutations.jsonl`: one canonical ledger row per applied mutation.
pub fn writeMutations(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, rows: []const MutationRow) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/mutations.jsonl", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    for (rows) |row| {
        try json.write(&text.writer, .{ .object = &.{
            .{ .key = "after", .value = .{ .string = row.after } },
            .{ .key = "before", .value = .{ .string = row.before } },
            .{ .key = "id", .value = .{ .string = row.id } },
            .{ .key = "key", .value = .{ .string = row.key } },
            .{ .key = "kind", .value = .{ .string = "sysctl" } },
            .{ .key = "restored", .value = .{ .boolean = row.restored } },
            .{ .key = "result", .value = .{ .string = row.result } },
        } });
        try text.writer.writeByte('\n');
    }
    try writeAll(io, path, text.written());
}

/// `lab/bpf.jsonl`: one canonical row per scenario bpftrace program, ordered
/// by id by the collector. The sha256 is the host's hash of the exact bytes
/// mounted into the guest, verified against the guest's hash.
pub fn writeBpf(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, rows: []const bpf_mod.Row) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/bpf.jsonl", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    for (rows) |row| {
        try json.write(&text.writer, .{ .object = &.{
            .{ .key = "attached", .value = .{ .boolean = row.attached } },
            .{ .key = "error", .value = .{ .string = row.err } },
            .{ .key = "error_bytes", .value = .{ .unsigned = row.error_bytes } },
            .{ .key = "exit", .value = .{ .integer = row.exit } },
            .{ .key = "id", .value = .{ .string = row.id } },
            .{ .key = "output", .value = .{ .string = row.output } },
            .{ .key = "output_bytes", .value = .{ .unsigned = row.output_bytes } },
            .{ .key = "sha256", .value = .{ .string = row.sha256 } },
        } });
        try text.writer.writeByte('\n');
    }
    try writeAll(io, path, text.written());
}

/// `lab/branches.jsonl`: one canonical row per A/B role, baseline first. The
/// window hash covers the collected window file, and baseline mutations are an
/// empty array (the source never mutates).
pub fn writeBranches(io: std.Io, allocator: std.mem.Allocator, lab_dir: []const u8, rows: []const BranchRow) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/branches.jsonl", .{lab_dir});
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    var mutation_values: [scenario_mod.max_mutations]json.Value = undefined;
    for (rows) |row| {
        if (row.mutations.len > mutation_values.len) return error.TooManyMutations;
        for (row.mutations, 0..) |id, index| {
            mutation_values[index] = .{ .string = id };
        }
        try json.write(&text.writer, .{ .object = &.{
            .{ .key = "events", .value = .{ .unsigned = @intCast(row.events) } },
            .{ .key = "kernel", .value = .{ .string = row.kernel } },
            .{ .key = "mutations", .value = .{ .array = mutation_values[0..row.mutations.len] } },
            .{ .key = "role", .value = .{ .string = row.role } },
            .{ .key = "vm", .value = .{ .string = row.vm } },
            .{ .key = "window_bytes", .value = .{ .unsigned = row.window_bytes } },
            .{ .key = "window_sha256", .value = .{ .string = row.window_sha256 } },
        } });
        try text.writer.writeByte('\n');
    }
    try writeAll(io, path, text.written());
}

/// Copy the guest recorder's window out of the shared mount into DIR.
pub fn collectWindow(io: std.Io, share_window: []const u8, out_window: []const u8) !u64 {
    try std.Io.Dir.copyFileAbsolute(share_window, out_window, io, .{});
    const file = try std.Io.Dir.openFileAbsolute(io, out_window, .{});
    defer file.close(io);
    return (try file.stat(io)).size;
}

test "guest and mutation documents are canonical" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..len]);
    const io = std.testing.io;

    try writeGuest(io, allocator, root, .{
        .image = "alpine",
        .kernel = "6.18.60",
        .mutation_result = "applied",
        .perf_event_paranoid = 2,
        .tracefs = "/sys/kernel/tracing/events/sched/sched_switch",
        .vm = "xsprof-lab-1",
    });
    const guest_path = try std.fmt.allocPrint(allocator, "{s}/guest.json", .{root});
    const guest_text = try std.Io.Dir.cwd().readFileAlloc(io, guest_path, allocator, .limited(4096));
    try std.testing.expectEqualStrings(
        "{\"image\":\"alpine\",\"kernel\":\"6.18.60\",\"mutation_result\":\"applied\"," ++
            "\"perf_event_paranoid\":2,\"tracefs\":\"/sys/kernel/tracing/events/sched/sched_switch\"," ++
            "\"vm\":\"xsprof-lab-1\"}\n",
        guest_text,
    );

    try writeMutations(io, allocator, root, &.{.{
        .id = "m1",
        .key = "kernel.sched_migration_cost_ns",
        .before = "1000000",
        .after = "500000",
        .result = "applied",
        .restored = true,
    }});
    const mutations_path = try std.fmt.allocPrint(allocator, "{s}/mutations.jsonl", .{root});
    const mutations_text = try std.Io.Dir.cwd().readFileAlloc(io, mutations_path, allocator, .limited(4096));
    try std.testing.expectEqualStrings(
        "{\"after\":\"500000\",\"before\":\"1000000\",\"id\":\"m1\"," ++
            "\"key\":\"kernel.sched_migration_cost_ns\",\"kind\":\"sysctl\"," ++
            "\"restored\":true,\"result\":\"applied\"}\n",
        mutations_text,
    );

    try writeBpf(io, allocator, root, &.{.{
        .id = "p1",
        .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        .attached = true,
        .early = false,
        .exit = 0,
        .output = "bpf/p1.txt",
        .output_bytes = 16,
        .err = "bpf/p1.err",
        .error_bytes = 0,
    }});
    const bpf_path = try std.fmt.allocPrint(allocator, "{s}/bpf.jsonl", .{root});
    const bpf_text = try std.Io.Dir.cwd().readFileAlloc(io, bpf_path, allocator, .limited(4096));
    try std.testing.expectEqualStrings(
        "{\"attached\":true,\"error\":\"bpf/p1.err\",\"error_bytes\":0,\"exit\":0," ++
            "\"id\":\"p1\",\"output\":\"bpf/p1.txt\",\"output_bytes\":16," ++
            "\"sha256\":\"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"}\n",
        bpf_text,
    );
}

test "branch rows are canonical and the baseline mutation list stays empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try allocator.dupe(u8, buffer[0..len]);
    const io = std.testing.io;

    try writeBranches(io, allocator, root, &.{
        .{
            .role = "baseline",
            .vm = "xsprof-ab-src-1",
            .kernel = "6.18.60",
            .events = 4000,
            .window_bytes = 101,
            .window_sha256 = "aa",
            .mutations = &.{},
        },
        .{
            .role = "branch",
            .vm = "xsprof-ab-child-1",
            .kernel = "6.18.60",
            .events = 4100,
            .window_bytes = 202,
            .window_sha256 = "bb",
            .mutations = &.{"m1"},
        },
    });
    const path = try std.fmt.allocPrint(allocator, "{s}/branches.jsonl", .{root});
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096));
    try std.testing.expectEqualStrings(
        "{\"events\":4000,\"kernel\":\"6.18.60\",\"mutations\":[],\"role\":\"baseline\"," ++
            "\"vm\":\"xsprof-ab-src-1\",\"window_bytes\":101,\"window_sha256\":\"aa\"}\n" ++
            "{\"events\":4100,\"kernel\":\"6.18.60\",\"mutations\":[\"m1\"],\"role\":\"branch\"," ++
            "\"vm\":\"xsprof-ab-child-1\",\"window_bytes\":202,\"window_sha256\":\"bb\"}\n",
        text,
    );
}
