//! End-to-end fake-smolvm tests for the two-arm A/B orchestrator.
//!
//! The fake drives the real `ab.run` path: create/start/exec/stop/delete for
//! each arm and run, a per-arm lib directory, workload JSON, guest markers,
//! evidence, decision, and cleanup. No VM or KVM is needed.

const std = @import("std");
const ab = @import("ab.zig");
const decision = @import("decision.zig");

const testing = std.testing;

const fake_smolvm =
    \\#!/bin/sh
    \\here=$(dirname "$0")
    \\if [ "$1" = "--version" ]; then echo "smolvm 1.38.3"; exit 0; fi
    \\state=$2
    \\cmd=$4
    \\name=""
    \\prev=""
    \\for arg in "$@"; do
    \\  if [ "$prev" = "--name" ]; then name=$arg; fi
    \\  prev=$arg
    \\done
    \\case "$cmd" in
    \\  create)
    \\    mkdir -p "$state"
    \\    share=""
    \\    for arg in "$@"; do
    \\      case "$arg" in
    \\        *:/share) share=${arg%:/share} ;;
    \\      esac
    \\    done
    \\    printf '%s' "$share" > "$state/share"
    \\    kernel=$(ls "$SMOLVM_LIB_DIR" | grep '^libkrunfw' | head -n 1)
    \\    cat "$SMOLVM_LIB_DIR/$kernel" > "$state/kernel.txt"
    \\    printf 'create %s\n' "$name" >> "$here/calls.log"
    \\    ;;
    \\  start)
    \\    printf 'start %s\n' "$name" >> "$here/calls.log"
    \\    ;;
    \\  exec)
    \\    if [ -f "$here/fail-exec" ]; then
    \\      echo "xsprof-lab: workload failed: simulated" >&2
    \\      exit 1
    \\    fi
    \\    case "$name" in
    \\      *baseline*) arm=baseline; base=100 ;;
    \\      *) arm=candidate; base=103 ;;
    \\    esac
    \\    case "$name" in
    \\      *-r1-*) run=1 ;;
    \\      *-r2-*) run=2 ;;
    \\      *) run=3 ;;
    \\    esac
    \\    case "$run" in
    \\      1) p99=$base ;;
    \\      2) p99=$((base + 2)) ;;
    \\      *) p99=$((base - 1)) ;;
    \\    esac
    \\    share=$(cat "$state/share")
    \\    printf '{"aggregate":{"elapsed_us":2000000,"max_us":300,"missed":0,"p50_us":10,"p999_us":200,"p99_us":%s,"samples":4000},"config":{"load_threads":0,"period_us":1000,"seconds":2,"threads":2,"warmup_seconds":0},"host_mutation":false,"schema":"xsprof/workload/v1","threads":[]}\n' "$p99" > "$share/workload.json"
    \\    printf 'XSPROF kernel=6.18.60-%s\nXSPROF cmdline=test\nXSPROF-OK\n' "$arm"
    \\    printf 'exec %s\n' "$name" >> "$here/calls.log"
    \\    ;;
    \\  stop|delete)
    \\    printf '%s %s\n' "$cmd" "$name" >> "$here/calls.log"
    \\    ;;
    \\esac
    \\exit 0
;

fn tmpPath(tmp: *testing.TmpDir, allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ buffer[0..len], name });
}

fn writeFile(path: []const u8, bytes: []const u8, executable: bool) !void {
    const file = try std.Io.Dir.createFileAbsolute(testing.io, path, .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, bytes);
    if (executable) try file.setPermissions(testing.io, std.Io.File.Permissions.fromMode(0o755));
}

const Fake = struct {
    root: []const u8,
    kvm: []const u8,
    baseline_kernel: []const u8,
    candidate_kernel: []const u8,
    env: *std.process.Environ.Map,
};

