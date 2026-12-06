//! xsprof CLI: one product verb (`ab`), help, and version.
//!
//! Exit codes: 0 PASS, 1 FAIL, 2 usage, 3 INCONCLUSIVE, 4 REFUSE.

const std = @import("std");
const ab_cmd = @import("ab_cmd.zig");
const bisect_cmd = @import("bisect_cmd.zig");
const version = @import("../core/version.zig");
pub const Exit = @import("exit.zig").Exit;

pub const usage =
    \\xsprof — a reproducible two-arm A/B lab for Linux scheduling changes.
    \\
    \\usage:
    \\  xsprof ab SCENARIO --out DIR
    \\  xsprof bisect --scenario S --out DIR --repo DIR --good REV --bad REV
    \\                 --build CMD --artifact PATH [--runs N]
    \\  xsprof help
    \\  xsprof version
    \\
    \\ab boots one baseline and one candidate microVM per run, each against its
    \\own kernel library (libkrunfw), interleaves the runs, and measures
    \\periodic wake-to-run latency and missed deadlines from inside the guest.
    \\It writes canonical per-run evidence, a compare document with a baseline
    \\noise floor, and a PASS / FAIL / INCONCLUSIVE decision.
    \\
    \\Exit codes: 0 PASS, 1 FAIL, 2 usage, 3 INCONCLUSIVE, 4 REFUSE.
    \\Environment: XSPROF_SMOLVM, XSPROF_GUEST_BIN, XSPROF_WORKLOAD_BIN.
    \\
;

fn writeHelp(io: std.Io) !void {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.Writer.init(.stdout(), io, &buffer);
    try out.interface.writeAll(usage);
    try out.interface.flush();
}

fn writeVersion(io: std.Io) !void {
    var buffer: [256]u8 = undefined;
    var out = std.Io.File.Writer.init(.stdout(), io, &buffer);
    try out.interface.writeAll(version.line());
    try out.interface.flush();
}

pub fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        try writeHelp(init.io);
        return Exit.usage.code();
    }
    const verb = args[1];
    if (std.mem.eql(u8, verb, "help") or std.mem.eql(u8, verb, "--help") or std.mem.eql(u8, verb, "-h")) {
        try writeHelp(init.io);
        return Exit.pass.code();
    }
    if (std.mem.eql(u8, verb, "version") or std.mem.eql(u8, verb, "--version")) {
        try writeVersion(init.io);
        return Exit.pass.code();
    }
    if (std.mem.eql(u8, verb, "ab")) {
        return ab_cmd.cmd(init.io, arena, init.environ_map, args[2..]);
    }
    if (std.mem.eql(u8, verb, "bisect")) {
        return bisect_cmd.cmd(init.io, arena, init.environ_map, args[2..]);
    }
    var buffer: [512]u8 = undefined;
    var err = std.Io.File.Writer.init(.stderr(), init.io, &buffer);
    try err.interface.print("xsprof: unknown command `{s}`\n\n", .{verb});
    try err.interface.writeAll(usage);
    try err.interface.flush();
    return Exit.usage.code();
}
