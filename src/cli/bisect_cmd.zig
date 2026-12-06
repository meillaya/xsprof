//! `xsprof bisect`: binary-search a commit range for the change that
//! introduced a scheduler regression.
//!
//! Every probe is a real two-arm run in microVMs: the scenario's candidate arm
//! is pointed at the artifact the build command produced for that commit, and
//! the baseline arm stays on the same kernel. PASS means the commit is good,
//! FAIL means bad, and INCONCLUSIVE/REFUSE aborts the search instead of
//! guessing.

const std = @import("std");
const ab = @import("../lab/ab.zig");
const bisect = @import("../lab/bisect.zig");
const common = @import("../lab/common.zig");
const scenario_mod = @import("../lab/scenario.zig");
const Exit = @import("exit.zig").Exit;

const usage =
    \\xsprof bisect --scenario S --out DIR --repo DIR --good REV --bad REV
    \\              --build CMD --artifact PATH [--runs N]
    \\Search a linear commit range for the first commit that regresses S.
    \\Each probe checks out a commit, runs CMD with the repo as cwd, expects the
    \\artifact at PATH (relative to the repo), and runs one `xsprof ab` with it
    \\as the candidate arm. S must not already declare a scheduler_artifact.
    \\Writes DIR/bisect.json and DIR/report.md; probe evidence stays in DIR/.
    \\
    \\Exit codes: 0 first bad commit found, 1 no regression in range,
    \\            2 usage, 3 a probe was inconclusive or refused, 4 cannot bisect.
    \\Environment: XSPROF_SMOLVM, XSPROF_GUEST_BIN, XSPROF_WORKLOAD_BIN.
    \\
;

fn writeErr(io: std.Io, message: []const u8) void {
    var buffer: [8192]u8 = undefined;
    var err = std.Io.File.Writer.init(.stderr(), io, &buffer);
    err.interface.writeAll(message) catch {};
    err.interface.flush() catch {};
}

const Options = struct {
    scenario: []const u8 = "",
    out: []const u8 = "",
    repo: []const u8 = "",
    good: []const u8 = "",
    bad: []const u8 = "",
    build_cmd: []const u8 = "",
    artifact: []const u8 = "",
    runs: ?u32 = null,
};

fn parseOptions(allocator: std.mem.Allocator, args: []const []const u8) !?Options {
    var opts: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return null;
        if (std.mem.eql(u8, arg, "--runs")) {
            if (index + 1 >= args.len) return error.Usage;
            index += 1;
            opts.runs = std.fmt.parseInt(u32, args[index], 10) catch return error.Usage;
            continue;
        }
        const target: *[]const u8 = if (std.mem.eql(u8, arg, "--scenario"))
            &opts.scenario
        else if (std.mem.eql(u8, arg, "--out"))
            &opts.out
        else if (std.mem.eql(u8, arg, "--repo"))
            &opts.repo
        else if (std.mem.eql(u8, arg, "--good"))
            &opts.good
        else if (std.mem.eql(u8, arg, "--bad"))
            &opts.bad
        else if (std.mem.eql(u8, arg, "--build"))
            &opts.build_cmd
        else if (std.mem.eql(u8, arg, "--artifact"))
            &opts.artifact
        else
            return error.Usage;
        if (index + 1 >= args.len) return error.Usage;
        index += 1;
        target.* = try allocator.dupe(u8, args[index]);
    }
    if (opts.scenario.len == 0 or opts.out.len == 0 or opts.repo.len == 0) return error.Usage;
    if (opts.good.len == 0 or opts.bad.len == 0) return error.Usage;
    if (opts.build_cmd.len == 0 or opts.artifact.len == 0) return error.Usage;
    return opts;
}

const State = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    opts: Options,
    scenario_text: []const u8,
    repo_abs: []const u8,
    commits: []const []const u8 = &.{},
    aborted: ?[]const u8 = null,
    context: []const u8 = "",

    fn abort(self: *State, reason: []const u8, detail: []const u8) void {
        if (self.aborted != null) return;
        self.aborted = reason;
        self.context = detail;
    }
};

