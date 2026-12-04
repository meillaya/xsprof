//! The guest BPF lane: scenario-declared bpftrace programs, the guest shell
//! that runs them, and their host-side evidence.
//!
//! BPF stays guest-only (AGENTS.md): nothing here loads a program on the host.
//! The generated shell installs bpftrace inside the VM, writes each program
//! through a single-quoted heredoc at mode 0600, starts it quietly in the
//! background, and stops it with SIGINT after the recorder window so maps
//! dump. The host then verifies the guest's sha256, copies bounded output, and
//! refuses on any attach, hash, or size mismatch. A missing marker is an
//! error: there is no default and no partial success.

const std = @import("std");
const common = @import("common.zig");
const markers_mod = @import("markers.zig");
const scenario = @import("scenario.zig");

const Writer = std.Io.Writer;

/// Host-side caps. The guest's `ulimit -f` is set just above these so a
/// runaway program dies on SIGXFSZ and the host still sees over-cap bytes.
pub const max_output_bytes: u64 = 1024 * 1024;
pub const max_error_bytes: u64 = 256 * 1024;
pub const settle_seconds = 1;
pub const stop_seconds = 30;
pub const setup_exit: u8 = 45;
pub const program_exit: u8 = 46;
pub const max_error_line_bytes = 240;
pub const max_error_read_bytes = 4096;

/// `ulimit -f` is expressed in 512-byte blocks.
pub fn fileBlocks() u64 {
    return max_output_bytes / 512 + 2;
}

/// The bytes the guest writes through the heredoc. A heredoc always ends its
/// content with a newline, so the byte form of a program that does not end in
/// one gains exactly one; the host hashes the same bytes.
pub fn normalizedProgram(allocator: std.mem.Allocator, program: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, program, "\n")) return program;
    return std.mem.concat(allocator, u8, &.{ program, "\n" });
}

fn containsLine(text: []const u8, needle: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, needle)) return true;
    }
    return false;
}

/// Pick a heredoc terminator that cannot appear in the program, so a program
/// containing the default token cannot terminate its own file early.
pub fn heredocDelimiter(allocator: std.mem.Allocator, program: []const u8, id: []const u8) ![]const u8 {
    var text = std.ArrayList(u8).empty;
    try text.appendSlice(allocator, "XSPROF_BPF_EOF_");
    try text.appendSlice(allocator, id);
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        if (!containsLine(program, text.items)) return text.toOwnedSlice(allocator);
        try text.append(allocator, '_');
    }
    return error.DelimiterConflict;
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Guest setup, emitted after the tracefs proof and before the mutation trap:
/// install bpftrace, create the shared output directory, write every program
/// at 0600, and publish the guest-side sha256.
pub fn appendSetup(allocator: std.mem.Allocator, w: *Writer, programs: []const scenario.BpfProgram) !void {
    if (programs.len == 0) return;
    try w.writeAll(
        \\bpf_alive=
        \\if ! command -v bpftrace >/dev/null 2>&1; then
        \\  if ! apk add --no-cache bpftrace >/tmp/xsprof-apk.log 2>&1; then
        \\    echo "xsprof-lab: cannot install bpftrace: $(head -n 1 /tmp/xsprof-apk.log)" >&2
        \\    exit 45
        \\  fi
        \\fi
        \\command -v bpftrace >/dev/null 2>&1 || { echo "xsprof-lab: bpftrace is not on PATH after install" >&2; exit 45; }
        \\mkdir -p /share/bpf
        \\
    );
    for (programs, 0..) |program, index| {
        const bytes = try normalizedProgram(allocator, program.program);
        const delimiter = try heredocDelimiter(allocator, program.program, program.id);
        try w.print("cat > /tmp/bpf-{s}.bt <<'{s}'\n", .{ program.id, delimiter });
        try w.writeAll(bytes);
        try w.print("{s}\n", .{delimiter});
        try w.print("chmod 0600 /tmp/bpf-{s}.bt\n", .{program.id});
        try w.print("bpf_{d}_sha=$(sha256sum /tmp/bpf-{s}.bt | cut -d' ' -f1)\n", .{ index, program.id });
        try w.print("printf 'XSPROF bpf{d}_sha=%s\\n' \"$bpf_{d}_sha\"\n", .{ index, index });
    }
}

