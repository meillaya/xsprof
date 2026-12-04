//! Lab backend capability probe: KVM, smolvm 1.38.x, the pinned lab kernel
//! library, and the static guest agent.
//!
//! Probe order is fixed and every failure is a REFUSE with one line naming
//! what is missing. There is no fallback: a missing component never boots a
//! VM and never runs a host mutation. Allocated strings belong to the caller's
//! arena.

const std = @import("std");
const state_paths = @import("../platform/state_paths.zig");

pub const supported_smolvm = "1.38.";
pub const default_kernel_lib = "lab/kernel/build/libkrunfw/libkrunfw.so.5.5.0";
pub const default_guest_bin = "zig-out/bin/xsprof-guest";

pub const Refusal = struct {
    buffer: [384]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Refusal) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const Backend = struct {
    smolvm: []const u8,
    version: []const u8,
    kernel_lib: []const u8,
    guest_bin: []const u8,
};

pub const Probe = union(enum) {
    ready: Backend,
    refused: Refusal,
};

pub const Options = struct {
    /// Injectable for tests; production uses the fixed device path.
    kvm_path: []const u8 = "/dev/kvm",
};

fn refuse(refusal: *Refusal, comptime fmt: []const u8, args: anytype) Probe {
    var w = std.Io.Writer.fixed(&refusal.buffer);
    w.print(fmt, args) catch {
        refusal.len = refusal.buffer.len;
        return .{ .refused = refusal.* };
    };
    refusal.len = w.buffered().len;
    return .{ .refused = refusal.* };
}

fn exists(io: std.Io, path: []const u8, execute: bool) bool {
    const options: std.Io.Dir.AccessOptions = .{ .execute = execute };
    // Default component paths are relative to the invocation directory, so the
    // probe must accept both forms; accessAbsolute asserts on a relative path.
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(io, path, options) catch return false;
    } else {
        std.Io.Dir.cwd().access(io, path, options) catch return false;
    }
    return true;
}

fn findInPath(io: std.Io, env: state_paths.Env, name: []const u8) ?[]const u8 {
    const path = env.get("PATH") orelse return null;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const candidate = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ dir, name }) catch continue;
        if (exists(io, candidate, true)) return candidate;
    }
    return null;
}

fn versionOf(io: std.Io, allocator: std.mem.Allocator, smolvm: []const u8, refusal: *Refusal) ?[]const u8 {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ smolvm, "--version" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch {
        _ = refuse(refusal, "cannot run {s} --version", .{smolvm});
        return null;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        _ = refuse(refusal, "{s} --version failed ({s})", .{ smolvm, @tagName(result.term) });
        return null;
    }
    var tokens = std.mem.tokenizeAny(u8, result.stdout, " \t\r\n");
    while (tokens.next()) |token| {
        if (token.len != 0 and std.ascii.isDigit(token[0]) and std.mem.indexOfScalar(u8, token, '.') != null) {
            return allocator.dupe(u8, token) catch null;
        }
    }
    _ = refuse(refusal, "{s} --version did not name a version", .{smolvm});
    return null;
}

/// Probe the backend in the fixed order. No directory is created and no VM is
/// started here; only `smolvm --version` executes.
pub fn probe(io: std.Io, allocator: std.mem.Allocator, env: state_paths.Env, opts: Options) !Probe {
    var refusal: Refusal = .{};
    if (!exists(io, opts.kvm_path, false)) {
        return refuse(&refusal, "no {s}: the smolvm backend needs KVM", .{opts.kvm_path});
    }
    const smolvm = env.get("XSPROF_SMOLVM") orelse findInPath(io, env, "smolvm") orelse {
        return refuse(&refusal, "smolvm 1.38.x not found (set XSPROF_SMOLVM or PATH)", .{});
    };
    if (!exists(io, smolvm, true)) {
        return refuse(&refusal, "smolvm is not executable: {s}", .{smolvm});
    }
    const version = versionOf(io, allocator, smolvm, &refusal) orelse return .{ .refused = refusal };
    if (!std.mem.startsWith(u8, version, supported_smolvm)) {
        return refuse(&refusal, "smolvm {s} is not supported (need {s}x)", .{ version, supported_smolvm });
    }
    const kernel_lib = env.get("XSPROF_LAB_KERNEL_LIB") orelse default_kernel_lib;
    if (!exists(io, kernel_lib, false)) {
        return refuse(&refusal, "lab kernel library missing: {s} (build lab/kernel/ or set XSPROF_LAB_KERNEL_LIB)", .{kernel_lib});
    }
    const guest_bin = env.get("XSPROF_LAB_GUEST_BIN") orelse default_guest_bin;
    if (!exists(io, guest_bin, true)) {
        return refuse(&refusal, "guest agent missing: {s} (run ./tools/zig build guest or set XSPROF_LAB_GUEST_BIN)", .{guest_bin});
    }
    return .{ .ready = .{
        .smolvm = try allocator.dupe(u8, smolvm),
        .version = version,
        .kernel_lib = try allocator.dupe(u8, kernel_lib),
        .guest_bin = try allocator.dupe(u8, guest_bin),
    } };
}

