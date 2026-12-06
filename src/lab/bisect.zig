//! `xsprof bisect`: find the commit that introduced a regression.
//!
//! Each probe checks out a commit in a disposable worktree, runs a build
//! command that must produce a scheduler artifact, then runs one `xsprof ab`
//! with that artifact as the candidate arm. PASS means good, FAIL means bad,
//! and anything else aborts the search rather than guessing.
//!
//! The search itself is a plain binary search over a linear commit list and is
//! separated from the build/run machinery so it can be tested without KVM.

const std = @import("std");
const ab = @import("ab.zig");
const decision = @import("decision.zig");
const json = @import("../core/json.zig");
const scenario_mod = @import("scenario.zig");

pub const schema_version = "xsprof/ab-bisect/v1";
pub const max_commits = 4096;

pub const Error = error{
    EmptyRange,
    NotAncestor,
    ArtifactMissing,
    BuildFailed,
    AbRefused,
    AbInconclusive,
};

/// One probe's verdict.
pub const Verdict = enum { good, bad };

pub const Step = struct {
    rev: []const u8,
    verdict: Verdict,
    decision: decision.Decision,
    p99_delta_pct: f64,
};

pub const Report = struct {
    first_bad: ?[]const u8,
    probed: []const Step,
};

/// What the search asks about one commit. `null` aborts the search: the probe
/// could not produce a verdict (build failed, run refused, inconclusive).
pub const Oracle = struct {
    context: *anyopaque,
    probeFn: *const fn (context: *anyopaque, index: usize) ?Verdict,

    pub fn probe(self: Oracle, index: usize) ?Verdict {
        return self.probeFn(self.context, index);
    }
};

/// Binary-search a linear commit list for the first commit that regresses.
///
/// `commits` is oldest-first and excludes the known-good commit, so index 0 is
/// the first commit after it. Returns the index of the first bad commit, or
/// null when every probe was good.
pub fn search(
    allocator: std.mem.Allocator,
    oracle: Oracle,
    commits: []const []const u8,
    steps: *std.ArrayList(Step),
) !?usize {
    if (commits.len == 0) return null;
    var low: usize = 0;
    var high: usize = commits.len; // exclusive, one past the last bad index
    while (low < high) {
        const middle = low + (high - low) / 2;
        const verdict = oracle.probe(middle) orelse return error.Aborted;
        const decision_value: decision.Decision = if (verdict == .bad) .fail else .pass;
        try steps.append(allocator, .{
            .rev = commits[middle],
            .verdict = verdict,
            .decision = decision_value,
            .p99_delta_pct = 0,
        });
        if (verdict == .bad) {
            high = middle;
        } else {
            low = middle + 1;
        }
    }
    return if (low >= commits.len) null else low;
}

/// `git rev-list --first-parent good..bad`, oldest first, plus the checks that
/// the range is linear and the range endpoints are real commits.
pub fn collectRange(
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: []const u8,
    good: []const u8,
    bad: []const u8,
) ![][]const u8 {
    const out = try runGit(io, allocator, repo, &.{ "rev-list", "--reverse", "--first-parent", try std.fmt.allocPrint(allocator, "{s}..{s}", .{ good, bad }) });
    defer {
        for (out.lines) |line| allocator.free(line);
        allocator.free(out.lines);
    }
    if (out.lines.len == 0) return error.EmptyRange;
    if (out.lines.len > max_commits) return error.EmptyRange;
    if (out.merge_count != 0) return error.NotAncestor;
    const commits = try allocator.alloc([]const u8, out.lines.len);
    for (out.lines, 0..) |line, index| commits[index] = try allocator.dupe(u8, line);
    return commits;
}

const GitOutput = struct {
    lines: [][]const u8,
    merge_count: usize,
};

fn runGit(
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: []const u8,
    args: []const []const u8,
) !GitOutput {
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    try argv.append(allocator, "-C");
    try argv.append(allocator, repo);
    try argv.appendSlice(allocator, args);
    var child = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer {
        allocator.free(child.stdout);
        allocator.free(child.stderr);
    }
    if (!child.term.success()) return error.BuildFailed;
    var lines = std.ArrayList([]const u8).empty;
    var it = std.mem.splitScalar(u8, child.stdout, '\n');
    var merges: usize = 0;
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        // `--first-parent` still lists merge commits themselves; a range that
        // contains one is not linear enough to bisect a build over.
        if (try isMerge(io, allocator, repo, trimmed)) merges += 1;
        try lines.append(allocator, try allocator.dupe(u8, trimmed));
    }
    return .{ .lines = try lines.toOwnedSlice(allocator), .merge_count = merges };
}