fn runBuild(state: *State, rev: []const u8) bool {
    const command = std.fmt.allocPrint(
        state.allocator,
        "cd {s} && git checkout --detach {s} >/dev/null 2>&1 && {s}",
        .{ state.repo_abs, rev, state.opts.build_cmd },
    ) catch return false;
    var child = std.process.run(state.allocator, state.io, .{
        .argv = &.{ "sh", "-c", command },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    }) catch {
        state.abort("build", "the build command could not be started");
        return false;
    };
    defer {
        state.allocator.free(child.stdout);
        state.allocator.free(child.stderr);
    }
    if (!child.term.success()) {
        const detail = std.mem.trim(u8, child.stderr, " \t\r\n");
        state.abort("build", state.allocator.dupe(u8, detail) catch "the build command failed");
        return false;
    }
    return true;
}

fn probeOpaque(context: *anyopaque, index: usize) ?bisect.Verdict {
    const state: *State = @ptrCast(@alignCast(context));
    return probe(state, index);
}

fn probe(state: *State, index: usize) ?bisect.Verdict {
    const rev = state.commits[index];
    if (!runBuild(state, rev)) return null;

    const artifact = std.fmt.allocPrint(state.allocator, "{s}/{s}", .{ state.repo_abs, state.opts.artifact }) catch return null;
    std.Io.Dir.accessAbsolute(state.io, artifact, .{}) catch {
        state.abort("artifact", std.fmt.allocPrint(state.allocator, "no artifact at {s}", .{artifact}) catch "artifact missing");
        return null;
    };

    var diag: scenario_mod.Diag = .{};
    var scenario = scenario_mod.parse(state.allocator, state.scenario_text, &diag) catch {
        state.abort("scenario", state.allocator.dupe(u8, diag.message()) catch "scenario rejected");
        return null;
    };
    defer scenario.deinit();
    scenario.candidate.scheduler_artifact = artifact;
    if (state.opts.runs) |runs| scenario.runs = @min(runs, scenario_mod.max_runs);

    const step_dir = std.fmt.allocPrint(state.allocator, "{s}/step-{d}", .{ state.opts.out, index }) catch return null;
    const scenario_path = std.fmt.allocPrint(state.allocator, "{s}/scenario.json", .{step_dir}) catch return null;
    common.createDirs(state.io, &.{step_dir}) catch {
        state.abort("output", "cannot create the step directory");
        return null;
    };
    {
        var text = std.Io.Writer.Allocating.init(state.allocator);
        defer text.deinit();
        scenario_mod.writeCanonical(&text.writer, scenario) catch return null;
        const file = std.Io.Dir.createFileAbsolute(state.io, scenario_path, .{ .truncate = true }) catch return null;
        defer file.close(state.io);
        file.writeStreamingAll(state.io, text.written()) catch return null;
    }

    // ab refuses an existing output directory, so the scenario lives beside the
    // evidence rather than inside a directory ab must create itself.
    const evidence_dir = std.fmt.allocPrint(state.allocator, "{s}/evidence", .{step_dir}) catch return null;
    const result = ab.run(state.io, state.allocator, state.env, .{ .scenario_path = scenario_path, .out = evidence_dir }) catch {
        state.abort("ab", "the A/B run failed");
        return null;
    };
    switch (result) {
        .refused => |reason| {
            state.abort("refused", reason);
            return null;
        },
        .ok => |summary| switch (summary.decision) {
            .pass => return .good,
            .fail => return .bad,
            .inconclusive => {
                state.abort("inconclusive", if (summary.reasons.len != 0) summary.reasons[0] else "the run was inconclusive");
                return null;
            },
        },
    }
}

fn writeReport(io: std.Io, allocator: std.mem.Allocator, state: *State, report: bisect.Report) !void {
    {
        var text = std.Io.Writer.Allocating.init(allocator);
        defer text.deinit();
        try bisect.write(&text.writer, report, state.opts.good, state.opts.bad);
        const path = try std.fmt.allocPrint(allocator, "{s}/bisect.json", .{state.opts.out});
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, text.written());
    }
    {
        var text = std.Io.Writer.Allocating.init(allocator);
        defer text.deinit();
        const w = &text.writer;
        try w.print("# xsprof bisect\n\nRange: `{s}` (good) .. `{s}` (bad)\n\n", .{ state.opts.good, state.opts.bad });
        if (report.first_bad) |rev| {
            try w.print("First bad commit: `{s}`\n\n", .{rev});
        } else {
            try w.writeAll("No commit in the range regressed the scenario.\n\n");
        }
        try w.writeAll("| probe | commit | verdict | decision |\n|:---|---:|:---|:---|\n");
        for (report.probed, 0..) |step, index| {
            try w.print("| {d} | `{s}` | {s} | {s} |\n", .{ index, step.rev, @tagName(step.verdict), step.decision.upper() });
        }
        if (state.aborted) |reason| {
            try w.print("\nAborted: {s} — {s}\n", .{ reason, state.context });
        }
        const path = try std.fmt.allocPrint(allocator, "{s}/report.md", .{state.opts.out});
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, text.written());
    }
}