/// Guest start, emitted after the mutations and before the recorder: run each
/// program quietly in the background, then settle long enough to catch a
/// verifier/attach failure before the window starts.
pub fn appendStart(w: *Writer, programs: []const scenario.BpfProgram) !void {
    if (programs.len == 0) return;
    try w.writeAll(
        \\bpf_running() {
        \\  [ -r "/proc/$1/stat" ] || return 1
        \\  _bpf_state=$(awk '{ sub(/^[^)]*\) /, ""); print $1 }' "/proc/$1/stat" 2>/dev/null) || return 1
        \\  [ "$_bpf_state" != "Z" ]
        \\}
        \\
    );
    for (programs, 0..) |program, index| {
        try w.print("( ulimit -f {d}; exec bpftrace -q /tmp/bpf-{s}.bt ) > /share/bpf/{s}.txt 2> /share/bpf/{s}.err &\n", .{
            fileBlocks(), program.id, program.id, program.id,
        });
        try w.print("bpf_pid{d}=$!\n", .{index});
        try w.print("bpf_alive=\"$bpf_alive $bpf_pid{d}\"\n", .{index});
    }
    try w.print("sleep {d}\n", .{settle_seconds});
    try w.writeAll("bpf_abort=0\n");
    for (programs, 0..) |_, index| {
        try w.print(
            "if bpf_running \"$bpf_pid{d}\"; then\n" ++
                "  bpf_ran{d}=1\n" ++
                "  printf 'XSPROF bpf{d}_attached=1\\n'\n" ++
                "else\n" ++
                "  bpf_ran{d}=0\n" ++
                "  if wait \"$bpf_pid{d}\"; then bpf_exit{d}=0; else bpf_exit{d}=$?; fi\n" ++
                "  printf 'XSPROF bpf{d}_attached=0\\n'\n" ++
                "  printf 'XSPROF bpf{d}_exit=%s\\n' \"$bpf_exit{d}\"\n" ++
                "  bpf_abort=1\n" ++
                "fi\n",
            .{ index, index, index, index, index, index, index, index, index, index },
        );
    }
}

/// Guest stop, emitted after the recorder: SIGINT each program so maps dump,
/// bound the wait for every process, record its exit status, and refuse when a
/// program never attached or died before the window closed.
pub fn appendStop(w: *Writer, programs: []const scenario.BpfProgram) !void {
    if (programs.len == 0) return;
    for (programs, 0..) |_, index| {
        try w.print(
            "if bpf_running \"$bpf_pid{d}\"; then\n" ++
                "  printf 'XSPROF bpf{d}_early=0\\n'\n" ++
                "  kill -INT \"$bpf_pid{d}\" 2>/dev/null || true\n" ++
                "  _bpf_killed=0\n" ++
                "  _bpf_wait=0\n" ++
                "  while bpf_running \"$bpf_pid{d}\" && [ \"$_bpf_wait\" -lt {d} ]; do\n" ++
                "    _bpf_wait=$((_bpf_wait + 1))\n" ++
                "    sleep 1\n" ++
                "  done\n" ++
                "  if bpf_running \"$bpf_pid{d}\"; then kill -KILL \"$bpf_pid{d}\" 2>/dev/null || true; _bpf_killed=1; fi\n" ++
                "  if wait \"$bpf_pid{d}\"; then bpf_exit{d}=0; else bpf_exit{d}=$?; fi\n" ++
                "  printf 'XSPROF bpf{d}_exit=%s\\n' \"$bpf_exit{d}\"\n" ++
                "  printf 'XSPROF bpf{d}_killed=%s\\n' \"$_bpf_killed\"\n" ++
                "elif [ \"$bpf_ran{d}\" -eq 1 ]; then\n" ++
                "  printf 'XSPROF bpf{d}_early=1\\n'\n" ++
                "  if wait \"$bpf_pid{d}\"; then bpf_exit{d}=0; else bpf_exit{d}=$?; fi\n" ++
                "  printf 'XSPROF bpf{d}_exit=%s\\n' \"$bpf_exit{d}\"\n" ++
                "fi\n",
            .{
                index, index, index, index, stop_seconds,
                index, index, index, index, index,
                index, index, index, index, index,
                index, index, index, index, index,
            },
        );
    }
    // Every program is stopped and reaped above, so the EXIT trap has nothing
    // left to kill; clearing the list also keeps a recycled PID out of the
    // trap's SIGKILL path.
    try w.writeAll(
        \\bpf_alive=
        \\if [ "$bpf_abort" -ne 0 ]; then
        \\  echo "xsprof-lab: a bpftrace program did not attach; see /share/bpf" >&2
        \\  exit 46
        \\fi
        \\
    );
}