fn isMerge(io: std.Io, allocator: std.mem.Allocator, repo: []const u8, rev: []const u8) !bool {
    var child = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "-C", repo, "rev-list", "--parents", "-n", "1", rev },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer {
        allocator.free(child.stdout);
        allocator.free(child.stderr);
    }
    if (!child.term.success()) return false;
    var it = std.mem.tokenizeAny(u8, child.stdout, " \t\r\n");
    var parents: usize = 0;
    while (it.next()) |_| parents += 1;
    return parents > 2;
}

/// Canonical `xsprof/ab-bisect/v1` document.
pub fn write(w: *std.Io.Writer, report: Report, good: []const u8, bad: []const u8) !void {
    var step_values = try std.heap.smp_allocator.alloc(json.Value, report.probed.len);
    defer std.heap.smp_allocator.free(step_values);
    var step_entries = try std.heap.smp_allocator.alloc([4]json.Entry, report.probed.len);
    defer std.heap.smp_allocator.free(step_entries);
    for (report.probed, 0..) |step, index| {
        step_entries[index] = .{
            .{ .key = "decision", .value = .{ .string = step.decision.upper() } },
            .{ .key = "rev", .value = .{ .string = step.rev } },
            .{ .key = "verdict", .value = .{ .string = @tagName(step.verdict) } },
            .{ .key = "wakeup_p99_pct", .value = .{ .float = step.p99_delta_pct } },
        };
        step_values[index] = .{ .object = &step_entries[index] };
    }
    try json.write(w, .{ .object = &.{
        .{ .key = "bad", .value = .{ .string = bad } },
        .{ .key = "first_bad", .value = if (report.first_bad) |rev| .{ .string = rev } else .nul },
        .{ .key = "good", .value = .{ .string = good } },
        .{ .key = "probes", .value = .{ .array = step_values } },
        .{ .key = "schema", .value = .{ .string = schema_version } },
    } });
    try w.writeByte('\n');
}

const testing = std.testing;

const Table = struct {
    first_bad: ?usize,

    fn probeOpaque(context: *anyopaque, index: usize) ?Verdict {
        const self: *const Table = @ptrCast(@alignCast(context));
        const boundary = self.first_bad orelse return .good;
        return if (index >= boundary) .bad else .good;
    }

    fn oracle(self: *const Table) Oracle {
        return .{ .context = @ptrCast(@constCast(self)), .probeFn = probeOpaque };
    }
};

const AbortingTable = struct {
    abort_at: usize,

    fn probeOpaque(context: *anyopaque, index: usize) ?Verdict {
        const self: *const AbortingTable = @ptrCast(@alignCast(context));
        if (index >= self.abort_at) return null;
        return .good;
    }

    fn oracle(self: *const AbortingTable) Oracle {
        return .{ .context = @ptrCast(@constCast(self)), .probeFn = probeOpaque };
    }
};

fn commitList(allocator: std.mem.Allocator, count: usize) ![][]const u8 {
    const commits = try allocator.alloc([]const u8, count);
    for (commits, 0..) |*slot, index| slot.* = try std.fmt.allocPrint(allocator, "c{d}", .{index});
    return commits;
}

test "binary search finds the first bad commit in logarithmic probes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const commits = try commitList(allocator, 16);
    var steps = std.ArrayList(Step).empty;
    const table = Table{ .first_bad = 11 };
    const found = try search(allocator, table.oracle(), commits, &steps);
    try testing.expectEqual(@as(?usize, 11), found);
    try testing.expect(steps.items.len <= 5);
    try testing.expectEqualStrings("c11", commits[found.?]);
}

test "a fully good range reports no regression" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const commits = try commitList(allocator, 8);
    var steps = std.ArrayList(Step).empty;
    const table = Table{ .first_bad = null };
    try testing.expectEqual(@as(?usize, null), try search(allocator, table.oracle(), commits, &steps));
}

test "the first commit after good is found in one probe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const commits = try commitList(allocator, 1);
    var steps = std.ArrayList(Step).empty;
    const table = Table{ .first_bad = 0 };
    try testing.expectEqual(@as(?usize, 0), try search(allocator, table.oracle(), commits, &steps));
}

test "an empty range has nothing to probe" {
    var steps = std.ArrayList(Step).empty;
    const table = Table{ .first_bad = 0 };
    try testing.expectEqual(@as(?usize, null), try search(testing.allocator, table.oracle(), &.{}, &steps));
}

test "a probe that cannot decide aborts instead of guessing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const commits = try commitList(allocator, 8);
    var steps = std.ArrayList(Step).empty;
    const table = AbortingTable{ .abort_at = 0 };
    try testing.expectError(error.Aborted, search(allocator, table.oracle(), commits, &steps));
}
