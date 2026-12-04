<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo.svg"><img src="assets/logo-light.svg" alt="xsprof logo" width="400"></picture>
  <br>
  <b>Reproducible A/B evidence for Linux scheduling changes.</b>
</p>

<p align="center">
  Two microVMs · one workload · two kernel libraries · a decision you can audit.
</p>

<p align="center">
  <a href="#run-it">Run it</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#evidence">Evidence</a> ·
  <a href="#decision">Decision</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#limitations">Limitations</a> ·
  <a href="https://github.com/meillaya/xsprof/releases/tag/v2.0.0">Releases</a> ·
  <a href="docs/guides/lab.md">Guide</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-2.0.0-58d7e8?style=flat-square" alt="version 2.0.0">
  <img src="https://img.shields.io/badge/license-MIT-72d487?style=flat-square" alt="MIT">
  <img src="https://img.shields.io/badge/platform-Linux%20x86__64-8957e5?style=flat-square" alt="Linux x86_64">
  <img src="https://img.shields.io/badge/needs-KVM%20%2B%20smolvm%201.38.x-d29922?style=flat-square" alt="KVM and smolvm">
</p>

`xsprof` boots the same periodic workload on two KVM microVMs — a baseline and
a candidate — each with its own libkrunfw kernel library. It interleaves the
runs, measures wake-to-run latency and missed deadlines from inside the guest,
and decides **PASS / FAIL / INCONCLUSIVE** against a measured noise floor,
with canonical evidence behind every number.

The host only orchestrates. Every mutation runs inside a guest VM. There is no
viewer, no daemon, no container runtime.

> The 1.0 profiler/viewer release is archived on `archive/xsprof-1.0`. `main`
> is the A/B product line.

Current release: **2.0.0** (2026-12-04).

---

## ⚡ What you get

- **Two independent arms.** Each arm/run gets its own state directory, its own
  assembled `SMOLVM_LIB_DIR`, and its own VM. The kernels never share a VM.
- **A workload that measures itself.** A static x86_64-linux-musl runner pins
  periodic threads, sleeps on absolute `CLOCK_MONOTONIC` deadlines, and reports
  p50 / p99 / p999 / max wake-to-run plus missed deadlines.
- **Interleaved runs.** Arm order alternates every run, so drift on the host
  hits both sides. Per-arm medians are compared against the baseline's own
  run-to-run spread.
- **A decision, not a dashboard.** A change above the scenario threshold but
  inside the noise floor is `INCONCLUSIVE`. Above both is `FAIL`. Missing or
  inconsistent evidence is `REFUSE`, never a guess.
- **Evidence you can diff.** Per-run workload JSON, per-run guest facts, the
  canonical scenario, one row per arm/run, the compare document, and a short
  report. Kernel and workload SHA-256 are recorded.
- **A small tree.** ~8k lines of Zig; the 1.0 viewer and profiler are not in
  this repository.

## 🧪 A real A/B lab

- Kernel-library A/B: point each arm at its own libkrunfw build. Baseline and
  candidate can be different configs, patches, or versions, as long as both
  boot the same images and devices.
- Optional per-arm `sysctl` mutations, allowlisted to `kernel.sched_*` and
  `vm.*`, applied, verified, and restored inside the guest, with a ledger.
- Optional guest capture (`sched/sched_switch`, `sched/sched_wakeup`) beside
  the workload; without it, the workload's own measurements are the evidence.
- Fail-closed refusals: no `/dev/kvm`, no smolvm 1.38.x, missing kernel
  library, missing guest binary, failed boot or exec, missing metrics, a kernel
  that changes between runs of one arm, or identical arms.

---

## Run it

### Requirements

