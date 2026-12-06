//! xsprof-guest: the optional A/B capture agent.
//!
//! Built for x86_64-linux-musl (static) and mounted into each A/B arm's VM
//! when the scenario declares `capture`. It reuses the recorder's capture and
//! event modules; its one command streams a bounded sched window as canonical
//! `xsprof/event/v1` NDJSON:
//!
//!   xsprof-guest record --duration N --output PATH
//!
//! The agent runs as root inside the lab VM only. It never mutates the host.

const std = @import("std");
const event = @import("../core/event.zig");
const json = @import("../core/json.zig");
const sched_ext = @import("../core/sched_ext_state.zig");
const recording = @import("../capture/recording.zig");

const Writer = std.Io.Writer;

const Sink = struct {
    file_writer: *std.Io.File.Writer,
    events: u64 = 0,

    pub fn emit(self: *Sink, entry: event.RawEvent) !void {
        try event.writeJson(&self.file_writer.interface, entry);
        try self.file_writer.interface.writeByte('\n');
        self.events += 1;
    }
};

fn usage(w: *Writer) void {
    w.writeAll(
        \\usage: xsprof-guest record --duration N --output PATH [--wakeups] [--migrations] [--wait]
        \\       xsprof-guest scheduler-state --output PATH [--wait-enabled]
        \\           [--require-no-reject] [--timeout-ms N]
        \\Record one bounded sched window, or verify the guest's sched_ext state.
        \\
    ) catch {};
}

fn fail(message: []const u8) noreturn {
    std.debug.print("xsprof-guest: {s}\n", .{message});
    std.process.exit(1);
}

