//! `xsprof lab run SCENARIO --out DIR`: probe the backend, boot one smolvm
//! machine, apply the scenario's allowlisted sysctl mutations inside the
//! guest, record one window through the mounted guest agent, restore every
//! sysctl, and write the canonical evidence bundle.
//!
//! Fail-closed: the capability probe runs before anything is created, a
//! guest without tracefs is a REFUSE (never a stock-kernel capture), and a
//! refused or failed run never fabricates a window. The VM is deleted on
//! every path after creation.

const std = @import("std");
const backend = @import("backend.zig");
const evidence = @import("evidence.zig");
const scenario_mod = @import("scenario.zig");
const smolvm = @import("smolvm.zig");
const incident_bundle = @import("../incident/bundle.zig");
const state_paths = @import("../platform/state_paths.zig");

pub const Options = struct {
    scenario_path: []const u8,
    out: []const u8,
    /// Injectable probe path for tests; production uses /dev/kvm.
    probe_options: backend.Options = .{},
};

pub const Summary = struct {
    out: []const u8,
    vm: []const u8,
    kernel: []const u8,
    mutations: usize,
    events: usize,
    window_bytes: u64,
    trace_events: usize,
};

pub const Result = union(enum) {
    ok: Summary,
    refused: []const u8,
};

fn refusedText(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Result {
    const text = try std.fmt.allocPrint(allocator, fmt, args);
    return .{ .refused = text };
}

fn absolutePath(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    const cwd = try std.process.currentPathAlloc(io, allocator);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, path });
}

/// Create one absolute directory, creating its parents first. The lab paths are
/// absolute, and `Dir.createDirPath` on the cwd is not defined for absolute
/// paths, so walk the tree with the absolute API.
fn ensureDirAbsolute(io: std.Io, path: []const u8) !void {
    std.Io.Dir.createDirAbsolute(io, path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        error.FileNotFound => {
            const parent = std.fs.path.dirname(path) orelse return err;
            try ensureDirAbsolute(io, parent);
            std.Io.Dir.createDirAbsolute(io, path, .default_dir) catch |retry| switch (retry) {
                error.PathAlreadyExists => {},
                else => return retry,
            };
        },
        else => return err,
    };
}

fn createDirs(io: std.Io, paths: []const []const u8) !void {
    for (paths) |path| try ensureDirAbsolute(io, path);
}

fn join(allocator: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, name });
}

/// The informative part of a failed guest command. A Zig error return trace
/// ends with "(empty stack trace)", so the first `error:` line plus the frame
/// that follows it are more useful than the tail. Bounded to 320 bytes.
fn failureDetail(stderr: []const u8, stdout: []const u8) []const u8 {
    const text = if (stderr.len != 0) stderr else stdout;
    var first_error: ?usize = null;
    var last_nonempty: []const u8 = "";
    var pos: usize = 0;
    while (pos < text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const trimmed = std.mem.trim(u8, text[pos..line_end], " \t\r");
        if (trimmed.len != 0 and !std.mem.eql(u8, trimmed, "(empty stack trace)")) {
            if (first_error == null and
                (std.mem.startsWith(u8, trimmed, "error:") or
                    std.mem.startsWith(u8, trimmed, "xsprof-guest:") or
                    std.mem.startsWith(u8, trimmed, "xsprof-lab:") or
                    std.mem.indexOf(u8, trimmed, "panic:") != null))
            {
                first_error = pos;
            }
            last_nonempty = trimmed;
        }
        pos = line_end + 1;
    }
    if (first_error) |begin| {
        var end = std.mem.indexOfScalarPos(u8, text, begin, '\n') orelse text.len;
        if (end < text.len) {
            const next_end = std.mem.indexOfScalarPos(u8, text, end + 1, '\n') orelse text.len;
            if (next_end - begin <= 320) end = next_end;
        }
        return std.mem.trim(u8, text[begin..@min(end, begin + 320)], " \t\r\n");
    }
    return last_nonempty;
}

fn hasTracepoint(scenario: scenario_mod.Scenario, name: []const u8) bool {
    for (scenario.tracepoints) |tracepoint| {
        if (std.mem.eql(u8, tracepoint, name)) return true;
    }
    return false;
}

/// Turn a sysctl key (`kernel.sched_migration_cost_ns`) into its /proc path.
fn sysctlPath(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(allocator, "/proc/sys/");
    for (key) |c| try out.append(allocator, if (c == '.') '/' else c);
    return out.toOwnedSlice(allocator);
}

