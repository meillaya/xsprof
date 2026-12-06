# Repository guidance

## Project

`xsprof` is a **reproducible two-arm A/B lab for Linux scheduling changes**.
`xsprof ab SCENARIO --out DIR` boots the same periodic workload on a baseline
and a candidate microVM (different kernel libraries, optional per-arm sysctls),
interleaves the runs, measures wake-to-run latency and missed deadlines from
inside the guest, and writes canonical evidence plus a PASS / FAIL /
INCONCLUSIVE decision. The code is the design until the product is proven.

The host is read-only. The 1.0 profiler/viewer is archived on
`archive/xsprof-1.0`; there is no viewer, host recorder, daemon, or incident
surface on `main`.

## Hard rules

- **Zig 0.17.0 only.** Use `./tools/zig` (pins and bootstraps 0.17.0). Read
  the pinned toolchain's stdlib before guessing. No `@cImport`, no C shims.
- **Host read-only.** The host CLI never changes scheduler/memory policy,
  writes `/proc` or `/sys`, or issues a BPF syscall. The only allowlisted
  affinity call is `sched_setaffinity` in the guest-only workload binary.
  `qa/no_host_mutation.sh` enforces this.
- **Guest-only mutations.** Only the scenario's allowlisted `kernel.sched_*`
  and `vm.*` sysctls are written, only inside each arm's VM, and every value is
  verified and restored. No implicit mutation.
- **Two independent arms.** Each arm/run gets its own state dir, its own
  assembled `SMOLVM_LIB_DIR`, and its own VM. Never reuse a VM across kernels.
- **Pinned lab kernel.** `lab/kernel/` owns the libkrunfw recipe and the
  baseline/candidate builds. Do not substitute the host kernel.
- **No container runtime.** No podman, docker, or container image build path.
  smolvm boots microVMs directly.
- **Bounded untrusted input.** The scenario is bounded and unknown fields fail
  closed. Guest-produced files are read through the verified boundary in
  `src/lab/common.zig` (regular file, non-following lstat, fstat identity
  re-check, byte caps, exclusive 0600 destinations).
- **1,000-line responsibility limit.** `./tools/zig build lines` enforces it.
  `tests/**` and `*_test.zig` are exempt.
- **Canonical JSON.** Keys strictly ascending, compact separators, trailing
  newline. The scenario is schema-validated; every evidence document has a
  canonical-bytes test.
- **No viewer, no network surface.** No telemetry, no listener, no external
  assets. The only network use is smolvm pulling its guest image.
- **No committed evidence.** Keep the tracked tree small; `repo-size` enforces
  the budget.
- **Tag-first releases.** Publish from a pushed `vX.Y.Z` tag; fix forward.

## Commands

```sh
./tools/zig build              # CLI + static guest agent + static workload runner
./tools/zig build check        # fmt, lines, scripts, no-host-mutation, sizes, CLI smoke, tests
./tools/zig build check-ci     # check in the CI profile (no silent tool skips)
./tools/zig build docs-links   # every relative Markdown link resolves
./tools/zig build test         # unit, schema, workload tests
./tools/zig build lab-smoke    # KVM-only two-arm host gate (never in CI)
./tools/zig build sched-ext-smoke  # KVM scheduler lifecycle gate
./tools/zig build bisect-demo      # KVM bisect gate
./tools/zig build benchmark        # KVM benchmark run, evidence kept
./tools/zig build fmt-check
./tools/zig build lines
./tools/zig build script-syntax
./tools/zig build no-host-mutation
./tools/zig build repo-size
./tools/zig build cli-smoke
./tools/zig build run -- ab --help
```

`check` needs no KVM, display, Python, or root. The host gate needs KVM,
smolvm, and the two kernel builds.

## Layout

- `src/lab/` — scenario, backend probe, smolvm lifecycle, per-arm run,
  guest-file boundary, evidence, decision, orchestrator.
- `src/workload/` — the static periodic-workload runner (guest-only).
- `src/guest/` — the static optional capture agent (guest-only).
- `src/capture/`, `src/core/`, `src/os/linux/`, `src/analyze/aggregates.zig` —
  the minimal guest capture/event path used by `xsprof-guest`.
- `src/cli/` — `ab`, help, version, exit codes.
- `schemas/xsprof/ab-scenario.v1.schema.json` — the scenario contract;
  `fixtures/ab/` — committed examples.
- `qa/` — shell gates; `nix/` — the Nix package.
- `docs/` — the reference documentation; `docs/README.md` is its index.
- `lab/kernel/` — libkrunfw recipe owned by the kernel work; never edited here.

## Current phase

Product 2.3.0: the two-arm A/B lab is the only surface, led by the sched_ext
arm. Prefer a working, well-evidenced release over preserving legacy profiler
surfaces. When code and README disagree, fix the smaller error.

`docs/` is the reference documentation and `README.md` is the front page; keep
the index current and run `./tools/zig build docs-links` after adding a page.
Re-run `./tools/zig build check` after any behavior change; `check-ci` before a
release.
