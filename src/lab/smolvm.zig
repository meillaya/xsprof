//! The smolvm 1.38.x process backend: machine argv construction, the
//! isolated child environment, and one bounded run helper.
//!
//! No VM is started at import time and no argv is guessed: `create`/`start`/
//! `exec`/`stop`/`delete` are the documented lifecycle, `--state-dir` is the
//! global flag the lab pins into DIR/.lab/state, and the host share is the
//! only host path the guest sees. smolvm is a process; there is no library,
//! daemon, podman, or container build path.

const std = @import("std");
const state_paths = @import("../platform/state_paths.zig");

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

pub fn versionArgv(allocator: std.mem.Allocator, smolvm: []const u8) ![]const []const u8 {
    return allocator.dupe([]const u8, &.{ smolvm, "--version" });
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

/// `machine start --branchable --name NAME`: branchability is decided at
/// start; a machine started without the flag refuses `machine branch`.
pub fn startBranchableArgv(allocator: std.mem.Allocator, machine: *const Machine) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "start", "--branchable", "--name", machine.name });
}

/// `machine branch --from SOURCE --name CHILD --no-wait-ready`: boot the child
/// from a CoW checkpoint of the running source; the caller waits for readiness
/// with a bounded exec probe.
pub fn branchArgv(allocator: std.mem.Allocator, source: *const Machine, child_name: []const u8) ![]const []const u8 {
    return argv(allocator, source, &.{ "machine", "branch", "--from", source.name, "--name", child_name, "--no-wait-ready" });
}

/// `machine exec --name NAME -- sh -c SCRIPT`.
pub fn execArgv(allocator: std.mem.Allocator, machine: *const Machine, script: []const u8) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "exec", "--name", machine.name, "--", "sh", "-c", script });
}

pub fn stopArgv(allocator: std.mem.Allocator, machine: *const Machine) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "stop", "--name", machine.name });
}

pub fn deleteArgv(allocator: std.mem.Allocator, machine: *const Machine) ![]const []const u8 {
    return argv(allocator, machine, &.{ "machine", "delete", "--name", machine.name, "--force" });
}

/// Run one smolvm command with a bounded output and the isolated lab
/// environment. Captured bytes belong to the caller.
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

/// The child environment: an allowlist from the host plus the lab's isolated
/// state/home/lib directories. No host secrets, tokens, or unrelated env.
pub fn environment(
    allocator: std.mem.Allocator,
    parent: state_paths.Env,
    lab_root: []const u8,
) !*std.process.Environ.Map {
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    const home = try std.fmt.allocPrint(allocator, "{s}/home", .{lab_root});
    const copy = [_][:0]const u8{ "PATH", "TMPDIR", "LANG", "LC_ALL", "USER", "LOGNAME" };
    for (copy) |name| {
        if (parent.get(name)) |value| try map.put(name, value);
    }
    try map.put("HOME", home);
    const xdg_value = try std.fmt.allocPrint(allocator, "{s}/.local/share/xsprof-lab", .{home});
    try map.put("XDG_CACHE_HOME", xdg_value);
    try map.put("XDG_DATA_HOME", xdg_value);
    try map.put("XDG_STATE_HOME", xdg_value);
    try map.put("XDG_CONFIG_HOME", xdg_value);
    try map.put("SMOLVM_LIB_DIR", try std.fmt.allocPrint(allocator, "{s}/lib", .{lab_root}));
    try map.put("TMPDIR", try std.fmt.allocPrint(allocator, "{s}/tmp", .{lab_root}));
    return map;
}

test "lifecycle argv pins the state dir, the name, and the host share" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const machine = Machine{
        .smolvm = "/opt/smolvm",
        .state_dir = "/tmp/run/.lab/state",
        .name = "xsprof-lab-1",
        .image = "alpine",
        .cpus = 4,
        .memory_mib = 4096,
        .share_host = "/tmp/run/.lab/share",
    };

    const create = try createArgv(allocator, &machine);
    const expected_create = [_][]const u8{
        "/opt/smolvm",                "--state-dir",  "/tmp/run/.lab/state",
        "machine",                    "create",       "--net",
        "--name",                     "xsprof-lab-1", "--image",
        "alpine",                     "--cpus",       "4",
        "--mem",                      "4096",         "-v",
        "/tmp/run/.lab/share:/share",
    };
    try std.testing.expectEqual(expected_create.len, create.len);
    for (expected_create, create) |want, got| try std.testing.expectEqualStrings(want, got);

    const start = try startArgv(allocator, &machine);
    try std.testing.expectEqualStrings("machine", start[3]);
    try std.testing.expectEqualStrings("start", start[4]);
    try std.testing.expectEqualStrings("/tmp/run/.lab/state", start[2]);

    const branchable = try startBranchableArgv(allocator, &machine);
    const expected_branchable = [_][]const u8{
        "/opt/smolvm", "--state-dir",  "/tmp/run/.lab/state",
        "machine",     "start",        "--branchable",
        "--name",      "xsprof-lab-1",
    };
    try std.testing.expectEqual(expected_branchable.len, branchable.len);
    for (expected_branchable, branchable) |want, got| try std.testing.expectEqualStrings(want, got);

    const child = Machine{ .smolvm = "/opt/smolvm", .state_dir = "/tmp/run/.lab/state", .name = "xsprof-lab-1-child", .image = "alpine", .cpus = 4, .memory_mib = 4096, .share_host = "/tmp/run/.lab/share" };
    const branch = try branchArgv(allocator, &machine, child.name);
    const expected_branch = [_][]const u8{
        "/opt/smolvm",     "--state-dir", "/tmp/run/.lab/state",
        "machine",         "branch",      "--from",
        "xsprof-lab-1",    "--name",      "xsprof-lab-1-child",
        "--no-wait-ready",
    };
    try std.testing.expectEqual(expected_branch.len, branch.len);
    for (expected_branch, branch) |want, got| try std.testing.expectEqualStrings(want, got);

    const exec = try execArgv(allocator, &machine, "echo hi");
    const expected_exec_tail = [_][]const u8{ "machine", "exec", "--name", "xsprof-lab-1", "--", "sh", "-c", "echo hi" };
    for (expected_exec_tail, exec[3..]) |want, got| try std.testing.expectEqualStrings(want, got);

    const stop = try stopArgv(allocator, &machine);
    try std.testing.expectEqualStrings("stop", stop[4]);
    try std.testing.expectEqualStrings("xsprof-lab-1", stop[stop.len - 1]);

    const delete = try deleteArgv(allocator, &machine);
    try std.testing.expectEqualStrings("delete", delete[4]);
    try std.testing.expectEqualStrings("--force", delete[delete.len - 1]);
}
