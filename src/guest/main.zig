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
        \\usage: xsprof-guest record --duration N --output PATH [--wakeups] [--migrations]
        \\Record one bounded sched window as canonical NDJSON inside the lab VM.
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
    if (!std.mem.eql(u8, args[1], "record")) fail("expected `record` (the only M0 command)");

    var duration_s: ?u32 = null;
    var output: ?[]const u8 = null;
    var wakeups = false;
    var migrations = false;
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