/// The guest script. It mounts tracefs, proves sched_switch, reads each
/// sysctl, installs a restore trap, applies and verifies every mutation,
/// records one window, restores and verifies every value, and prints
/// `XSPROF key=value` markers. Exit codes: 41 no tracefs, 42 mutation,
/// 43 recorder, 44 restore.
fn buildScript(allocator: std.mem.Allocator, scenario: scenario_mod.Scenario) ![]const u8 {
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll(
        \\set -eu
        \\mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true
        \\[ -e /sys/kernel/tracing/events/sched/sched_switch ] || { echo "XSPROF-FAIL tracefs" >&2; exit 41; }
        \\printf 'XSPROF kernel=%s\n' "$(uname -r)"
        \\printf 'XSPROF perf_event_paranoid=%s\n' "$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo -1)"
        \\
    );
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try sysctlPath(allocator, mutation.key);
        try w.print("before{d}=$(cat {s})\n", .{ index, path });
    }
    // A function keeps the printf quoting intact: the single-quoted trap body
    // used to truncate at %s\n and write a corrupt value at exit.
    try w.writeAll("restore_all() {\n");
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try sysctlPath(allocator, mutation.key);
        try w.print("  printf '%s\\n' \"$before{d}\" > {s}\n", .{ index, path });
    }
    try w.writeAll("}\ntrap restore_all EXIT\n");
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try sysctlPath(allocator, mutation.key);
        try w.print("printf 'XSPROF before{d}=%s\\n' \"$before{d}\"\n", .{ index, index });
        try w.print("printf '%s\\n' '{s}' > {s}\n", .{ mutation.value, path });
        try w.print("after{d}=$(cat {s})\n", .{ index, path });
        try w.print("printf 'XSPROF after{d}=%s\\n' \"$after{d}\"\n", .{ index, index });
        try w.print("[ \"$after{d}\" = '{s}' ] || {{ echo \"XSPROF-FAIL mutation{d}\" >&2; exit 42; }}\n", .{ index, mutation.value, index });
    }
    try w.print("if ! /share/xsprof-guest record --duration {d} --output /share/window.ndjson", .{scenario.seconds});
    if (hasTracepoint(scenario, "sched/sched_wakeup")) try w.writeAll(" --wakeups");
    if (hasTracepoint(scenario, "sched/sched_migrate_task")) try w.writeAll(" --migrations");
    try w.writeAll(
        \\ 2>/tmp/record.err; then
        \\  echo "xsprof-lab: guest recorder failed: $(head -n 1 /tmp/record.err) (uid=$(id -u) capeff=$(awk '/^CapEff/{print $2}' /proc/self/status) perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid))" >&2
        \\  exit 43
        \\fi
        \\
    );
    for (scenario.mutations, 0..) |mutation, index| {
        const path = try sysctlPath(allocator, mutation.key);
        try w.print("printf '%s\\n' \"$before{d}\" > {s}\n", .{ index, path });
        try w.print("restored{d}=$(cat {s})\n", .{ index, path });
        try w.print("printf 'XSPROF restored{d}=%s\\n' \"$restored{d}\"\n", .{ index, index });
        try w.print("[ \"$restored{d}\" = \"$before{d}\" ] || {{ echo \"XSPROF-FAIL restore{d}\" >&2; exit 44; }}\n", .{ index, index, index });
    }
    try w.writeAll("echo XSPROF-OK\n");
    return text.toOwnedSlice();
}

const Markers = struct {
    map: std.StringHashMap([]const u8),

    fn parse(allocator: std.mem.Allocator, stdout: []const u8) !Markers {
        var markers = Markers{ .map = std.StringHashMap([]const u8).init(allocator) };
        var lines = std.mem.splitScalar(u8, stdout, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (std.mem.eql(u8, trimmed, "XSPROF-OK")) {
                try markers.map.put("ok", "true");
                continue;
            }
            if (!std.mem.startsWith(u8, trimmed, "XSPROF ")) continue;
            const body = trimmed["XSPROF ".len..];
            if (std.mem.eql(u8, body, "OK")) {
                try markers.map.put("ok", "true");
                continue;
            }
            const at = std.mem.indexOfScalar(u8, body, '=') orelse continue;
            try markers.map.put(body[0..at], body[at + 1 ..]);
        }
        return markers;
    }

    fn get(self: *const Markers, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }
};