pub fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        var buffer: [512]u8 = undefined;
        var w = Writer.fixed(&buffer);
        usage(&w);
        std.debug.print("{s}", .{w.buffered()});
        std.process.exit(2);
    }
    if (std.mem.eql(u8, args[1], "help") or std.mem.eql(u8, args[1], "--help")) {
        var buffer: [512]u8 = undefined;
        var w = Writer.fixed(&buffer);
        usage(&w);
        var out_buffer: [512]u8 = undefined;
        var out = std.Io.File.Writer.init(.stdout(), init.io, &out_buffer);
        try out.interface.writeAll(w.buffered());
        try out.interface.flush();
        return;
    }
    if (std.mem.eql(u8, args[1], "scheduler-state")) return schedulerState(init, args);
    if (!std.mem.eql(u8, args[1], "record")) fail("expected `record` or `scheduler-state`");

    var duration_s: ?u32 = null;
    var output: ?[]const u8 = null;
    var wakeups = false;
    var migrations = false;
    var waits = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--duration")) {
            if (i + 1 >= args.len) fail("--duration requires seconds");
            i += 1;
            duration_s = std.fmt.parseInt(u32, args[i], 10) catch fail("--duration must be an integer");
        } else if (std.mem.eql(u8, args[i], "--output")) {
            if (i + 1 >= args.len) fail("--output requires a path");
            i += 1;
            output = args[i];
        } else if (std.mem.eql(u8, args[i], "--wakeups")) {
            wakeups = true;
        } else if (std.mem.eql(u8, args[i], "--migrations")) {
            migrations = true;
        } else if (std.mem.eql(u8, args[i], "--wait")) {
            waits = true;
        } else {
            fail("unknown record option");
        }
    }
    const seconds = duration_s orelse fail("record requires --duration");
    if (seconds == 0 or seconds > 3600) fail("--duration must be 1..3600 seconds");
    const path = output orelse fail("record requires --output");

    const file = if (path.len != 0 and path[0] == '/')
        std.Io.Dir.createFileAbsolute(init.io, path, .{ .truncate = true }) catch fail("cannot create output")
    else
        std.Io.Dir.cwd().createFile(init.io, path, .{ .truncate = true }) catch fail("cannot create output");
    defer file.close(init.io);

    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = file.writer(init.io, &buffer);
    var sink = Sink{ .file_writer = &file_writer };
    const duration_ms = seconds * 1000;
    const options: recording.Options = .{
        .wakeups = wakeups,
        .migrations = migrations,
        .waits = waits,
        .faults = false,
    };
    const result = recording.recordStream(init.io, init.gpa, duration_ms, options, &sink) catch |err| {
        std.debug.print("xsprof-guest: record failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    try file_writer.interface.flush();
    if (result.state != .READY and result.state != .DEGRADED) {
        std.debug.print("xsprof-guest: record refused: {s} {s}\n", .{ @tagName(result.state), result.reason });
        std.process.exit(1);
    }
    var count_buffer: [256]u8 = undefined;
    var count_writer = Writer.fixed(&count_buffer);
    try count_writer.print("xsprof-guest: events={d} lost={d} state={s}\n", .{ sink.events, result.lost, @tagName(result.state) });
    var out_buffer: [256]u8 = undefined;
    var out = std.Io.File.Writer.init(.stdout(), init.io, &out_buffer);
    try out.interface.writeAll(count_writer.buffered());
    try out.interface.flush();
}

const sched_ext_state_path = "/sys/kernel/sched_ext/state";
const sched_ext_rejected_path = "/sys/kernel/sched_ext/nr_rejected";
const max_state_bytes = 4096;

fn readBounded(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var buffer: [1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const text = reader.interface.allocRemaining(allocator, .limited(max_state_bytes)) catch return null;
    return std.mem.trim(u8, text, " \t\r\n");
}

const SchedExt = struct {
    state: sched_ext.State,
    nr_rejected: ?u64,

    fn enabled(self: SchedExt) bool {
        return self.state.isEnabled();
    }

    fn healthy(self: SchedExt) bool {
        return sched_ext.healthy(self.state, self.nr_rejected);
    }
};

fn probeSchedExt(io: std.Io, allocator: std.mem.Allocator) ?SchedExt {
    const state_text = readBounded(io, allocator, sched_ext_state_path) orelse return null;
    const rejected_text = readBounded(io, allocator, sched_ext_rejected_path);
    return .{
        .state = sched_ext.State.fromText(state_text),
        .nr_rejected = if (rejected_text) |text| sched_ext.parseRejected(text) else null,
    };
}

/// `scheduler-state`: verify the guest's sched_ext state and write it as
/// canonical JSON. The host never issues a BPF syscall; the scheduler binary is
/// started by the guest's own shell and this command only observes sysfs.
///
/// Exit codes: 46 when a required state was not reached within the timeout.
fn schedulerState(init: std.process.Init, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    var output: ?[]const u8 = null;
    var wait_enabled = false;
    var require_no_reject = false;
    var timeout_ms: u64 = 5_000;
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--output")) {
            if (index + 1 >= args.len) fail("--output requires a path");
            index += 1;
            output = args[index];
        } else if (std.mem.eql(u8, args[index], "--wait-enabled")) {
            wait_enabled = true;
        } else if (std.mem.eql(u8, args[index], "--require-no-reject")) {
            require_no_reject = true;
        } else if (std.mem.eql(u8, args[index], "--timeout-ms")) {
            if (index + 1 >= args.len) fail("--timeout-ms requires a number");
            index += 1;
            timeout_ms = std.fmt.parseInt(u64, args[index], 10) catch fail("--timeout-ms must be an integer");
            if (timeout_ms == 0 or timeout_ms > 60_000) fail("--timeout-ms must be 1..60000");
        } else {
            fail("unknown scheduler-state option");
        }
    }
    const path = output orelse fail("scheduler-state requires --output");

    var waited_ms: u64 = 0;
    var observed: ?SchedExt = probeSchedExt(init.io, arena);
    while (wait_enabled) {
        if (observed) |current| {
            if (current.enabled()) break;
        }
        if (waited_ms >= timeout_ms) break;
        const step: u64 = 20;
        std.Io.sleep(init.io, std.Io.Duration.fromMilliseconds(@intCast(step)), .awake) catch {};
        waited_ms += step;
        observed = probeSchedExt(init.io, arena);
    }

    const state = observed orelse {
        std.debug.print("xsprof-guest: sched_ext is not available in this kernel\n", .{});
        std.process.exit(46);
    };

    const file = if (path.len != 0 and path[0] == '/')
        try std.Io.Dir.createFileAbsolute(init.io, path, .{ .truncate = true })
    else
        try std.Io.Dir.cwd().createFile(init.io, path, .{ .truncate = true });
    defer file.close(init.io);
    var buffer: [16 * 1024]u8 = undefined;
    var file_writer = file.writer(init.io, &buffer);
    try json.write(&file_writer.interface, .{ .object = &.{
        .{ .key = "enabled", .value = .{ .boolean = state.enabled() } },
        .{ .key = "nr_rejected", .value = if (state.nr_rejected) |count| .{ .unsigned = count } else .nul },
        .{ .key = "state", .value = .{ .string = state.state.text() } },
    } });
    try file_writer.interface.writeByte('\n');
    try file_writer.interface.flush();

    if (wait_enabled and !state.enabled()) {
        std.debug.print("xsprof-guest: sched_ext did not reach enabled (state={s})\n", .{state.state.text()});
        std.process.exit(46);
    }
    if (require_no_reject) {
        if (!state.enabled()) {
            std.debug.print("xsprof-guest: sched_ext is no longer enabled (state={s})\n", .{state.state.text()});
            std.process.exit(46);
        }
        if (state.nr_rejected) |count| {
            if (count != 0) {
                std.debug.print("xsprof-guest: the scheduler ejected {d} task(s)\n", .{count});
                std.process.exit(46);
            }
        }
    }
}
