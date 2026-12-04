# xsprof

**A reproducible two-arm A/B lab for Linux scheduling changes.**

`xsprof` boots the same periodic workload on two microVMs — a baseline and a
candidate — each with its own kernel library, interleaves the runs, measures
wake-to-run latency and missed deadlines from inside the guest, and decides
**PASS / FAIL / INCONCLUSIVE** against a measured noise floor.

The host only orchestrates. Every mutation happens inside a guest VM, and the
host writes canonical evidence next to the two windows.

> The 1.0 profiler/viewer release is archived on the `archive/xsprof-1.0`
> branch. `main` is the A/B product line.

Current release: **2.0.0** (2026-12-04).

## Why

A scheduler change is a distribution shift, not a single number. Boot-to-boot
and run-to-run variance is often larger than the effect you are chasing.
`xsprof` therefore:

- boots **both kernels as separate microVMs** (no branch/cross-kernel reuse);
- runs the same workload with absolute `CLOCK_MONOTONIC` deadlines;
- **interleaves** baseline/candidate runs so drift affects both arms;
- compares per-arm **medians** and only calls a regression a FAIL when it
  exceeds both the scenario threshold and the **baseline noise floor**;
- writes the raw per-run workload JSON, so the decision can be audited.

## Requirements

- Linux with `/dev/kvm`.
- [smolvm](https://github.com/smol-machines/smolvm) `1.38.x` (KVM microVMs).
- Two libkrunfw kernel libraries: a baseline and a candidate. The repository's
  kernel recipe lives in `lab/kernel/`; builds land in
  `lab/kernel/build/libkrunfw/` and `lab/kernel/build/candidate/`.
- Zig 0.17.0 (the repository pins it through `./tools/zig`).
- Optional: Nix (`nix build .#xsprof`).

## Build

```sh
./tools/zig build
```

This installs three binaries:

| binary | purpose |
|:---|:---|
| `zig-out/bin/xsprof` | host CLI: scenario, smolvm, evidence, decision |
| `zig-out/bin/xsprof-guest` | static guest capture agent (optional window) |
| `zig-out/bin/xsprof-workload` | static periodic-workload runner (guest) |

The two guest binaries are static x86_64-linux-musl and are mounted into the
VM from the host share.

## Run

```sh
xsprof ab fixtures/ab/smoke.scenario.json --out out/
```

The committed fixture points at the kernel paths built by the lab recipe. A
minimal scenario:

```json
{
  "schema": "xsprof/ab-scenario/v1",
  "runs": 3,
  "vm": {"image": "alpine", "cpus": 4, "memory_mib": 4096},
  "baseline": {"kernel_lib": "lab/kernel/build/libkrunfw/libkrunfw.so.5.5.0"},
  "candidate": {
    "kernel_lib": "lab/kernel/build/candidate/libkrunfw/libkrunfw.so.5.5.0",
    "mutations": [
      {"id": "m1", "kind": "sysctl", "key": "kernel.sched_rr_timeslice_ms", "value": "100"}
    ]
  },
  "workload": {"threads": 4, "period_us": 1000, "seconds": 10, "warmup_seconds": 2, "load_threads": 2},
  "decide": {
    "wakeup_p99_max_regression_pct": 10,
    "missed_deadline_max": 0,
    "throughput_min_ratio": 0.95
  }
}
```

`schema`, `runs`, `vm`, `baseline`, `candidate`, `workload`, and `decide` are
required. `capture` and `mutations` are optional. Unknown fields are refused.
Paths are resolved against the current directory unless absolute.

### What the arms may change

- **Kernel library**: each arm boots its own `kernel_lib` from its own
  assembled `SMOLVM_LIB_DIR`. The arms never share a VM.
- **Mutations**: per-arm `sysctl` entries, allowlisted to `kernel.sched_*` and
  `vm.*`, applied and verified inside the guest and restored when the run ends.
  An arm may have no mutations.

### Optional capture

Add `"capture": {"tracepoints": ["sched/sched_switch", "sched/sched_wakeup"]}`
and the guest recorder runs beside the workload, writing
`<arm>/run-N/window.ndjson`. `sched/sched_switch` is required in the list.
Without `capture`, the workload's own measurements are the evidence.

## Pilot: trying a scheduler change

1. Build or obtain two libkrunfw libraries: the baseline kernel and your
   candidate. Point `baseline.kernel_lib` and `candidate.kernel_lib` at them;
   keep `vm`, `workload`, and `decide` identical to the configuration you are
   comparing against.
2. Copy `fixtures/ab/smoke.scenario.json`, raise `runs` to at least 5, and
   declare only the per-arm sysctl mutations you can justify. The two arms may
   also differ only by kernel library.
3. Run:

   ```sh
   ./tools/zig build
   ./zig-out/bin/xsprof ab my.scenario.json --out out/
   ```

4. Read `out/report.md` for the decision, then `out/lab/compare.json` for the
   per-arm medians, deltas, noise floor, and reasons. Open a per-run
   `workload.json` when a number looks surprising; that is the raw evidence.
5. Send feedback with the scenario file, `out/lab/`, `out/report.md`, the
   kernel library SHA-256 hashes, and the exact smolvm version. Do not send VM
   images or kernel builds.

Small samples and a quiet host matter: fewer than two runs per arm is
INCONCLUSIVE by construction, and background load inflates the noise floor.

## Evidence

```
out/
  baseline/run-1/workload.json      per-run canonical workload measurement
  baseline/run-1/guest.json         kernel, hashes, mutation ledger
  baseline/run-1/window.ndjson      only when capture is declared
  candidate/run-N/...
  lab/scenario.json                 canonical scenario
  lab/evidence.jsonl                one row per arm/run
  lab/compare.json                  deltas, noise floor, thresholds, decision
  report.md                         short human report
```

`workload.json` (written by the guest) contains the config, per-thread sample
counts, p50/p99/p999/max wake-to-run microseconds, missed deadlines, and the
aggregate. `compare.json` is canonical JSON: per-arm medians, `wakeup_p99_pct`,
`missed_deadlines`, `throughput_ratio`, `noise.wakeup_p99_pct`, the scenario
thresholds, and the reasons behind the decision.

## Decision

- Regressions are only compared **against the baseline noise floor**, computed
  as the baseline's p99 run-to-run spread. A change above the scenario
  threshold but inside the noise floor is **INCONCLUSIVE**; above both is
  **FAIL**.
- `missed_deadline_max` is an absolute candidate limit.
- `throughput_min_ratio` (optional) compares candidate/baseline completed
  periods per second.
- One run per arm cannot establish a noise floor and is **INCONCLUSIVE**.
- Missing or inconsistent evidence is a **REFUSE**, never a decision on partial
  data.

Exit codes: `0` PASS, `1` FAIL, `2` usage, `3` INCONCLUSIVE, `4` REFUSE.

## Refusals

No `/dev/kvm`; missing/unsupported smolvm; missing kernel library; missing
guest agent or workload runner; guest boot/exec failure; workload failure;
missing/inconsistent metrics; a kernel that changes between runs of one arm;
or identical arms (same kernel hash and same mutations). Refusals create no
output directory before the probe, and every created VM is stopped and deleted.

## Tests

```sh
./tools/zig build check          # format, limits, scripts, no-host-mutation, tests
./tools/zig build test           # unit, schema, and workload tests
./tools/zig build check-ci       # check + documentation links
./tools/zig build lab-smoke      # KVM-only real A/B gate (not CI)
```

The fake-smolvm tests exercise the full two-arm lifecycle without KVM.

## Safety

The host is read-only: no scheduler policy, `/proc`, `/sys`, tracefs, or
host BPF. Mutations are guest-only, declared in the scenario, and recorded.
Guest-produced files are read through a verified boundary (regular file,
non-following lstat, identity re-check, byte caps). No container runtime; no
product network beyond smolvm pulling its image. See `SECURITY.md` and
`docs/safety/`.

## License

See `LICENSE`. Security reports: `SECURITY.md`.