fn setupFake(allocator: std.mem.Allocator, tmp: *testing.TmpDir) !Fake {
    const root = try tmpPath(tmp, allocator, "root");
    try std.Io.Dir.createDirAbsolute(testing.io, root, .default_dir);
    const kvm = try std.fmt.allocPrint(allocator, "{s}/kvm", .{root});
    try writeFile(kvm, "", false);
    const baseline_kernel = try std.fmt.allocPrint(allocator, "{s}/baseline-kernel", .{root});
    const candidate_kernel = try std.fmt.allocPrint(allocator, "{s}/candidate-kernel", .{root});
    try writeFile(baseline_kernel, "baseline-kernel", false);
    try writeFile(candidate_kernel, "candidate-kernel", false);
    const smolvm = try std.fmt.allocPrint(allocator, "{s}/smolvm", .{root});
    try writeFile(smolvm, fake_smolvm, true);
    const guest = try std.fmt.allocPrint(allocator, "{s}/guest", .{root});
    const workload = try std.fmt.allocPrint(allocator, "{s}/workload", .{root});
    try writeFile(guest, "", true);
    try writeFile(workload, "", true);

    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    const path = std.process.Environ.getPosix(testing.environ, "PATH") orelse "/usr/bin:/bin";
    try map.put("PATH", path);
    try map.put("XSPROF_SMOLVM", smolvm);
    try map.put("XSPROF_GUEST_BIN", guest);
    try map.put("XSPROF_WORKLOAD_BIN", workload);
    return .{ .root = root, .kvm = kvm, .baseline_kernel = baseline_kernel, .candidate_kernel = candidate_kernel, .env = map };
}

fn scenarioFile(allocator: std.mem.Allocator, fake: Fake, runs: u32, same_kernel: bool) ![]const u8 {
    const path = try std.fmt.allocPrint(allocator, "{s}/scenario.json", .{fake.root});
    const candidate = if (same_kernel) fake.baseline_kernel else fake.candidate_kernel;
    const text = try std.fmt.allocPrint(
        allocator,
        "{{\"baseline\":{{\"kernel_lib\":\"{s}\"}},\"candidate\":{{\"kernel_lib\":\"{s}\"}}," ++
            "\"decide\":{{\"missed_deadline_max\":0,\"wakeup_p99_max_regression_pct\":10}}," ++
            "\"runs\":{d},\"schema\":\"xsprof/ab-scenario/v1\"," ++
            "\"vm\":{{\"cpus\":2,\"image\":\"alpine\",\"memory_mib\":1024}}," ++
            "\"workload\":{{\"period_us\":1000,\"seconds\":2,\"threads\":2,\"warmup_seconds\":0}}}}",
        .{ fake.baseline_kernel, candidate, runs },
    );
    try writeFile(path, text, false);
    return path;
}

fn readAll(allocator: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(max));
}