const testing = std.testing;

fn tmpRoot(tmp: *std.testing.TmpDir, allocator: std.mem.Allocator) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..len]);
}

fn touch(io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    file.close(io);
}

fn fakeSmolvm(io: std.Io, path: []const u8, version: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "#!/bin/sh\n");
    var buffer: [96]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "echo 'smolvm {s}'\n", .{version});
    try file.writeStreamingAll(io, line);
    try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
}

const EnvSpec = struct {
    smolvm: ?[]const u8 = null,
    kernel: ?[]const u8 = null,
    guest: ?[]const u8 = null,
    path: []const u8 = "",
};

fn makeEnv(allocator: std.mem.Allocator, spec: EnvSpec) !state_paths.Env {
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    try map.put("PATH", spec.path);
    if (spec.smolvm) |path| try map.put("XSPROF_SMOLVM", path);
    if (spec.kernel) |path| try map.put("XSPROF_LAB_KERNEL_LIB", path);
    if (spec.guest) |path| try map.put("XSPROF_LAB_GUEST_BIN", path);
    return state_paths.Env.fromMap(map);
}

test "missing KVM refuses first, before smolvm" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const env = try makeEnv(allocator, .{});
    const result = try probe(std.testing.io, allocator, env, .{
        .kvm_path = try std.fmt.allocPrint(allocator, "{s}/missing-kvm", .{root}),
    });
    try std.testing.expect(std.meta.activeTag(result) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, result.refused.text(), "KVM") != null);
}

test "probe refuses a missing smolvm, wrong version, missing kernel, missing guest" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const kvm = try std.fmt.allocPrint(allocator, "{s}/kvm", .{root});
    try touch(std.testing.io, kvm);

    const env_empty = try makeEnv(allocator, .{});
    const missing = try probe(std.testing.io, allocator, env_empty, .{ .kvm_path = kvm });
    try std.testing.expect(std.meta.activeTag(missing) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, missing.refused.text(), "smolvm") != null);

    const smolvm = try std.fmt.allocPrint(allocator, "{s}/smolvm", .{root});
    try fakeSmolvm(std.testing.io, smolvm, "1.39.0");
    const env_wrong = try makeEnv(allocator, .{ .smolvm = smolvm });
    const wrong = try probe(std.testing.io, allocator, env_wrong, .{ .kvm_path = kvm });
    try std.testing.expect(std.meta.activeTag(wrong) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, wrong.refused.text(), "1.38") != null);

    try fakeSmolvm(std.testing.io, smolvm, "1.38.3");
    const missing_kernel = try std.fmt.allocPrint(allocator, "{s}/missing-kernel", .{root});
    const env_no_kernel = try makeEnv(allocator, .{ .smolvm = smolvm, .kernel = missing_kernel });
    const no_kernel = try probe(std.testing.io, allocator, env_no_kernel, .{ .kvm_path = kvm });
    try std.testing.expect(std.meta.activeTag(no_kernel) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, no_kernel.refused.text(), "lab kernel") != null);

    const kernel = try std.fmt.allocPrint(allocator, "{s}/libkrunfw.so.5.5.0", .{root});
    try touch(std.testing.io, kernel);
    const missing_guest = try std.fmt.allocPrint(allocator, "{s}/missing-guest", .{root});
    const env_no_guest = try makeEnv(allocator, .{ .smolvm = smolvm, .kernel = kernel, .guest = missing_guest });
    const no_guest = try probe(std.testing.io, allocator, env_no_guest, .{ .kvm_path = kvm });
    try std.testing.expect(std.meta.activeTag(no_guest) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, no_guest.refused.text(), "guest agent") != null);

    const guest = try std.fmt.allocPrint(allocator, "{s}/xsprof-guest", .{root});
    try touch(std.testing.io, guest);
    {
        const file = try std.Io.Dir.openFileAbsolute(std.testing.io, guest, .{});
        defer file.close(std.testing.io);
        try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o755));
    }
    const env_ready = try makeEnv(allocator, .{ .smolvm = smolvm, .kernel = kernel, .guest = guest });
    const ready = try probe(std.testing.io, allocator, env_ready, .{ .kvm_path = kvm });
    try std.testing.expect(std.meta.activeTag(ready) == .ready);
    try std.testing.expectEqualStrings("1.38.3", ready.ready.version);
}

test "relative component paths refuse instead of asserting absolute paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const kvm = try std.fmt.allocPrint(allocator, "{s}/kvm", .{root});
    try touch(std.testing.io, kvm);
    const smolvm = try std.fmt.allocPrint(allocator, "{s}/smolvm", .{root});
    try fakeSmolvm(std.testing.io, smolvm, "1.38.3");
    const env = try makeEnv(allocator, .{ .smolvm = smolvm, .kernel = "relative/does-not-exist" });
    const result = try probe(std.testing.io, allocator, env, .{ .kvm_path = kvm });
    try std.testing.expect(std.meta.activeTag(result) == .refused);
    try std.testing.expect(std.mem.indexOf(u8, result.refused.text(), "lab kernel library missing") != null);
}
