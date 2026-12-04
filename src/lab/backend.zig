//! Capability probe for the two-arm lab: KVM, smolvm 1.38.x, both kernel
//! libraries, the static guest agent, and the static workload runner.
//!
//! Probe order is fixed and every failure is a REFUSE with one line naming what
//! is missing. There is no fallback: a missing component never boots a VM.

const std = @import("std");

pub const supported_smolvm = "1.38.";
pub const default_guest_bin = "zig-out/bin/xsprof-guest";
pub const default_workload_bin = "zig-out/bin/xsprof-workload";

pub const Refusal = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Refusal) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const Backend = struct {
    smolvm: []const u8,
    version: []const u8,
    guest_bin: []const u8,
    workload_bin: []const u8,
};

pub const Probe = union(enum) {
    ready: Backend,
    refused: Refusal,
};

pub const Options = struct {
    /// Injectable for tests; production uses the fixed device path.
    kvm_path: []const u8 = "/dev/kvm",
};

pub const Kernels = struct {
    baseline: []const u8,
    candidate: []const u8,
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
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(io, path, options) catch return false;
    } else {
        std.Io.Dir.cwd().access(io, path, options) catch return false;
    }
    return true;
}

fn findInPath(io: std.Io, env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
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
pub fn probe(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    kernels: Kernels,
    opts: Options,
) !Probe {
    var refusal: Refusal = .{};
    if (!exists(io, opts.kvm_path, false)) {
        return refuse(&refusal, "no {s}: the smolvm backend needs KVM", .{opts.kvm_path});
    }
    const smolvm = env.get("XSPROF_SMOLVM") orelse findInPath(io, env, "smolvm") orelse {
        return refuse(&refusal, "smolvm 1.38.x not found (set XSPROF_SMOLVM or PATH)", .{});
    };
    if (!exists(io, smolvm, true)) return refuse(&refusal, "smolvm is not executable: {s}", .{smolvm});
    const version = versionOf(io, allocator, smolvm, &refusal) orelse return .{ .refused = refusal };
    if (!std.mem.startsWith(u8, version, supported_smolvm)) {
        return refuse(&refusal, "smolvm {s} is not supported (need {s}x)", .{ version, supported_smolvm });
    }
    if (!exists(io, kernels.baseline, false)) {
        return refuse(&refusal, "baseline kernel library missing: {s}", .{kernels.baseline});
    }
    if (!exists(io, kernels.candidate, false)) {
        return refuse(&refusal, "candidate kernel library missing: {s}", .{kernels.candidate});
    }
    const guest_bin = env.get("XSPROF_GUEST_BIN") orelse default_guest_bin;
    if (!exists(io, guest_bin, true)) {
        return refuse(&refusal, "guest agent missing: {s} (run ./tools/zig build; or set XSPROF_GUEST_BIN)", .{guest_bin});
    }
    const workload_bin = env.get("XSPROF_WORKLOAD_BIN") orelse default_workload_bin;
    if (!exists(io, workload_bin, true)) {
        return refuse(&refusal, "workload runner missing: {s} (run ./tools/zig build; or set XSPROF_WORKLOAD_BIN)", .{workload_bin});
    }
    return .{ .ready = .{
        .smolvm = try allocator.dupe(u8, smolvm),
        .version = version,
        .guest_bin = try allocator.dupe(u8, guest_bin),
        .workload_bin = try allocator.dupe(u8, workload_bin),
    } };
}

const testing = std.testing;

fn tmpRoot(tmp: *std.testing.TmpDir, allocator: std.mem.Allocator) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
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

fn makeEnv(allocator: std.mem.Allocator, path: []const u8, smolvm: ?[]const u8, guest: ?[]const u8, workload: ?[]const u8) !*std.process.Environ.Map {
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    try map.put("PATH", path);
    if (smolvm) |value| try map.put("XSPROF_SMOLVM", value);
    if (guest) |value| try map.put("XSPROF_GUEST_BIN", value);
    if (workload) |value| try map.put("XSPROF_WORKLOAD_BIN", value);
    return map;
}

test "probe refuses missing KVM first and missing components in order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const env = try makeEnv(allocator, "", null, null, null);
    const missing = try probe(testing.io, allocator, env, .{ .baseline = "a", .candidate = "b" }, .{
        .kvm_path = try std.fmt.allocPrint(allocator, "{s}/nokvm", .{root}),
    });
    try testing.expect(std.meta.activeTag(missing) == .refused);
    try testing.expect(std.mem.indexOf(u8, missing.refused.text(), "KVM") != null);

    const kvm = try std.fmt.allocPrint(allocator, "{s}/kvm", .{root});
    try touch(testing.io, kvm);
    const no_smolvm = try probe(testing.io, allocator, env, .{ .baseline = "a", .candidate = "b" }, .{ .kvm_path = kvm });
    try testing.expect(std.meta.activeTag(no_smolvm) == .refused);
    try testing.expect(std.mem.indexOf(u8, no_smolvm.refused.text(), "smolvm") != null);

    const smolvm = try std.fmt.allocPrint(allocator, "{s}/smolvm", .{root});
    try fakeSmolvm(testing.io, smolvm, "1.38.3");
    const kernel = try std.fmt.allocPrint(allocator, "{s}/kernel", .{root});
    try touch(testing.io, kernel);
    const guest = try std.fmt.allocPrint(allocator, "{s}/guest", .{root});
    const workload = try std.fmt.allocPrint(allocator, "{s}/workload", .{root});
    try fakeSmolvm(testing.io, guest, "guest");
    try fakeSmolvm(testing.io, workload, "workload");
    const env_ready = try makeEnv(allocator, "", smolvm, guest, workload);
    const ready = try probe(testing.io, allocator, env_ready, .{ .baseline = kernel, .candidate = kernel }, .{ .kvm_path = kvm });
    try testing.expect(std.meta.activeTag(ready) == .ready);
    try testing.expectEqualStrings("1.38.3", ready.ready.version);

    const missing_candidate = try probe(testing.io, allocator, env_ready, .{ .baseline = kernel, .candidate = try std.fmt.allocPrint(allocator, "{s}/missing", .{root}) }, .{ .kvm_path = kvm });
    try testing.expect(std.meta.activeTag(missing_candidate) == .refused);
    try testing.expect(std.mem.indexOf(u8, missing_candidate.refused.text(), "candidate kernel") != null);
}