fn fileSize(io: std.Io, path: []const u8) !u64 {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    return (try file.stat(io)).size;
}

/// The first informative line of a bounded error file, capped for one-line
/// refusal messages. The read goes through the verified guest-file boundary;
/// missing, oversized, and non-regular files keep their own wording.
fn firstErrorLine(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const bytes = common.readGuestFileAlloc(io, allocator, path, max_error_read_bytes) catch |err| switch (err) {
        error.FileNotFound => return "",
        error.FileTooBig => return "error output is larger than 4 KiB",
        error.NotRegular => return "error output is not a regular file",
        error.UnstableGuestFile => return "error output changed while being read",
        else => return err,
    };
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        return line[0..@min(line.len, max_error_line_bytes)];
    }
    return "no error output";
}

pub const Row = struct {
    id: []const u8,
    sha256: []const u8,
    attached: bool,
    early: bool,
    exit: i64,
    output: []const u8,
    output_bytes: u64,
    err: []const u8,
    error_bytes: u64,
};

pub const Collected = struct {
    rows: []Row,
    /// The first refusal across programs, in scenario order; null on success.
    failure: ?[]const u8,
};

const GuestCopy = enum { ok, missing, too_big, not_regular, unstable };

fn copyGuestEvidence(io: std.Io, source: []const u8, dest: []const u8, max_bytes: u64) !GuestCopy {
    _ = common.copyGuestFile(io, source, dest, max_bytes) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.FileTooBig => return .too_big,
        error.NotRegular => return .not_regular,
        error.UnstableGuestFile => return .unstable,
        else => return err,
    };
    return .ok;
}

fn errorDetail(io: std.Io, allocator: std.mem.Allocator, state: GuestCopy, path: []const u8) ![]const u8 {
    return switch (state) {
        .ok => try firstErrorLine(io, allocator, path),
        .missing => "no error output",
        .too_big => "error output is larger than the 256 KiB cap",
        .not_regular => "error output is not a regular file",
        .unstable => "error output changed while it was copied",
    };
}