pub fn cmd(io: std.Io, allocator: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const []const u8) !u8 {
    const parsed = parseOptions(allocator, args) catch {
        writeErr(io, "xsprof: bisect arguments are incomplete or unknown\n\n");
        writeErr(io, usage);
        return Exit.usage.code();
    };
    const opts = parsed orelse {
        var buffer: [4096]u8 = undefined;
        var out = std.Io.File.Writer.init(.stdout(), io, &buffer);
        try out.interface.writeAll(usage);
        try out.interface.flush();
        return Exit.pass.code();
    };

    var state = State{ .io = io, .allocator = allocator, .env = env, .opts = opts, .scenario_text = "", .repo_abs = "" };

    const repo_abs = common.absolutePath(io, allocator, opts.repo) catch {
        writeErr(io, "xsprof: the repository path cannot be resolved\n");
        return Exit.refuse.code();
    };
    state.repo_abs = repo_abs;

    const scenario_text = std.Io.Dir.cwd().readFileAlloc(io, opts.scenario, allocator, .limited(scenario_mod.max_scenario_bytes)) catch {
        writeErr(io, "xsprof: the scenario cannot be read\n");
        return Exit.refuse.code();
    };
    state.scenario_text = scenario_text;

    // The candidate arm's scheduler is the thing under test: a scenario that
    // already pins one would silently probe the same artifact every step.
    var diag: scenario_mod.Diag = .{};
    var template = scenario_mod.parse(allocator, scenario_text, &diag) catch {
        writeErr(io, "xsprof: the scenario is invalid\n");
        return Exit.refuse.code();
    };
    defer template.deinit();
    if (template.candidate.scheduler_artifact != null) {
        writeErr(io, "xsprof: the scenario already declares candidate.scheduler_artifact; remove it and pass --artifact\n");
        return Exit.refuse.code();
    }

    const commits = bisect.collectRange(io, allocator, repo_abs, opts.good, opts.bad) catch |err| {
        writeErr(io, switch (err) {
            error.EmptyRange => "xsprof: the range contains no commits\n",
            error.NotAncestor => "xsprof: the range is not linear (merge commits present); bisect needs a linear range\n",
            else => "xsprof: git could not enumerate the range\n",
        });
        return Exit.refuse.code();
    };
    state.commits = commits;

    common.createDirs(io, &.{opts.out}) catch {
        writeErr(io, "xsprof: the output directory cannot be created\n");
        return Exit.refuse.code();
    };

    var steps = std.ArrayList(bisect.Step).empty;
    const found = bisect.search(allocator, .{ .context = @ptrCast(&state), .probeFn = probeOpaque }, commits, &steps) catch {
        const report = bisect.Report{ .first_bad = null, .probed = steps.items };
        writeReport(io, allocator, &state, report) catch {};
        if (state.aborted) |reason| {
            var buffer: [1024]u8 = undefined;
            var w = std.Io.Writer.fixed(&buffer);
            w.print("xsprof: bisect aborted ({s}): {s}\n", .{ reason, state.context }) catch {};
            writeErr(io, w.buffered());
        }
        return if (state.aborted == null) Exit.inconclusive.code() else Exit.refuse.code();
    };

    const report = bisect.Report{
        .first_bad = if (found) |index| commits[index] else null,
        .probed = steps.items,
    };
    writeReport(io, allocator, &state, report) catch {
        writeErr(io, "xsprof: the bisect evidence could not be written\n");
        return Exit.refuse.code();
    };

    var buffer: [512]u8 = undefined;
    var out = std.Io.File.Writer.init(.stdout(), io, &buffer);
    if (report.first_bad) |rev| {
        try out.interface.print("xsprof bisect: first bad commit {s} ({d} probes)\n", .{ rev, steps.items.len });
        try out.interface.flush();
        return Exit.pass.code();
    }
    try out.interface.print("xsprof bisect: no regression in range ({d} probes)\n", .{steps.items.len});
    try out.interface.flush();
    return Exit.fail.code();
}
