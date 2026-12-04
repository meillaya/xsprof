# Zig 0.17 API notes used by this repository

Pinned toolchain: **0.17.0**, fetched and verified by `./tools/bootstrap.sh`
into `.tools/zig-0.17.0/` and invoked through `./tools/zig`
(`XSPROF_ZIG` overrides it for hermetic Nix/CI builds). The canonical reference
is the pinned toolchain itself (`./tools/zig env` → `lib_dir`).

## Entrypoints and process

- Executables use `pub fn main(init: std.process.Init) !void`.
- `init.minimal.args.toSlice(arena)` yields argv; `init.arena`, `init.gpa`,
  `init.io`, and `init.environ_map` are process facilities.
- Stdout/stderr use `std.Io.File.Writer.init(.stdout(), io, &buffer)` and
  `interface.flush()`.
- `std.process.run` with `.environ_map`, `.stdout_limit`, and `.stderr_limit`
  is the bounded child-process helper (smolvm).

## Language/build changes observed while porting

- `@backingInt` / `@fromBackingInt` for explicit backing integers.
- Array multiplication syntax is gone; use `std.mem.zeroes([N]T)`.
- `void{}` is gone; use `.{}`.
- `@hasDecl` is true only for public declarations.
- `std.lang.Optimize` replaces `std.lang.OptimizeMode`.

## Facilities this repository relies on

- `std.Io` / `std.Io.Dir` / `std.Io.File` for paths, bounded reads, streaming
  writers, and the guest-file boundary. `statFile` accepts an absolute
  `sub_path`; `follow_symlinks = false` is the lstat form.
- `std.json` for untrusted scenario/workload parsing (bounded depth/size); the
  canonical writer remains hand-written in `src/core/json.zig`.
- `std.Thread`, `std.atomic.Value`, and `std.atomic.spinLoopHint` in the guest
  workload runner.
- Direct `std.os.linux` syscalls (`clock_gettime`, `clock_nanosleep`,
  `sched_setaffinity`, `mknod` in a Linux-only test) in the guest binaries.
  The host CLI stays portable.
- `std.crypto.hash.sha2.Sha256` for kernel/workload/agent hashes.

## Known gaps

- Exact float/integer text formatting must match canonical wire bytes; see
  `src/core/json.zig` and its tests.
- Any stdlib drift on a Zig upgrade must be resolved against the pinned
  stdlib, not guessed.
- Do not reintroduce vendored stdlib text, `@cImport`, or a C shim.