/// Verify and copy the guest's bpftrace evidence into `DIR/lab/bpf/`. The
/// rows are sorted by id for `bpf.jsonl`; a refusal is also returned with the
/// rows it could prove, so a rejected program still leaves verifier evidence.
pub fn collect(
    io: std.Io,
    allocator: std.mem.Allocator,
    lab_dir: []const u8,
    share_dir: []const u8,
    programs: []const scenario.BpfProgram,
    markers: *const markers_mod.Markers,
) !Collected {
    const out_dir = try std.fmt.allocPrint(allocator, "{s}/bpf", .{lab_dir});
    std.Io.Dir.createDirAbsolute(io, out_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const rows = try allocator.alloc(Row, programs.len);
    var failure: ?[]const u8 = null;
    for (programs, 0..) |program, index| {
        var sha_key_buffer: [48]u8 = undefined;
        var attached_key_buffer: [48]u8 = undefined;
        var early_key_buffer: [48]u8 = undefined;
        var exit_key_buffer: [48]u8 = undefined;
        const sha_key = try std.fmt.bufPrint(&sha_key_buffer, "bpf{d}_sha", .{index});
        const attached_key = try std.fmt.bufPrint(&attached_key_buffer, "bpf{d}_attached", .{index});
        const early_key = try std.fmt.bufPrint(&early_key_buffer, "bpf{d}_early", .{index});
        const exit_key = try std.fmt.bufPrint(&exit_key_buffer, "bpf{d}_exit", .{index});

        const guest_sha = markers.get(sha_key) orelse return error.MissingMarker;
        const attached_text = markers.get(attached_key) orelse return error.MissingMarker;
        const exit_text = markers.get(exit_key) orelse return error.MissingMarker;
        const exit_value = std.fmt.parseInt(i64, exit_text, 10) catch return error.InvalidMarker;
        const attached = std.mem.eql(u8, attached_text, "1");
        var early = false;
        if (attached) {
            const early_text = markers.get(early_key) orelse return error.MissingMarker;
            early = !std.mem.eql(u8, early_text, "0");
        }
        var killed = false;
        if (attached and !early) {
            var killed_key_buffer: [48]u8 = undefined;
            const killed_key = try std.fmt.bufPrint(&killed_key_buffer, "bpf{d}_killed", .{index});
            const killed_text = markers.get(killed_key) orelse return error.MissingMarker;
            killed = !std.mem.eql(u8, killed_text, "0");
        }

        const program_bytes = try normalizedProgram(allocator, program.program);
        const digest = sha256Hex(program_bytes);
        const host_sha = try allocator.dupe(u8, &digest);
        const bt_path = try std.fmt.allocPrint(allocator, "{s}/bpf/{s}.bt", .{ lab_dir, program.id });
        try writeAll(io, bt_path, program_bytes);

        const output_rel = try std.fmt.allocPrint(allocator, "bpf/{s}.txt", .{program.id});
        const error_rel = try std.fmt.allocPrint(allocator, "bpf/{s}.err", .{program.id});
        const output_dest = try std.fmt.allocPrint(allocator, "{s}/bpf/{s}.txt", .{ lab_dir, program.id });
        const error_dest = try std.fmt.allocPrint(allocator, "{s}/bpf/{s}.err", .{ lab_dir, program.id });
        const output_source = try std.fmt.allocPrint(allocator, "{s}/bpf/{s}.txt", .{ share_dir, program.id });
        const error_source = try std.fmt.allocPrint(allocator, "{s}/bpf/{s}.err", .{ share_dir, program.id });

        const output_state = try copyGuestEvidence(io, output_source, output_dest, max_output_bytes);
        const error_state = try copyGuestEvidence(io, error_source, error_dest, max_error_bytes);
        var output_bytes: u64 = 0;
        var error_bytes: u64 = 0;
        if (output_state == .ok) output_bytes = try fileSize(io, output_dest);
        if (error_state == .ok) error_bytes = try fileSize(io, error_dest);

        var row_failure: ?[]const u8 = null;
        if (!attached) {
            const detail = try errorDetail(io, allocator, error_state, error_dest);
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" did not attach: {s}", .{ program.id, detail });
        } else if (early) {
            const detail = try errorDetail(io, allocator, error_state, error_dest);
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" exited before the window closed (exit {d}): {s}", .{ program.id, exit_value, detail });
        } else if (killed) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" did not stop on SIGINT; its map output may be incomplete", .{program.id});
        } else if (output_state == .missing) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" wrote no output file", .{program.id});
        } else if (output_state == .not_regular) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" output is not a regular file", .{program.id});
        } else if (output_state == .unstable) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" output changed while it was copied", .{program.id});
        } else if (error_state == .missing) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" wrote no error file", .{program.id});
        } else if (error_state == .not_regular) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" error output is not a regular file", .{program.id});
        } else if (error_state == .unstable) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" error output changed while it was copied", .{program.id});
        } else if (output_state == .too_big) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" output is over the {d}-byte cap", .{ program.id, max_output_bytes });
        } else if (error_state == .too_big) {
            row_failure = try std.fmt.allocPrint(allocator, "bpftrace \"{s}\" error output is over the {d}-byte cap", .{ program.id, max_error_bytes });
        } else if (!std.mem.eql(u8, guest_sha, host_sha)) {
            row_failure = try std.fmt.allocPrint(allocator, "the guest hashed bpf program \"{s}\" differently", .{program.id});
        }
        if (failure == null) failure = row_failure;
        rows[index] = .{
            .id = program.id,
            .sha256 = host_sha,
            .attached = attached,
            .early = early,
            .exit = exit_value,
            .output = output_rel,
            .output_bytes = output_bytes,
            .err = error_rel,
            .error_bytes = error_bytes,
        };
    }
    std.mem.sort(Row, rows, {}, struct {
        fn lessThan(_: void, a: Row, b: Row) bool {
            return std.mem.order(u8, a.id, b.id) == .lt;
        }
    }.lessThan);
    return .{ .rows = rows, .failure = failure };
}

