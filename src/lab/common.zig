//! Lab workspace plumbing and the verified guest-file boundary.
//!
//! Every run gets an isolated work directory (state/home/tmp/lib/share) and
//! the same guest mount. Everything read back from the guest-writable share
//! goes through `copyGuestFile`/`readGuestFileAlloc`: a non-following lstat,
//! a regular-file check, a size cap, an fstat identity re-check after open,
//! and — for copies — an exclusive 0600 destination with bounded streaming and
//! cleanup on failure.

const std = @import("std");
const builtin = @import("builtin");
const smolvm = @import("smolvm.zig");

pub fn absolutePath(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    const cwd = try std.process.currentPathAlloc(io, allocator);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, path });
}

/// Create one absolute directory, creating its parents first.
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

/// The informative part of a failed guest command, bounded to 320 bytes.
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
                    std.mem.startsWith(u8, trimmed, "xsprof-") or
                    std.mem.indexOf(u8, trimmed, "panic:") != null))
            {
                first_error = pos;
            }
            last_nonempty = trimmed;
        }
        pos = line_end + 1;
    }
    if (first_error) |begin| return std.mem.trim(u8, text[begin..@min(begin + 320, text.len)], " \t\r\n");
    return last_nonempty;
}

/// Host-to-host copy for trusted inputs (kernel library, guest agent). Guest
/// share files must use `copyGuestFile` instead.
pub fn copyFile(io: std.Io, source: []const u8, dest: []const u8, executable: bool) !void {
    try std.Io.Dir.copyFileAbsolute(source, dest, io, .{});
    if (executable) {
        const file = try std.Io.Dir.openFileAbsolute(io, dest, .{});
        defer file.close(io);
        try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
    }
}

/// Assemble one arm's `SMOLVM_LIB_DIR`: the arm's kernel library under its
/// own name, the `libkrunfw.so.5` alias, and libkrun from beside smolvm.
pub fn assembleLibDir(io: std.Io, allocator: std.mem.Allocator, smolvm_path: []const u8, kernel_source: []const u8, lib_dir: []const u8) !void {
    const kernel_name = std.fs.path.basename(kernel_source);
    const kernel_dest = try join(allocator, lib_dir, kernel_name);
    try copyFile(io, kernel_source, kernel_dest, false);
    const link_path = try join(allocator, lib_dir, "libkrunfw.so.5");
    std.Io.Dir.symLinkAbsolute(io, kernel_dest, link_path, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    if (std.fs.path.dirname(smolvm_path)) |smolvm_dir| {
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

/// Stop then delete one machine, best effort. Every refusal path calls this.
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

/// Streaming sha256 of a file, hex lowercase.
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

/// Refusals specific to a guest-controlled path.
pub const GuestFileError = error{
    NotRegular,
    FileTooBig,
    UnstableGuestFile,
};

const guest_chunk_bytes = 64 * 1024;

fn listGuestFile(io: std.Io, source: []const u8) !std.Io.File.Stat {
    const listed = try std.Io.Dir.cwd().statFile(io, source, .{ .follow_symlinks = false });
    if (listed.kind != .file) return error.NotRegular;
    return listed;
}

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

/// Copy one guest-produced file through the verified boundary into a fresh
/// exclusive 0600 destination. Deletes the partial destination on any error.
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

/// Read one guest-produced file through the same verified boundary.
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

const testing = std.testing;

fn tmpPath(tmp: *testing.TmpDir, allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ buffer[0..len], name });
}

fn writeTestFile(path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(testing.io, path, .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, bytes);
}

test "sha256File matches a known vector" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try tmpPath(&tmp, allocator, "abc");
    try writeTestFile(path, "abc");
    try testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &try sha256File(testing.io, path),
    );
}

test "copyGuestFile copies a regular file exclusively at 0600" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const source = try tmpPath(&tmp, allocator, "source");
    const dest = try tmpPath(&tmp, allocator, "dest");
    try writeTestFile(source, "hello");
    try testing.expectEqual(@as(u64, 5), try copyGuestFile(io, source, dest, 64));
    const stat = try std.Io.Dir.cwd().statFile(io, dest, .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    try testing.expectEqual(@as(u64, 5), stat.size);
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    try testing.expectError(error.PathAlreadyExists, copyGuestFile(io, source, dest, 64));
    const bytes = try readGuestFileAlloc(io, allocator, source, 64);
    try testing.expectEqualStrings("hello", bytes);
}

test "guest file helpers refuse a symlink and leave no destination" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const target = try tmpPath(&tmp, allocator, "target");
    const link = try tmpPath(&tmp, allocator, "link");
    const dest = try tmpPath(&tmp, allocator, "dest");
    try writeTestFile(target, "host secret");
    try std.Io.Dir.symLinkAbsolute(io, target, link, .{});
    try testing.expectError(error.NotRegular, copyGuestFile(io, link, dest, 64));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, dest, .{}));
    try testing.expectError(error.NotRegular, readGuestFileAlloc(io, allocator, link, 64));
}

test "guest file helpers refuse a directory and oversize files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const dir = try tmpPath(&tmp, allocator, "dir");
    const dest = try tmpPath(&tmp, allocator, "dest");
    try std.Io.Dir.createDirAbsolute(io, dir, .default_dir);
    try testing.expectError(error.NotRegular, copyGuestFile(io, dir, dest, 64));
    const source = try tmpPath(&tmp, allocator, "source");
    try writeTestFile(source, "123456789");
    try testing.expectError(error.FileTooBig, copyGuestFile(io, source, dest, 8));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, dest, .{}));
    try testing.expectError(error.FileTooBig, readGuestFileAlloc(io, allocator, source, 8));
}

test "guest file helpers refuse a FIFO without opening it" {
    if (comptime builtin.os.tag == .linux) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const io = testing.io;
        const fifo = try tmpPath(&tmp, allocator, "fifo");
        const fifo_z = try allocator.allocSentinel(u8, fifo.len, 0);
        @memcpy(fifo_z, fifo);
        const dest = try tmpPath(&tmp, allocator, "dest");
        const rc = std.os.linux.mknod(fifo_z.ptr, std.os.linux.S.IFIFO | 0o600, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.SkipZigTest;
        try testing.expectError(error.NotRegular, copyGuestFile(io, fifo, dest, 64));
        try testing.expectError(error.NotRegular, readGuestFileAlloc(io, allocator, fifo, 64));
    } else {
        return error.SkipZigTest;
    }
}

test "sameGuestFile rejects inode, size, or kind changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try tmpPath(&tmp, allocator, "source");
    try writeTestFile(source, "abc");
    const listed = try std.Io.Dir.cwd().statFile(testing.io, source, .{ .follow_symlinks = false });
    try testing.expect(sameGuestFile(listed, listed));
    var changed = listed;
    changed.inode +%= 1;
    try testing.expect(!sameGuestFile(listed, changed));
    changed = listed;
    changed.size += 1;
    try testing.expect(!sameGuestFile(listed, changed));
    changed = listed;
    changed.kind = .directory;
    try testing.expect(!sameGuestFile(listed, changed));
}