fn reasonForExit(term: std.process.Child.Term, stderr: []const u8, stdout: []const u8) []const u8 {
    const code = switch (term) {
        .exited => |value| value,
        else => return "the guest command was killed",
    };
    const detail = failureDetail(stderr, stdout);
    return switch (code) {
        41 => "the guest has no /sys/kernel/tracing/events/sched/sched_switch: smolvm ignored SMOLVM_LIB_DIR (stock kernel)",
        42 => if (detail.len != 0) detail else "a sysctl mutation did not take effect in the guest",
        43 => if (detail.len != 0) detail else "the guest recorder failed; no window was captured",
        44 => if (detail.len != 0) detail else "a sysctl was not restored in the guest",
        else => if (detail.len != 0) detail else "the guest command failed",
    };
}

fn copyFile(io: std.Io, source: []const u8, dest: []const u8, executable: bool) !void {
    try std.Io.Dir.copyFileAbsolute(source, dest, io, .{});
    if (executable) {
        const file = try std.Io.Dir.openFileAbsolute(io, dest, .{});
        defer file.close(io);
        try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
    }
}

fn assembleLibDir(io: std.Io, allocator: std.mem.Allocator, backend_info: backend.Backend, lib_dir: []const u8) !void {
    const kernel_source = try absolutePath(io, allocator, backend_info.kernel_lib);
    const kernel_name = std.fs.path.basename(kernel_source);
    const kernel_dest = try join(allocator, lib_dir, kernel_name);
    try copyFile(io, kernel_source, kernel_dest, false);
    const link_path = try join(allocator, lib_dir, "libkrunfw.so.5");
    std.Io.Dir.symLinkAbsolute(io, kernel_dest, link_path, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    // libkrun.so / libkrun.so.2 ship beside the smolvm binary; without them
    // SMOLVM_LIB_DIR is incomplete but smolvm's own fallback is what the
    // tracefs refusal catches authoritatively.
    if (std.fs.path.dirname(try absolutePath(io, allocator, backend_info.smolvm))) |smolvm_dir| {
        const source_lib = try join(allocator, smolvm_dir, "lib");
        var dir = std.Io.Dir.openDirAbsolute(io, source_lib, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "libkrun.so")) continue;
            const source = try join(allocator, source_lib, entry.name);
            const dest = try join(allocator, lib_dir, entry.name);
            try copyFile(io, source, dest, false);
        }
    }
}

fn cleanup(io: std.Io, allocator: std.mem.Allocator, machine: *const smolvm.Machine, env: *const std.process.Environ.Map) void {
    if (smolvm.run(io, allocator, env, stopArgv(allocator, machine) catch return)) |outcome| {
        var out = outcome;
        out.deinit(allocator);
    } else |_| {}
    if (smolvm.run(io, allocator, env, deleteArgv(allocator, machine) catch return)) |outcome| {
        var out = outcome;
        out.deinit(allocator);
    } else |_| {}
}

fn stopArgv(allocator: std.mem.Allocator, machine: *const smolvm.Machine) ![]const []const u8 {
    return smolvm.stopArgv(allocator, machine);
}

fn deleteArgv(allocator: std.mem.Allocator, machine: *const smolvm.Machine) ![]const []const u8 {
    return smolvm.deleteArgv(allocator, machine);
}