fn writeAll(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

const testing = std.testing;

fn tmpRoot(tmp: *std.testing.TmpDir, allocator: std.mem.Allocator) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..len]);
}

fn touch(path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(std.testing.io, path, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
}

fn markerMap(allocator: std.mem.Allocator, entries: []const [2][]const u8) !markers_mod.Markers {
    var markers = markers_mod.Markers{ .map = std.StringHashMap([]const u8).init(allocator) };
    for (entries) |entry| try markers.map.put(entry[0], entry[1]);
    return markers;
}

test "sha256 hex matches the canonical vector" {
    try testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &sha256Hex("abc"),
    );
}

test "program bytes gain exactly one trailing newline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try testing.expectEqualStrings("BEGIN {}\n", try normalizedProgram(allocator, "BEGIN {}"));
    try testing.expectEqualStrings("BEGIN {}\n", try normalizedProgram(allocator, "BEGIN {}\n"));
}

test "heredoc delimiter avoids a program that contains the default token" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const delimiter = try heredocDelimiter(allocator, "BEGIN {}\nXSPROF_BPF_EOF_p1\n", "p1");
    try testing.expectEqualStrings("XSPROF_BPF_EOF_p1_", delimiter);
}

test "guest fragment quotes programs literally and bounds the wait" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const programs = [_]scenario.BpfProgram{
        .{ .id = "p1", .program = "BEGIN { printf(\"$HOME 'x' %s\\n\", comm); }\n" },
    };
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    try appendSetup(allocator, &text.writer, &programs);
    try appendStart(&text.writer, &programs);
    try appendStop(&text.writer, &programs);
    const script = text.written();
    try testing.expect(std.mem.indexOf(u8, script, "cat > /tmp/bpf-p1.bt <<'XSPROF_BPF_EOF_p1'") != null);
    try testing.expect(std.mem.indexOf(u8, script, "$HOME 'x' %s") != null);
    try testing.expect(std.mem.indexOf(u8, script, "chmod 0600 /tmp/bpf-p1.bt") != null);
    try testing.expect(std.mem.indexOf(u8, script, "( ulimit -f 2050; exec bpftrace -q /tmp/bpf-p1.bt )") != null);
    try testing.expect(std.mem.indexOf(u8, script, "kill -INT \"$bpf_pid0\"") != null);
    try testing.expect(std.mem.indexOf(u8, script, "if wait \"$bpf_pid0\"; then") != null);
    try testing.expect(std.mem.indexOf(u8, script, "exit 46") != null);
}

test "collect copies bounded evidence and accepts an attached program" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const lab_dir = try std.fmt.allocPrint(allocator, "{s}/lab", .{root});
    const share_dir = try std.fmt.allocPrint(allocator, "{s}/share", .{root});
    const share_bpf = try std.fmt.allocPrint(allocator, "{s}/bpf", .{share_dir});
    try std.Io.Dir.createDirAbsolute(testing.io, lab_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_bpf, .default_dir);
    const output_source = try std.fmt.allocPrint(allocator, "{s}/p1.txt", .{share_bpf});
    const error_source = try std.fmt.allocPrint(allocator, "{s}/p1.err", .{share_bpf});
    try touch(output_source, "@[swapper] = 3\n");
    try touch(error_source, "");

    const program = "BEGIN {}\n";
    const digest = sha256Hex(program);
    var markers = try markerMap(allocator, &.{
        .{ "bpf0_sha", &digest },
        .{ "bpf0_attached", "1" },
        .{ "bpf0_early", "0" },
        .{ "bpf0_exit", "0" },
        .{ "bpf0_killed", "0" },
    });
    defer markers.deinit();
    const programs = [_]scenario.BpfProgram{.{ .id = "p1", .program = program }};
    const collected = try collect(testing.io, allocator, lab_dir, share_dir, &programs, &markers);
    try testing.expect(collected.failure == null);
    try testing.expectEqual(@as(usize, 1), collected.rows.len);
    try testing.expectEqualStrings("p1", collected.rows[0].id);
    try testing.expectEqual(true, collected.rows[0].attached);
    try testing.expectEqual(@as(u64, 15), collected.rows[0].output_bytes);
    try testing.expectEqualStrings("bpf/p1.txt", collected.rows[0].output);
    const bt_path = try std.fmt.allocPrint(allocator, "{s}/bpf/p1.bt", .{lab_dir});
    const bt = try std.Io.Dir.cwd().readFileAlloc(testing.io, bt_path, allocator, .limited(1024));
    try testing.expectEqualStrings(program, bt);
}

