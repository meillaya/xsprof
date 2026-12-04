//! The smolvm 1.38.x process backend: one microVM per arm/run.
//!
//! No VM is started at import time and no argv is guessed: create/start/exec/
//! stop/delete are the documented lifecycle, `--state-dir` is pinned under the
//! run's work directory, and the host share is the only host path the guest
//! sees. Each machine gets a child environment whose SMOLVM_LIB_DIR points at
//! that arm's assembled kernel directory.

const std = @import("std");

pub const share_guest = "/share";
pub const max_output_bytes = 256 * 1024;

pub const Machine = struct {
    smolvm: []const u8,
    state_dir: []const u8,
    name: []const u8,
    image: []const u8,
    cpus: u32,
    memory_mib: u32,
    share_host: []const u8,
};

pub const Outcome = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *Outcome, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }

    pub fn success(self: *const Outcome) bool {
        return self.term.success();
    }
};

fn argv(allocator: std.mem.Allocator, machine: *const Machine, command: []const []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).empty;
    try list.append(allocator, machine.smolvm);
    try list.append(allocator, "--state-dir");
    try list.append(allocator, machine.state_dir);
    try list.appendSlice(allocator, command);
    return list.toOwnedSlice(allocator);
}

/// `smolvm --state-dir DIR machine create --net --name NAME --image IMAGE
///  --cpus N --mem MiB -v HOST:/share`
pub fn createArgv(allocator: std.mem.Allocator, machine: *const Machine) ![]const []const u8 {
    const cpus = try std.fmt.allocPrint(allocator, "{d}", .{machine.cpus});
    const memory = try std.fmt.allocPrint(allocator, "{d}", .{machine.memory_mib});
    const volume = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ machine.share_host, share_guest });
    return argv(allocator, machine, &.{
        "machine",
        "create",
        "--net",
        "--name",
        machine.name,
        "--image",
        machine.image,
        "--cpus",
        cpus,
        "--mem",
        memory,
        "-v",
        volume,
    });
}

pub fn startArgv(allocator: std.mem.Allocator, machine: *const Machine) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "start", "--name", machine.name });
}

pub fn execArgv(allocator: std.mem.Allocator, machine: *const Machine, script: []const u8) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "exec", "--name", machine.name, "--", "sh", "-c", script });
}

pub fn stopArgv(allocator: std.mem.Allocator, machine: *const Machine) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "stop", "--name", machine.name });
}

pub fn deleteArgv(allocator: std.mem.Allocator, machine: *const Machine) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "delete", "--name", machine.name, "--force" });
}

pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    command_argv: []const []const u8,
) !Outcome {
    const result = try std.process.run(allocator, io, .{
        .argv = command_argv,
        .environ_map = env,
        .stdout_limit = .limited(max_output_bytes),
        .stderr_limit = .limited(max_output_bytes),
    });
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

/// The child environment: an allowlist from the host plus the run's isolated
/// home, temp, and SMOLVM_LIB_DIR. No host secrets or unrelated env.
pub fn environment(
    allocator: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
    work_root: []const u8,
    lib_dir: []const u8,
) !*std.process.Environ.Map {
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    const copy = [_][:0]const u8{ "PATH", "LANG", "LC_ALL", "USER", "LOGNAME" };
    for (copy) |name| {
        if (parent.get(name)) |value| try map.put(name, value);
    }
    const home = try std.fmt.allocPrint(allocator, "{s}/home", .{work_root});
    const tmp = try std.fmt.allocPrint(allocator, "{s}/tmp", .{work_root});
    try map.put("HOME", home);
    try map.put("TMPDIR", tmp);
    try map.put("XDG_CACHE_HOME", try std.fmt.allocPrint(allocator, "{s}/.cache", .{home}));
    try map.put("XDG_DATA_HOME", try std.fmt.allocPrint(allocator, "{s}/.local/share", .{home}));
    try map.put("XDG_STATE_HOME", try std.fmt.allocPrint(allocator, "{s}/.local/state", .{home}));
    try map.put("XDG_CONFIG_HOME", try std.fmt.allocPrint(allocator, "{s}/.config", .{home}));
    try map.put("SMOLVM_LIB_DIR", lib_dir);
    return map;
}

test "lifecycle argv pins the state dir, name, share, and lib env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const machine = Machine{
        .smolvm = "/opt/smolvm",
        .state_dir = "/tmp/run/.lab/base-r1/state",
        .name = "xsprof-ab-baseline-r1-x",
        .image = "alpine",
        .cpus = 4,
        .memory_mib = 4096,
        .share_host = "/tmp/run/.lab/base-r1/share",
    };
    const create = try createArgv(allocator, &machine);
    const expected = [_][]const u8{
        "/opt/smolvm",                        "--state-dir",             "/tmp/run/.lab/base-r1/state",
        "machine",                            "create",                  "--net",
        "--name",                             "xsprof-ab-baseline-r1-x", "--image",
        "alpine",                             "--cpus",                  "4",
        "--mem",                              "4096",                    "-v",
        "/tmp/run/.lab/base-r1/share:/share",
    };
    try std.testing.expectEqual(expected.len, create.len);
    for (expected, create) |want, got| try std.testing.expectEqualStrings(want, got);
    const start = try startArgv(allocator, &machine);
    try std.testing.expectEqualStrings("start", start[4]);
    const exec = try execArgv(allocator, &machine, "echo hi");
    const exec_tail = [_][]const u8{ "machine", "exec", "--name", machine.name, "--", "sh", "-c", "echo hi" };
    for (exec_tail, exec[3..]) |want, got| try std.testing.expectEqualStrings(want, got);
    const stop = try stopArgv(allocator, &machine);
    try std.testing.expectEqualStrings("stop", stop[4]);
    const del = try deleteArgv(allocator, &machine);
    try std.testing.expectEqualStrings("--force", del[del.len - 1]);

    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    try map.put("PATH", "/usr/bin");
    const child = try environment(allocator, map, "/tmp/run/.lab/base-r1", "/tmp/run/.lab/base-r1/lib");
    try std.testing.expectEqualStrings("/usr/bin", child.get("PATH").?);
    try std.testing.expectEqualStrings("/tmp/run/.lab/base-r1/lib", child.get("SMOLVM_LIB_DIR").?);
    try std.testing.expectEqualStrings("/tmp/run/.lab/base-r1/home", child.get("HOME").?);
}
