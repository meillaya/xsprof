//! Shared lab workspace and process plumbing.
//!
//! Both `lab run` and `lab ab` create the same isolated layout under
//! `DIR/.lab/` (state, home, tmp, lib, share), mount the same guest agent, and
//! must delete every machine on every path. These helpers live here so the two
//! orchestrators cannot drift: path handling, the bounded failure line, the
//! libkrunfw link directory, and best-effort stop/delete. Everything the host
//! reads back from the guest-writable share goes through the verified
//! guest-file boundary below: final-component symlinks and other non-regular
//! files are refused, sizes are checked before and after open, and copies are
//! streamed into an exclusive 0600 destination under a hard byte cap.

const std = @import("std");
const builtin = @import("builtin");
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

/// Refusals specific to a guest-controlled path. IO errors keep their normal
/// names; callers can distinguish these from a missing file.
pub const GuestFileError = error{
    /// The path is not a regular file (symlink, FIFO, directory, device, ...).
    NotRegular,
    /// The listed or streamed size exceeds the caller's cap.
    FileTooBig,
    /// The opened inode/size/kind no longer matches the lstat (swap race).
    UnstableGuestFile,
};

const guest_chunk_bytes = 64 * 1024;

/// lstat without following the final component. A symlink is reported as
/// `.sym_link` and refused before any open, so the host never opens a guest
/// symlink target.
fn listGuestFile(io: std.Io, source: []const u8) !std.Io.File.Stat {
    const listed = try std.Io.Dir.cwd().statFile(io, source, .{ .follow_symlinks = false });
    if (listed.kind != .file) return error.NotRegular;
    return listed;
}

/// The opened descriptor must be the same regular file the lstat saw: same
/// kind, inode, and size. This closes the path swap between lstat and open.
fn sameGuestFile(listed: std.Io.File.Stat, opened: std.Io.File.Stat) bool {
    return listed.kind == .file and
        opened.kind == .file and
        listed.inode == opened.inode and
        listed.size == opened.size;
}

fn openVerifiedGuestFile(io: std.Io, source: []const u8, listed: std.Io.File.Stat) !std.Io.File {
    const file = try std.Io.Dir.openFileAbsolute(io, source, .{});
    errdefer file.close(io);
    if (!sameGuestFile(listed, try file.stat(io))) return error.UnstableGuestFile;
    return file;
}

/// Copy one guest-produced file to a host destination through the verified
/// boundary. The destination is created exclusively with mode 0600; the copy
/// is streamed and aborts (deleting the partial file) as soon as the byte
/// count exceeds `max_bytes`. Returns the number of bytes copied.
pub fn copyGuestFile(io: std.Io, source: []const u8, dest: []const u8, max_bytes: u64) !u64 {
    const listed = try listGuestFile(io, source);
    if (listed.size > max_bytes) return error.FileTooBig;
    const source_file = try openVerifiedGuestFile(io, source, listed);
    defer source_file.close(io);

    const dest_file = try std.Io.Dir.createFileAbsolute(io, dest, .{
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    errdefer {
        dest_file.close(io);
        std.Io.Dir.deleteFileAbsolute(io, dest) catch {};
    }

    var file_buffer: [guest_chunk_bytes]u8 = undefined;
    var reader = source_file.readerStreaming(io, &file_buffer);
    var chunk: [guest_chunk_bytes]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const count = try reader.interface.readSliceShort(&chunk);
        if (count == 0) break;
        const amount: u64 = @intCast(count);
        if (amount > max_bytes - total) return error.FileTooBig;
        try dest_file.writeStreamingAll(io, chunk[0..count]);
        total += amount;
    }
    dest_file.close(io);
    return total;
}

/// Read one guest-produced file into memory through the same verified
/// boundary and with the same byte cap. The caller owns the returned slice.
pub fn readGuestFileAlloc(io: std.Io, allocator: std.mem.Allocator, source: []const u8, max_bytes: u64) ![]u8 {
    const listed = try listGuestFile(io, source);
    if (listed.size > max_bytes) return error.FileTooBig;
    const file = try openVerifiedGuestFile(io, source, listed);
    defer file.close(io);

    var file_buffer: [guest_chunk_bytes]u8 = undefined;
    var reader = file.readerStreaming(io, &file_buffer);
    const limit: usize = @intCast(@min(max_bytes, @as(u64, std.math.maxInt(usize))));
    return reader.interface.allocRemaining(allocator, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => error.FileTooBig,
        else => |other| other,
    };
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

fn tmpPath(tmp: *std.testing.TmpDir, allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ buffer[0..len], name });
}

