//! Shared lab workspace and process plumbing.
//!
//! Both `lab run` and `lab ab` create the same isolated layout under
//! `DIR/.lab/` (state, home, tmp, lib, share), mount the same guest agent, and
//! must delete every machine on every path. These helpers live here so the two
//! orchestrators cannot drift: path handling, the bounded failure line, the
//! libkrunfw link directory, and best-effort stop/delete.

const std = @import("std");
const backend = @import("backend.zig");
const scenario_mod = @import("scenario.zig");
const smolvm = @import("smolvm.zig");

pub fn absolutePath(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    const cwd = try std.process.currentPathAlloc(io, allocator);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, path });
}

/// Create one absolute directory, creating its parents first. The lab paths are
/// absolute, and `Dir.createDirPath` on the cwd is not defined for absolute
/// paths, so walk the tree with the absolute API.
pub fn ensureDirAbsolute(io: std.Io, path: []const u8) !void {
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

pub fn createDirs(io: std.Io, paths: []const []const u8) !void {
    for (paths) |path| try ensureDirAbsolute(io, path);
}

pub fn join(allocator: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, name });
}

/// The informative part of a failed guest command. A Zig error return trace
/// ends with "(empty stack trace)", so the first `error:` line plus the frame
/// that follows it are more useful than the tail. Bounded to 320 bytes.
pub fn failureDetail(stderr: []const u8, stdout: []const u8) []const u8 {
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

pub fn hasTracepoint(scenario: scenario_mod.Scenario, name: []const u8) bool {
    for (scenario.tracepoints) |tracepoint| {
        if (std.mem.eql(u8, tracepoint, name)) return true;
    }
    return false;
}

/// Turn a sysctl key (`kernel.sched_migration_cost_ns`) into its /proc path.
pub fn sysctlPath(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(allocator, "/proc/sys/");
    for (key) |c| try out.append(allocator, if (c == '.') '/' else c);
    return out.toOwnedSlice(allocator);
}

pub fn copyFile(io: std.Io, source: []const u8, dest: []const u8, executable: bool) !void {
    try std.Io.Dir.copyFileAbsolute(source, dest, io, .{});
    if (executable) {
        const file = try std.Io.Dir.openFileAbsolute(io, dest, .{});
        defer file.close(io);
        try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
    }
}

pub fn assembleLibDir(io: std.Io, allocator: std.mem.Allocator, backend_info: backend.Backend, lib_dir: []const u8) !void {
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

/// Stop then delete one machine, best effort. Every refusal path calls this for
/// the child (if any) and the source; a missing machine is not an error.
pub fn stopAndDelete(io: std.Io, allocator: std.mem.Allocator, machine: *const smolvm.Machine, env: *const std.process.Environ.Map) void {
    if (smolvm.run(io, allocator, env, smolvm.stopArgv(allocator, machine) catch return)) |outcome| {
        var out = outcome;
        out.deinit(allocator);
    } else |_| {}
    if (smolvm.run(io, allocator, env, smolvm.deleteArgv(allocator, machine) catch return)) |outcome| {
        var out = outcome;
        out.deinit(allocator);
    } else |_| {}
}

/// Streaming sha256 of a file, hex lowercase. Windows can be large, so this
/// never loads the file into memory.
pub fn sha256File(io: std.Io, path: []const u8) ![64]u8 {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var file_buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &file_buffer);
    var chunk: [64 * 1024]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const count = try reader.interface.readSliceShort(&chunk);
        if (count == 0) break;
        hasher.update(chunk[0..count]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

test "sha256File matches a known vector" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/abc", .{buffer[0..len]});
    defer std.testing.allocator.free(path);
    {
        const file = try std.Io.Dir.createFileAbsolute(std.testing.io, path, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "abc");
    }
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &try sha256File(std.testing.io, path),
    );
}