test "ab runs two arms with distinct lib dirs and writes canonical evidence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fake = try setupFake(allocator, &tmp);
    const scenario_path = try scenarioFile(allocator, fake, 3, false);
    const out = try std.fmt.allocPrint(allocator, "{s}/out", .{fake.root});

    const result = try ab.run(testing.io, allocator, fake.env, .{
        .scenario_path = scenario_path,
        .out = out,
        .probe_options = .{ .kvm_path = fake.kvm },
        .name_tag = "test",
    });
    const summary = switch (result) {
        .ok => |value| value,
        .refused => |reason| {
            std.debug.print("ab refused: {s}\n", .{reason});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqual(decision.Decision.pass, summary.decision);
    try testing.expectEqual(@as(u64, 100), summary.baseline_p99_us);
    try testing.expectEqual(@as(u64, 103), summary.candidate_p99_us);

    for (1..4) |run_index| {
        for ([_][]const u8{ "baseline", "candidate" }) |role| {
            _ = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}/run-{d}/workload.json", .{ out, role, run_index }), 8192);
            _ = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}/run-{d}/guest.json", .{ out, role, run_index }), 8192);
        }
    }
    const evidence_text = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/lab/evidence.jsonl", .{out}), 16 * 1024);
    var lines = std.mem.splitScalar(u8, evidence_text, '\n');
    var row_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        const object = parsed.value.object;
        const expected_arm = if (row_count % 2 == 0) "baseline" else "candidate";
        try testing.expectEqualStrings(expected_arm, object.get("arm").?.string);
        try testing.expectEqual(@as(i64, @intCast(row_count / 2 + 1)), object.get("run").?.integer);
        row_count += 1;
    }
    try testing.expectEqual(@as(usize, 6), row_count);

    const compare_text = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/lab/compare.json", .{out}), 64 * 1024);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, compare_text, .{});
    try testing.expectEqualStrings("PASS", parsed.value.object.get("decision").?.string);
    try testing.expectEqualStrings("xsprof/ab-compare/v1", parsed.value.object.get("schema").?.string);
    const report = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/report.md", .{out}), 16 * 1024);
    try testing.expect(std.mem.indexOf(u8, report, "Decision: **PASS**") != null);

    const baseline_lib = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/.lab/baseline-run-1/state/kernel.txt", .{out}), 256);
    const candidate_lib = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/.lab/candidate-run-1/state/kernel.txt", .{out}), 256);
    try testing.expectEqualStrings("baseline-kernel", baseline_lib);
    try testing.expectEqualStrings("candidate-kernel", candidate_lib);

    const calls = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/calls.log", .{fake.root}), 8192);
    var counts = std.mem.zeroes([5]usize);
    var call_lines = std.mem.splitScalar(u8, calls, '\n');
    while (call_lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "create ")) counts[0] += 1;
        if (std.mem.startsWith(u8, line, "start ")) counts[1] += 1;
        if (std.mem.startsWith(u8, line, "exec ")) counts[2] += 1;
        if (std.mem.startsWith(u8, line, "stop ")) counts[3] += 1;
        if (std.mem.startsWith(u8, line, "delete ")) counts[4] += 1;
    }
    try testing.expectEqual(@as(usize, 6), counts[0]);
    try testing.expectEqual(@as(usize, 6), counts[1]);
    try testing.expectEqual(@as(usize, 6), counts[2]);
    try testing.expectEqual(@as(usize, 6), counts[3]);
    try testing.expectEqual(@as(usize, 6), counts[4]);
}

test "ab refuses a failed exec and still stops and deletes the machine" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fake = try setupFake(allocator, &tmp);
    try writeFile(try std.fmt.allocPrint(allocator, "{s}/fail-exec", .{fake.root}), "", false);
    const scenario_path = try scenarioFile(allocator, fake, 3, false);
    const out = try std.fmt.allocPrint(allocator, "{s}/out", .{fake.root});
    const result = try ab.run(testing.io, allocator, fake.env, .{
        .scenario_path = scenario_path,
        .out = out,
        .probe_options = .{ .kvm_path = fake.kvm },
        .name_tag = "test",
    });
    try testing.expect(std.meta.activeTag(result) == .refused);
    try testing.expect(std.mem.indexOf(u8, result.refused, "baseline arm failed") != null);
    try testing.expect(std.mem.indexOf(u8, result.refused, "simulated") != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(testing.io, try std.fmt.allocPrint(allocator, "{s}/lab/evidence.jsonl", .{out}), .{}));
    const calls = try readAll(allocator, try std.fmt.allocPrint(allocator, "{s}/calls.log", .{fake.root}), 8192);
    try testing.expect(std.mem.indexOf(u8, calls, "stop xsprof-ab-baseline-r1-test") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "delete xsprof-ab-baseline-r1-test") != null);
}

test "ab refuses identical arms before creating the output directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fake = try setupFake(allocator, &tmp);
    const scenario_path = try scenarioFile(allocator, fake, 2, true);
    const out = try std.fmt.allocPrint(allocator, "{s}/out", .{fake.root});
    const result = try ab.run(testing.io, allocator, fake.env, .{
        .scenario_path = scenario_path,
        .out = out,
        .probe_options = .{ .kvm_path = fake.kvm },
        .name_tag = "test",
    });
    try testing.expect(std.meta.activeTag(result) == .refused);
    try testing.expect(std.mem.indexOf(u8, result.refused, "identical") != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(testing.io, out, .{}));
}