test "collect refuses a program that never attached and keeps its error line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const lab_dir = try std.fmt.allocPrint(allocator, "{s}/lab", .{root});
    const share_dir = try std.fmt.allocPrint(allocator, "{s}/share", .{root});
    const share_bpf = try std.fmt.allocPrint(allocator, "{s}/bpf", .{share_dir});
    try std.Io.Dir.createDirAbsolute(testing.io, lab_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_bpf, .default_dir);
    try touch(try std.fmt.allocPrint(allocator, "{s}/p1.txt", .{share_bpf}), "");
    try touch(try std.fmt.allocPrint(allocator, "{s}/p1.err", .{share_bpf}), "stdin:1:1-14: ERROR: Unknown probe type\n");

    const program = "nope:probe { }\n";
    const digest = sha256Hex(program);
    var markers = try markerMap(allocator, &.{
        .{ "bpf0_sha", &digest },
        .{ "bpf0_attached", "0" },
        .{ "bpf0_exit", "1" },
    });
    defer markers.deinit();
    const programs = [_]scenario.BpfProgram{.{ .id = "p1", .program = program }};
    const collected = try collect(testing.io, allocator, lab_dir, share_dir, &programs, &markers);
    try testing.expect(collected.failure != null);
    try testing.expect(std.mem.indexOf(u8, collected.failure.?, "did not attach") != null);
    try testing.expect(std.mem.indexOf(u8, collected.failure.?, "Unknown probe type") != null);
    try testing.expectEqual(false, collected.rows[0].attached);
}

test "missing markers are an error, not a default" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const lab_dir = try std.fmt.allocPrint(allocator, "{s}/lab", .{root});
    const share_dir = try std.fmt.allocPrint(allocator, "{s}/share", .{root});
    try std.Io.Dir.createDirAbsolute(testing.io, lab_dir, .default_dir);
    var markers = try markerMap(allocator, &.{.{ "bpf0_attached", "1" }});
    defer markers.deinit();
    const programs = [_]scenario.BpfProgram{.{ .id = "p1", .program = "BEGIN {}\n" }};
    try testing.expectError(error.MissingMarker, collect(testing.io, allocator, lab_dir, share_dir, &programs, &markers));
}

test "collect refuses a program that dies before the window closes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const lab_dir = try std.fmt.allocPrint(allocator, "{s}/lab", .{root});
    const share_dir = try std.fmt.allocPrint(allocator, "{s}/share", .{root});
    try std.Io.Dir.createDirAbsolute(testing.io, lab_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, try std.fmt.allocPrint(allocator, "{s}/bpf", .{share_dir}), .default_dir);
    try touch(try std.fmt.allocPrint(allocator, "{s}/bpf/p1.txt", .{share_dir}), "");
    try touch(try std.fmt.allocPrint(allocator, "{s}/bpf/p1.err", .{share_dir}), "lost trace\n");
    const program = "BEGIN {}\n";
    const digest = sha256Hex(program);
    var markers = try markerMap(allocator, &.{
        .{ "bpf0_sha", &digest },
        .{ "bpf0_attached", "1" },
        .{ "bpf0_early", "1" },
        .{ "bpf0_exit", "0" },
    });
    defer markers.deinit();
    const programs = [_]scenario.BpfProgram{.{ .id = "p1", .program = program }};
    const collected = try collect(testing.io, allocator, lab_dir, share_dir, &programs, &markers);
    try testing.expect(collected.failure != null);
    try testing.expect(std.mem.indexOf(u8, collected.failure.?, "before the window closed") != null);
    try testing.expect(std.mem.indexOf(u8, collected.failure.?, "lost trace") != null);
}