/// Run one scenario. The caller owns the returned strings' arena.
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

    const probe = try backend.probe(io, allocator, env, opts.probe_options);
    const backend_info = switch (probe) {
        .ready => |info| info,
        .refused => |reason| return .{ .refused = try allocator.dupe(u8, reason.text()) },
    };

    const smolvm_path = try absolutePath(io, allocator, backend_info.smolvm);
    const out = try absolutePath(io, allocator, opts.out);
    const out_exists = blk: {
        std.Io.Dir.accessAbsolute(io, out, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return refusedText(allocator, "cannot use output directory {s}", .{out}),
        };
        break :blk true;
    };
    if (out_exists) return refusedText(allocator, "output directory already exists: {s}", .{out});

    const lab_root = try join(allocator, out, ".lab");
    const state_dir = try join(allocator, lab_root, "state");
    const share_dir = try join(allocator, lab_root, "share");
    const lib_dir = try join(allocator, lab_root, "lib");
    const lab_dir = try join(allocator, out, "lab");
    try createDirs(io, &.{
        out,
        lab_root,
        state_dir,
        share_dir,
        lib_dir,
        lab_dir,
        try join(allocator, lab_root, "home"),
        try join(allocator, lab_root, "tmp"),
    });

    try assembleLibDir(io, allocator, backend_info, lib_dir);
    const guest_path = try join(allocator, share_dir, "xsprof-guest");
    try copyFile(io, try absolutePath(io, allocator, backend_info.guest_bin), guest_path, true);

    const child_env = try smolvm.environment(allocator, env, lab_root);
    const now = @max(0, std.Io.Clock.now(.real, io).nanoseconds);
    const name = try std.fmt.allocPrint(allocator, "xsprof-lab-{d}", .{@divTrunc(now, std.time.ns_per_ms)});
    const machine = smolvm.Machine{
        .smolvm = smolvm_path,
        .state_dir = state_dir,
        .name = name,
        .image = scenario.image,
        .cpus = scenario.cpus,
        .memory_mib = scenario.memory_mib,
        .share_host = share_dir,
    };

    // A create that reports failure may still have registered the name; the
    // cleanup below is best-effort and ignores a missing machine.
    var created = true;
    defer if (created) cleanup(io, allocator, &machine, child_env);
    {
        var outcome = smolvm.run(io, allocator, child_env, try smolvm.createArgv(allocator, &machine)) catch |err| {
            return refusedText(allocator, "cannot run smolvm create: {s}", .{@errorName(err)});
        };
        defer outcome.deinit(allocator);
        if (!outcome.success()) {
            const detail = failureDetail(outcome.stderr, outcome.stdout);
            return refusedText(allocator, "smolvm create failed: {s}", .{detail});
        }
    }

    {
        var outcome = smolvm.run(io, allocator, child_env, try smolvm.startArgv(allocator, &machine)) catch |err| {
            return refusedText(allocator, "cannot run smolvm start: {s}", .{@errorName(err)});
        };
        defer outcome.deinit(allocator);
        if (!outcome.success()) {
            const detail = failureDetail(outcome.stderr, outcome.stdout);
            return refusedText(allocator, "smolvm start failed: {s}", .{detail});
        }
    }

    const script = try buildScript(allocator, scenario);
    var outcome = smolvm.run(io, allocator, child_env, try smolvm.execArgv(allocator, &machine, script)) catch |err| {
        return refusedText(allocator, "cannot run smolvm exec: {s}", .{@errorName(err)});
    };
    defer outcome.deinit(allocator);
    if (!outcome.success()) {
        return .{ .refused = try allocator.dupe(u8, reasonForExit(outcome.term, outcome.stderr, outcome.stdout)) };
    }

    var markers = try Markers.parse(allocator, outcome.stdout);
    defer markers.map.deinit();
    if (markers.get("ok") == null) return refusedText(allocator, "the guest did not report success", .{});
    const kernel = markers.get("kernel") orelse return refusedText(allocator, "the guest did not report its kernel", .{});
    const perf_text = markers.get("perf_event_paranoid") orelse return refusedText(allocator, "the guest did not report perf_event_paranoid", .{});
    const perf = std.fmt.parseInt(i64, perf_text, 10) catch return refusedText(allocator, "the guest reported an invalid perf_event_paranoid", .{});

    var rows = try allocator.alloc(evidence.MutationRow, scenario.mutations.len);
    var all_applied = true;
    var all_restored = true;
    for (scenario.mutations, 0..) |mutation, index| {
        const before_key = try std.fmt.allocPrint(allocator, "before{d}", .{index});
        const after_key = try std.fmt.allocPrint(allocator, "after{d}", .{index});
        const restored_key = try std.fmt.allocPrint(allocator, "restored{d}", .{index});
        const before = markers.get(before_key) orelse return refusedText(allocator, "the guest did not report mutation {d}'s before value", .{index});
        const after = markers.get(after_key) orelse return refusedText(allocator, "the guest did not report mutation {d}'s after value", .{index});
        const restored = markers.get(restored_key) orelse return refusedText(allocator, "the guest did not report mutation {d}'s restored value", .{index});
        const applied = std.mem.eql(u8, after, mutation.value);
        const was_restored = std.mem.eql(u8, restored, before);
        all_applied = all_applied and applied;
        all_restored = all_restored and was_restored;
        rows[index] = .{
            .id = mutation.id,
            .key = mutation.key,
            .before = before,
            .after = after,
            .result = if (applied) "applied" else "failed",
            .restored = was_restored,
        };
    }
    if (!all_applied) return refusedText(allocator, "a sysctl mutation did not take effect in the guest", .{});
    if (!all_restored) return refusedText(allocator, "a sysctl was not restored in the guest", .{});

    const share_window = try join(allocator, share_dir, "window.ndjson");
    const out_window = try join(allocator, out, "window.ndjson");
    const window_bytes = evidence.collectWindow(io, share_window, out_window) catch |err| switch (err) {
        error.FileNotFound => return refusedText(allocator, "the guest recorder produced no window", .{}),
        else => return refusedText(allocator, "cannot collect the guest window: {s}", .{@errorName(err)}),
    };
    if (window_bytes == 0) return refusedText(allocator, "the guest recorder produced an empty window", .{});

    try evidence.writeScenario(io, allocator, lab_dir, scenario);
    try evidence.writeGuest(io, allocator, lab_dir, .{
        .image = scenario.image,
        .kernel = kernel,
        .mutation_result = if (all_applied and all_restored) "applied" else "failed",
        .perf_event_paranoid = perf,
        .tracefs = "/sys/kernel/tracing/events/sched/sched_switch",
        .vm = name,
    });
    try evidence.writeMutations(io, allocator, lab_dir, rows);

    const bundle = incident_bundle.writeWindow(io, allocator, .{
        .out = out,
        .window = out_window,
        .source_dir = out,
        .requested_ms = @as(u64, scenario.seconds) * 1000,
        .retained_ms = @as(u64, scenario.seconds) * 1000,
    }) catch |err| {
        return refusedText(allocator, "cannot write the incident bundle: {s}", .{@errorName(err)});
    };

    created = false;
    cleanup(io, allocator, &machine, child_env);
    return .{ .ok = .{
        .out = out,
        .vm = name,
        .kernel = try allocator.dupe(u8, kernel),
        .mutations = scenario.mutations.len,
        .events = bundle.events,
        .window_bytes = window_bytes,
        .trace_events = bundle.trace_events,
    } };
}

