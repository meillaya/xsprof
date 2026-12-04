# Two-arm A/B lab

`xsprof ab` compares two Linux kernels (or one kernel with different per-arm
sysctls) on the same synthetic scheduling workload.

## Prerequisites

1. Linux with `/dev/kvm`.
2. smolvm `1.38.x` on `PATH`, or `XSPROF_SMOLVM=/path/to/smolvm`.
3. The baseline and candidate libkrunfw libraries. The repository recipe lives
   in `lab/kernel/`; builds normally land at
   `lab/kernel/build/libkrunfw/libkrunfw.so.5.5.0` and
   `lab/kernel/build/candidate/libkrunfw/libkrunfw.so.5.5.0`. Any two compatible
   libraries work; they are copied into per-arm `SMOLVM_LIB_DIR`s.
4. The built binaries: `./tools/zig build` produces `zig-out/bin/xsprof`,
   `zig-out/bin/xsprof-guest`, and `zig-out/bin/xsprof-workload`.

## One command

```sh
xsprof ab fixtures/ab/smoke.scenario.json --out out/
```

The command boots one baseline and one candidate VM per run, alternating which
arm goes first, and prints the decision:

```
ab: PASS out (baseline p99 42 us, candidate p99 45 us, delta 7.1%, noise 3.0%)
```

Exit codes: `0` PASS, `1` FAIL, `2` usage, `3` INCONCLUSIVE, `4` REFUSE.

## Scenario reference

`xsprof/ab-scenario/v1`, canonical JSON, 64 KiB maximum, unknown fields
refused. Relative paths resolve against the current working directory.

| field | meaning | bounds |
|:---|:---|:---|
| `schema` | contract discriminator | `xsprof/ab-scenario/v1` |
| `runs` | runs per arm (interleaved) | 1..20 |
| `vm.image` | smolvm image | 1..128 chars, e.g. `alpine` |
| `vm.cpus` | guest CPUs | 1..64 |
| `vm.memory_mib` | guest memory | 128..131072 |
| `baseline.kernel_lib` | baseline libkrunfw | 1..1024 chars |
| `candidate.kernel_lib` | candidate libkrunfw | 1..1024 chars |
| `baseline.mutations` / `candidate.mutations` | optional sysctls | ≤8 each |
| `workload.threads` | periodic threads | 1..64 |
| `workload.period_us` | period | 100..1,000,000 µs |
| `workload.seconds` | measured window | 1..600 s |
| `workload.warmup_seconds` | discarded warmup | 0..600, less than `seconds` |
| `workload.load_threads` | optional spin load | 0..64 |
| `capture.tracepoints` | optional recorder events | 1..3; `sched/sched_switch` required |
| `decide.wakeup_p99_max_regression_pct` | allowed candidate p99 regression | 0..1000 |
| `decide.missed_deadline_max` | absolute candidate missed-deadline limit | 0..1e9 |
| `decide.throughput_min_ratio` | optional candidate/baseline period ratio | 0..1 |

Mutations are `{"id", "kind": "sysctl", "key", "value"}`. Keys are exactly
`kernel.sched_*` or `vm.*`; values are decimal strings. 2.0.0 applies sysctls
only and refuses other kinds. Every mutation is applied, verified, and
restored inside the arm's guest; a failed apply or restore refuses the run.

`capture` runs the static guest recorder beside the workload and stores the
window under the run directory. Without it, the workload's own measurements
are the evidence.

## Evidence

```
out/
  baseline/run-1/workload.json
  baseline/run-1/guest.json
  baseline/run-1/window.ndjson          (capture only)
  candidate/run-N/...
  lab/scenario.json
  lab/evidence.jsonl
  lab/compare.json
  report.md
```

- `workload.json` is written by the guest runner: config, per-thread sample
  and missed counts, aggregate p50/p99/p999/max wake-to-run microseconds, and
  elapsed measured microseconds.
- `guest.json` is written by the host from the guest's own facts: kernel
  (`uname -r`), cmdline, kernel library and hashes, and the mutation ledger.
- `lab/evidence.jsonl` has one canonical row per arm/run, ordered run then
  baseline/candidate, with the kernel and workload hashes and the metrics.
- `lab/compare.json` has the per-arm medians, the p99 noise floor, the deltas,
  the scenario thresholds, and the decision reasons.
- `report.md` is the short human summary.

## Decision

The baseline's p99 run-to-run spread is the noise floor. A candidate p99
regression is a FAIL only when it exceeds both the scenario threshold and the
noise floor; above the threshold but inside the noise is INCONCLUSIVE. A
candidate above `missed_deadline_max` fails, as does a throughput ratio below
`throughput_min_ratio`. Fewer than two runs per arm cannot establish a noise
floor and is INCONCLUSIVE. Missing or inconsistent metrics refuse.

## Refusals

- no `/dev/kvm`;
- smolvm missing or not `1.38.x`;
- baseline or candidate kernel library missing;
- guest agent or workload runner missing/non-executable;
- guest create/start/exec failure, or the workload/recorder failing;
- a missing or invalid `workload.json`, or metrics inconsistent with the
  scenario;
- a kernel that changes between runs of the same arm;
- identical arms (same kernel hash and same mutation set).

Refusals happen before the output directory is created where possible. Every
created VM is stopped and deleted before the command returns.

## Environment

| variable | purpose |
|:---|:---|
| `XSPROF_SMOLVM` | smolvm path when it is not on `PATH` |
| `XSPROF_GUEST_BIN` | guest agent (default `zig-out/bin/xsprof-guest`) |
| `XSPROF_WORKLOAD_BIN` | workload runner (default `zig-out/bin/xsprof-workload`) |

## Host gate

```sh
./tools/zig build lab-smoke
# or: sh qa/lab_smoke.sh
```

Runs the committed smoke scenario against the candidate kernel and asserts a
PASS decision plus the full evidence tree. Needs KVM, smolvm, and both kernel
builds; it is not part of `check` or `check-ci`.

## Troubleshooting

- **`REFUSE: no /dev/kvm`** — the backend is KVM-only.
- **`REFUSE: smolvm ... is not supported`** — install 1.38.x or set
  `XSPROF_SMOLVM`.
- **`REFUSE: baseline/candidate kernel library missing`** — build the kernels
  or point `kernel_lib` at existing libraries.
- **`REFUSE: the <arm> arm failed: ...`** — read the guest line; a missing
  tracepoint, failed sysctl, or workload failure is named there.
- **`INCONCLUSIVE`** — increase `runs`, reduce background load, or widen the
  scenario thresholds only if that is scientifically justified.