fn writeTestFile(path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(std.testing.io, path, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
}

test "copyGuestFile copies a regular file exclusively at 0600" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const source = try tmpPath(&tmp, allocator, "source");
    const dest = try tmpPath(&tmp, allocator, "dest");
    try writeTestFile(source, "hello");

    try std.testing.expectEqual(@as(u64, 5), try copyGuestFile(io, source, dest, 64));
    const stat = try std.Io.Dir.cwd().statFile(io, dest, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    try std.testing.expectEqual(@as(u64, 5), stat.size);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    // The destination is created exclusively: a second copy must not replace it.
    try std.testing.expectError(error.PathAlreadyExists, copyGuestFile(io, source, dest, 64));

    const bytes = try readGuestFileAlloc(io, allocator, source, 64);
    try std.testing.expectEqualStrings("hello", bytes);
}

test "guest file helpers refuse a final-component symlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const target = try tmpPath(&tmp, allocator, "target");
    const link = try tmpPath(&tmp, allocator, "link");
    const dest = try tmpPath(&tmp, allocator, "dest");
    try writeTestFile(target, "host secret");
    try std.Io.Dir.symLinkAbsolute(io, target, link, .{});

    try std.testing.expectError(error.NotRegular, copyGuestFile(io, link, dest, 64));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, dest, .{}));
    try std.testing.expectError(error.NotRegular, readGuestFileAlloc(io, allocator, link, 64));
}

test "guest file helpers refuse a directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const dir = try tmpPath(&tmp, allocator, "dir");
    const dest = try tmpPath(&tmp, allocator, "dest");
    try std.Io.Dir.createDirAbsolute(io, dir, .default_dir);

    try std.testing.expectError(error.NotRegular, copyGuestFile(io, dir, dest, 64));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, dest, .{}));
    try std.testing.expectError(error.NotRegular, readGuestFileAlloc(io, allocator, dir, 64));
}

test "guest file helpers refuse a FIFO without opening it" {
    if (comptime builtin.os.tag == .linux) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const io = std.testing.io;
        const fifo = try tmpPath(&tmp, allocator, "fifo");
        const fifo_z = try allocator.allocSentinel(u8, fifo.len, 0);
        @memcpy(fifo_z, fifo);
        const dest = try tmpPath(&tmp, allocator, "dest");
        const rc = std.os.linux.mknod(fifo_z.ptr, std.os.linux.S.IFIFO | 0o600, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.SkipZigTest;

        try std.testing.expectError(error.NotRegular, copyGuestFile(io, fifo, dest, 64));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, dest, .{}));
        try std.testing.expectError(error.NotRegular, readGuestFileAlloc(io, allocator, fifo, 64));
    } else {
        return error.SkipZigTest;
    }
}

test "guest file helpers refuse over-cap sources before creating the destination" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const source = try tmpPath(&tmp, allocator, "source");
    const dest = try tmpPath(&tmp, allocator, "dest");
    try writeTestFile(source, "123456789");

    try std.testing.expectError(error.FileTooBig, copyGuestFile(io, source, dest, 8));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, dest, .{}));
    try std.testing.expectError(error.FileTooBig, readGuestFileAlloc(io, allocator, source, 8));

    // Exactly at the cap is allowed.
    try std.testing.expectEqual(@as(u64, 9), try copyGuestFile(io, source, try tmpPath(&tmp, allocator, "exact"), 9));
}

test "sameGuestFile rejects an inode, size, or kind change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const source = try tmpPath(&tmp, allocator, "source");
    try writeTestFile(source, "abc");
    const listed = try std.Io.Dir.cwd().statFile(io, source, .{ .follow_symlinks = false });
    try std.testing.expect(sameGuestFile(listed, listed));

    var changed = listed;
    changed.inode +%= 1;
    try std.testing.expect(!sameGuestFile(listed, changed));

    changed = listed;
    changed.size += 1;
    try std.testing.expect(!sameGuestFile(listed, changed));

    changed = listed;
    changed.kind = .directory;
    try std.testing.expect(!sameGuestFile(listed, changed));
}