fn tmpRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..len]);
}

test "run refuses before creating the output directory when KVM is absent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(allocator, &tmp);
    const out = try std.fmt.allocPrint(allocator, "{s}/run", .{root});
    const missing_kvm = try std.fmt.allocPrint(allocator, "{s}/kvm-missing", .{root});
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    try map.put("PATH", "");
    const result = try run(std.testing.io, allocator, state_paths.Env.fromMap(map), .{
        .scenario_path = "fixtures/lab/sched-tunable.scenario.json",
        .out = out,
        .probe_options = .{ .kvm_path = missing_kvm },
    });
    try std.testing.expect(std.meta.activeTag(result) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, result.refused, "KVM") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(std.testing.io, out, .{}));
}

test "run refuses a missing smolvm before creating the output directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(allocator, &tmp);
    const out = try std.fmt.allocPrint(allocator, "{s}/run", .{root});
    const kvm = try std.fmt.allocPrint(allocator, "{s}/kvm", .{root});
    {
        const file = try std.Io.Dir.createFileAbsolute(std.testing.io, kvm, .{});
        file.close(std.testing.io);
    }
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    try map.put("PATH", "");
    const result = try run(std.testing.io, allocator, state_paths.Env.fromMap(map), .{
        .scenario_path = "fixtures/lab/sched-tunable.scenario.json",
        .out = out,
        .probe_options = .{ .kvm_path = kvm },
    });
    try std.testing.expect(std.meta.activeTag(result) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, result.refused, "smolvm") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(std.testing.io, out, .{}));
}

test "createDirs makes nested absolute paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(allocator, &tmp);
    const nested = try std.fmt.allocPrint(allocator, "{s}/a/b/c", .{root});
    try createDirs(std.testing.io, &.{nested});
    try std.Io.Dir.accessAbsolute(std.testing.io, nested, .{});
}

test "marker parser accepts the XSPROF-OK sentinel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var markers = try Markers.parse(allocator, "XSPROF kernel=6.18.60\nXSPROF-OK\n");
    defer markers.map.deinit();
    try std.testing.expectEqualStrings("6.18.60", markers.get("kernel").?);
    try std.testing.expect(markers.get("ok") != null);
}

test "guest script keeps the restore trap quoting intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "fixtures/lab/sched-tunable.scenario.json",
        allocator,
        .limited(scenario_mod.max_scenario_bytes),
    );
    var diag: scenario_mod.Diag = .{};
    var scenario = try scenario_mod.parse(allocator, fixture, &diag);
    defer scenario.deinit();
    const script = try buildScript(allocator, scenario);
    try std.testing.expect(std.mem.indexOf(u8, script, "trap restore_all EXIT") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "printf '%s\\n' \"$before0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "trap 'printf") == null);
    try std.testing.expect(std.mem.indexOf(u8, script, "echo XSPROF-OK") != null);
}