test "collect refuses over-cap output and sorts rows by id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const lab_dir = try std.fmt.allocPrint(allocator, "{s}/lab", .{root});
    const share_dir = try std.fmt.allocPrint(allocator, "{s}/share", .{root});
    const share_bpf = try std.fmt.allocPrint(allocator, "{s}/bpf", .{share_dir});
    try std.Io.Dir.createDirAbsolute(testing.io, lab_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_bpf, .default_dir);
    const oversized = try testing.allocator.alloc(u8, max_output_bytes + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try touch(try std.fmt.allocPrint(allocator, "{s}/p1.txt", .{share_bpf}), "small\n");
    try touch(try std.fmt.allocPrint(allocator, "{s}/p1.err", .{share_bpf}), "");
    try touch(try std.fmt.allocPrint(allocator, "{s}/p2.txt", .{share_bpf}), oversized);
    try touch(try std.fmt.allocPrint(allocator, "{s}/p2.err", .{share_bpf}), "");

    const second = "BEGIN {}\n";
    const first = "END {}\n";
    const second_sha = sha256Hex(second);
    const first_sha = sha256Hex(first);
    var markers = try markerMap(allocator, &.{
        .{ "bpf0_sha", &second_sha },
        .{ "bpf0_attached", "1" },
        .{ "bpf0_early", "0" },
        .{ "bpf0_exit", "0" },
        .{ "bpf0_killed", "0" },
        .{ "bpf1_sha", &first_sha },
        .{ "bpf1_attached", "1" },
        .{ "bpf1_early", "0" },
        .{ "bpf1_exit", "0" },
        .{ "bpf1_killed", "0" },
    });
    defer markers.deinit();
    const programs = [_]scenario.BpfProgram{
        .{ .id = "p2", .program = second },
        .{ .id = "p1", .program = first },
    };
    const collected = try collect(testing.io, allocator, lab_dir, share_dir, &programs, &markers);
    try testing.expectEqualStrings("p1", collected.rows[0].id);
    try testing.expectEqualStrings("p2", collected.rows[1].id);
    try testing.expectEqual(true, collected.rows[1].attached);
    // The verified copy refuses an over-cap file before creating the evidence
    // copy, so the row records zero bytes and the destination never exists.
    try testing.expectEqual(@as(u64, 0), collected.rows[1].output_bytes);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(testing.io, try std.fmt.allocPrint(allocator, "{s}/bpf/p2.txt", .{lab_dir}), .{}),
    );
    try testing.expect(collected.failure != null);
    try testing.expect(std.mem.indexOf(u8, collected.failure.?, "cap") != null);
}

test "collect refuses a program the SIGKILL bound had to stop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmpRoot(&tmp, allocator);
    const lab_dir = try std.fmt.allocPrint(allocator, "{s}/lab", .{root});
    const share_dir = try std.fmt.allocPrint(allocator, "{s}/share", .{root});
    const share_bpf = try std.fmt.allocPrint(allocator, "{s}/bpf", .{share_dir});
    try std.Io.Dir.createDirAbsolute(testing.io, lab_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_dir, .default_dir);
    try std.Io.Dir.createDirAbsolute(testing.io, share_bpf, .default_dir);
    try touch(try std.fmt.allocPrint(allocator, "{s}/p1.txt", .{share_bpf}), "");
    try touch(try std.fmt.allocPrint(allocator, "{s}/p1.err", .{share_bpf}), "");
    const program = "BEGIN {}\n";
    const digest = sha256Hex(program);
    var markers = try markerMap(allocator, &.{
        .{ "bpf0_sha", &digest },
        .{ "bpf0_attached", "1" },
        .{ "bpf0_early", "0" },
        .{ "bpf0_exit", "137" },
        .{ "bpf0_killed", "1" },
    });
    defer markers.deinit();
    const programs = [_]scenario.BpfProgram{.{ .id = "p1", .program = program }};
    const collected = try collect(testing.io, allocator, lab_dir, share_dir, &programs, &markers);
    try testing.expect(collected.failure != null);
    try testing.expect(std.mem.indexOf(u8, collected.failure.?, "did not stop on SIGINT") != null);
    try testing.expectEqual(@as(i64, 137), collected.rows[0].exit);
}