- Linux x86_64 with `/dev/kvm` writable by you.
- [smolvm](https://github.com/smol-machines/smolvm) 1.38.x, on `PATH` or in
  `XSPROF_SMOLVM`.
- Two libkrunfw kernel libraries: build the baseline and the candidate from
  the pinned recipe in `lab/kernel/`.
- Zig 0.17.0, pinned by `./tools/zig`.
- Optional: Nix (`nix build .#xsprof`).

### Build

```sh
lab/kernel/build.sh                    # baseline kernel library
lab/kernel/build.sh --variant candidate # PREEMPT, 1000 Hz candidate
./tools/zig build                      # host CLI + static guest + workload
```

`./tools/zig build` installs three binaries:

| binary | purpose |
|:---|:---|
| `zig-out/bin/xsprof` | host CLI: scenario parse, smolvm lifecycle, evidence, decision |
| `zig-out/bin/xsprof-guest` | static guest capture agent (only with `capture`) |
| `zig-out/bin/xsprof-workload` | static periodic-workload runner (always) |

The guest binaries are static x86_64-linux-musl and are mounted into each VM
from the host share.

### One command

```sh
XSPROF_SMOLVM=/path/to/smolvm \
./zig-out/bin/xsprof ab fixtures/ab/smoke.scenario.json --out out/
```

`--out` must not exist. The command prints one line with the decision and the
p99 medians, then writes the evidence tree. Exit codes: `0` PASS, `1` FAIL,
`2` usage, `3` INCONCLUSIVE, `4` REFUSE.

### The scenario

```json
{
  "schema": "xsprof/ab-scenario/v1",
  "runs": 5,
  "vm": {"image": "alpine", "cpus": 4, "memory_mib": 4096},
  "baseline": {
    "kernel_lib": "lab/kernel/build/libkrunfw/libkrunfw.so.5.5.0"
  },
  "candidate": {
    "kernel_lib": "lab/kernel/build/candidate/libkrunfw/libkrunfw.so.5.5.0"
  },
  "workload": {
    "threads": 4, "period_us": 1000,
    "seconds": 5, "warmup_seconds": 1, "load_threads": 2
  },
  "decide": {
    "wakeup_p99_max_regression_pct": 10,
    "missed_deadline_max": 100,
    "throughput_min_ratio": 0.95
  }
}
```

`schema`, `runs`, `vm`, `baseline`, `candidate`, `workload`, and `decide` are
required; `capture` and per-arm `mutations` are optional. Unknown fields are
refused. Paths resolve against the current directory unless absolute.

---

## How it works

1. **Parse and probe.** The scenario is schema-validated and bounded. The
   probe checks `/dev/kvm`, smolvm 1.38.x, both kernel libraries, and the
   static guest binaries before any output directory or VM exists.
2. **Build two isolated arms.** Each arm gets its own state, its own lib
   directory (`libkrun` + that arm's kernel library), and its own VM. No
   branch, no cross-kernel reuse, no shared state.
3. **Run the workload.** The static runner wakes on an absolute schedule,
   records the wake-to-run delta for every period, optionally runs load
   threads, and writes one canonical JSON file. Optional capture runs beside
   it; sysctl mutations are applied, verified, and restored.
4. **Interleave and decide.** Runs alternate arm order. The decision uses
   per-arm medians, the baseline p99 run-to-run spread as the noise floor, the
   missed-deadline limit, and the optional throughput ratio.
5. **Write evidence.** Every number in the report traces to a per-run file.

---

## Evidence

```text
out/
  baseline/run-1/workload.json      canonical workload measurement
  baseline/run-1/guest.json         kernel, hashes, mutation ledger
  baseline/run-1/window.ndjson      only when capture is declared
  candidate/run-N/workload.json
  candidate/run-N/guest.json
  lab/scenario.json                 the canonical scenario
  lab/evidence.jsonl                one row per arm/run
  lab/compare.json                  medians, deltas, noise, thresholds, decision
  report.md                         short human report
```

`workload.json` contains the workload config, per-thread sample counts,
p50/p99/p999/max wake-to-run microseconds, missed deadlines, and the aggregate.
`compare.json` is canonical JSON with per-arm medians, `wakeup_p99_pct`,
`missed_deadlines`, `throughput_ratio`, `noise.wakeup_p99_pct`, the scenario
thresholds, and the reasons behind the decision.

---

## Decision

- A regression must exceed both the scenario threshold **and** the baseline's
  measured p99 noise floor to be `FAIL`; above the threshold but inside the
  noise is `INCONCLUSIVE`.
- `missed_deadline_max` is an absolute candidate limit.
- One run per arm cannot establish a noise floor, so it is `INCONCLUSIVE`.
- Missing or inconsistent evidence is `REFUSE`. Every created VM is stopped
  and deleted on every path.

---

## Benchmarks

Host: CachyOS 7.3.6-3-cachyos, 16 cores, KVM, smolvm 1.38.3. Baseline kernel
`PREEMPT_NONE`/HZ 250; candidate kernel `PREEMPT`/HZ 1000. Workload: 4 threads,
1 ms period, 5 s measured, 1 s warmup, 2 load threads.

| run | runs/arm | baseline p99 | candidate p99 | baseline noise | decision |
|:---|---:|---:|---:|---:|:---|
| host gate (`qa/lab_smoke.sh`) | 5 | 76 µs | 74 µs | 10.5 % | PASS |
| persistent run | 5 | 72 µs | 72 µs | 59.7 % | PASS |

The candidate is within noise on this host. The gate verifies orchestration,
isolation, mutation handling, and evidence; it is not a claim that this
particular config wins. A real scheduler change is the next input.

Kernel libraries: baseline `0034cb22…`, candidate `11c1eb80…`, both Linux
6.18.60 with BTF, built from the pinned libkrunfw recipe.

---

## Limitations

- Linux x86_64 with KVM and smolvm 1.38.x. The kernel libraries are built, not
  shipped in the repository.
- v2.0 compares kernel libraries plus allowlisted sysctls. The earlier eBPF
  program lane and a sched_ext scheduler-binary lane are not in this release.
- The decision uses medians. A single pathological run is visible in the raw
  per-run JSON and `max_us`, but it does not move the median; a stricter tail
  rule is the next hardening item.
- No viewer, no profiler, no daemon. Those live on `archive/xsprof-1.0`.
- There is no external user yet. The pilot is the next step.

---

## Build and test

```sh
./tools/zig build              # host CLI + static guest agent + static workload
./tools/zig build check        # format, limits, scripts, no-host-mutation, tests
./tools/zig build test         # unit, schema, workload tests
./tools/zig build check-ci     # check + documentation links
./tools/zig build lab-smoke    # KVM-only two-arm gate (never in CI)
```

The fake-smolvm tests drive the full two-arm lifecycle without KVM: per-arm
libraries, six create/start/exec/stop/delete cycles, evidence, refusals, and
cleanup.

Safety: the host is read-only; mutations are guest-only and recorded; guest
files are read through a verified boundary. See `SECURITY.md` and
`docs/safety/`.

## 1.0

The 1.0 profiler and viewer are archived on the `archive/xsprof-1.0` branch
and the `v1.0.0` tag. They are not maintained on `main`.

## License

MIT. See `LICENSE`. Security reports: `SECURITY.md`.
