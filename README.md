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
  <a href="https://github.com/meillaya/xsprof/releases/tag/v2.2.0">Releases</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-2.2.0-58d7e8?style=flat-square" alt="version 2.2.0">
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

Current release: **2.2.0** (2026-12-06).

---

## ⚡ What you get

- **Two independent arms.** Each arm/run gets its own state directory, its own
  assembled `SMOLVM_LIB_DIR`, and its own VM. The kernels never share a VM.
- **A workload that measures itself.** A static x86_64-linux-musl runner pins
  periodic threads, sleeps on absolute `CLOCK_MONOTONIC` deadlines, and reports
  p50 / p99 / p999 / max wake-to-run plus missed deadlines. Four profiles cover
  the cases schedulers actually regress: a lone periodic sleeper, a deadline
  thread under a fork/compile storm, a wake-all herd, and a cgroup CPU quota.
- **The worst wakeups, explained.** The runner names every measured thread
  `xsprof-w<slot>` and keeps the 256 worst latencies with their deadlines. The
  guest capture joins them to `sched_switch`/`sched_wakeup` **by task name** and
  labels each one dispatched, runqueue wait, preempted, migrated, or
  unattributed. Names are used rather than pids because tracepoints report
  pids in the initial namespace while a guest may see its own. Evidence only —
  never a decision input.
- **Host steal, filtered.** Each run records the guest's `/proc/stat` steal
  delta. An optional per-pair policy drops runs where the two arms were
  descheduled by the host by very different amounts, so host noise cannot pose
  as a scheduler regression.
- **sched_ext without risking the host.** An arm may name a sched_ext scheduler
  binary. It is staged into the arm's share, started *inside* the guest VM, and
  must reach `enabled` with zero ejected tasks, or the run refuses.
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
  that changes between runs of one arm, a scheduler that never enabled or was
  ejected mid-run, or identical arms.

---

## What ships

```
lab/kernel/     libkrunfw variants: baseline, candidate, sched-ext
lab/scx/        schedulers built for that kernel, plus patches and a compat matrix
src/lab/        scenario, arms, attribution, decision, bisect, orchestrator
src/workload/   the guest measurement runner (profiles, outliers, steal, storm)
src/guest/      the guest capture agent and sched_ext state verifier
schemas/        the scenario contract;  fixtures/ab/  one committed example per shape
qa/             host gates: lab-smoke, sched-ext-smoke, bisect-demo
```

Every artifact stays in gitignored `lab/*/build/`. No binary kernels, no
scheduler binaries, no evidence is committed.

## Quick start

```sh
./tools/zig build                          # host CLI + static guest binaries

lab/kernel/build.sh                        # baseline + candidate kernels
lab/kernel/build.sh --variant sched-ext    # kernel that can load a scheduler
lab/scx/build.sh                           # scx_bpfland
lab/scx/build.sh --variant xsprof_fifo     # the reference scheduler

XSPROF_SMOLVM=/path/to/smolvm ./zig-out/bin/xsprof ab \
    fixtures/ab/sched-ext.scenario.json --out out/
```

The scenario picks the arms. Both may name a scheduler (scheduler vs
scheduler), or only one (EEVDF vs scheduler); both arms of a sched_ext run share
one kernel library so the scheduler is the only difference.

Then, on a host with KVM:

```sh
./tools/zig build lab-smoke        # the two-arm gate
./tools/zig build sched-ext-smoke  # two schedulers reach enabled, zero ejects
./tools/zig build bisect-demo      # bisect locates a known regression commit
```

All three need `/dev/kvm`, smolvm 1.38.x, and `XSPROF_SCX_IMAGE` for the two
sched_ext gates. They skip (exit 2) when a prerequisite is absent rather than
pretending to pass.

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

### Finding the commit that caused it

```sh
xsprof bisect --scenario S --out DIR --repo ~/src/scx --good v1.0.19 --bad HEAD \
              --build "cargo build --release -p scx_bpfland" \
              --artifact target/release/scx_bpfland --runs 3
```

Each probe checks out a commit, runs the build command, and runs one `xsprof ab`
with the artifact it produced as the candidate arm — the baseline stays on the
same kernel. PASS means good, FAIL means bad, and INCONCLUSIVE or REFUSE aborts
the search rather than guessing. The range must be linear. Exit codes: `0`
first bad commit found, `1` no regression in range, `2` usage, `3` a probe could
not decide, `4` cannot bisect. Evidence stays under `DIR/step-N/`, with
`DIR/bisect.json` and `DIR/report.md` summarising the probes.

`vm.image` also accepts an unpacked rootfs directory, which is how the suite is
run without a container registry (an image pull rate limit otherwise blocks
every fresh state directory).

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
required. Optional, all additive:

| field | effect |
|:---|:---|
| `capture.tracepoints` | record `sched_switch` (required) plus `sched_wakeup` / `sched_migrate_task` |
| `baseline.mutations`, `candidate.mutations` | allowlisted `kernel.sched_*` / `vm.*` sysctls, applied, verified, and restored in the guest |
| `workload.profile` | `periodic` (default), `interactive_under_load`, `wake_all`, `cgroup_quota` |
| `workload.fork_storm` | short-lived fork/exit churn, so `interactive_under_load` can mean a compile storm rather than spin load |
| `workload.cgroup_quota_us`, `workload.cgroup_period_us` | the quota pair, required together and only with `cgroup_quota` |
| `baseline.scheduler_artifact`, `candidate.scheduler_artifact` | a sched_ext scheduler binary the guest runs under test |
| `steal_policy.max_pair_delta_jiffies`, `steal_policy.min_clean_pairs` | drop contaminated pairs; refuse to decide on too few clean ones |

Unknown fields are refused. Paths resolve against the current directory unless
absolute. `fixtures/ab/` has one example per shape: `smoke`, `contention`, and
`sched-ext`.

### sched_ext arms

An arm runs a scheduler you supply. It is staged into the arm's share and
started **inside the guest VM**; `xsprof` never loads it on the host and issues
no BPF syscall itself. Two prerequisites are yours to satisfy:

1. A kernel with `CONFIG_SCHED_CLASS_EXT=y` and BTF. The pinned kernels under
   `lab/kernel/` build BTF but **do not enable `CONFIG_SCHED_CLASS_EXT`**, so a
   sched_ext arm refuses against them with exit 4 and
   `this kernel has no sched_ext support (CONFIG_SCHED_CLASS_EXT)`.
2. A scheduler binary that runs on the guest's architecture — the process that
   owns the BPF programs and userspace, such as an `scx_*` scheduler.

This repository builds both halves:

```sh
lab/kernel/build.sh --variant sched-ext   # kernel with CONFIG_SCHED_CLASS_EXT=y
lab/scx/build.sh                          # scheduler built for that kernel
```

`lab/scx/` pins scx v1.0.20, generates `vmlinux.h` from the lab kernel's BTF,
installs it where the BPF compiler reads it, and applies two patches: the
kernel predates the variadic `scx_bpf_error()` kfunc, and it exports no per-CPU
`sd_llc_id` through BTF. The result is **bpfland minus its LLC heuristic**, not
a stock build — report it that way. `lab/scx/README.md` records why each
adaptation exists and why newer scx releases do not build against this kernel.

**The scheduler must be built against the same kernel.** A `struct_ops` map has
to match the target's `sched_ext_ops` layout exactly, so a scheduler built for a
different kernel attaches nothing and fails to load with `EINVAL`. In practice
that means generating `vmlinux.h` from that kernel's `/sys/kernel/btf/vmlinux`
and compiling the scheduler against it; prebuilt `scx_*` packages are built for
whatever kernel their distribution ships.

The arm proves the scheduler loaded (`state` reached `enabled`), that it stayed
enabled with `nr_rejected == 0` across the workload, and that it was stopped
again; anything else refuses rather than deciding. The artifact is checked
before any VM exists: it must be a readable regular file under 64 MiB.

---

## How it works

1. **Parse and probe.** The scenario is schema-validated and bounded. The
   probe checks `/dev/kvm`, smolvm 1.38.x, both kernel libraries, and the
   static guest binaries before any output directory or VM exists.
2. **Build two isolated arms.** Each arm gets its own state, its own lib
   directory (`libkrun` + that arm's kernel library), and its own VM. No
   branch, no cross-kernel reuse, no shared state.
3. **Run the workload.** The static runner wakes on an absolute schedule,
   records the wake-to-run delta for every period, keeps the worst 256 with
   their deadlines, samples the guest steal counter, and writes one canonical
   JSON file. Optional capture runs beside it; sysctl mutations are applied,
   verified, and restored; an optional sched_ext scheduler is started first and
   checked again after the workload.
4. **Interleave and decide.** Runs alternate arm order. The decision uses
   per-arm medians, the baseline p99 run-to-run spread as the noise floor, the
   missed-deadline limit, and the optional throughput ratio.
5. **Write evidence.** Every number in the report traces to a per-run file.

---

## Evidence

```text
out/
  baseline/run-1/workload.json      xsprof/workload/v2: metrics, 256 outliers, steal
  baseline/run-1/guest.json         kernel, hashes, mutation ledger, scheduler hash
  baseline/run-1/window.ndjson      only when capture is declared
  baseline/run-1/attribution.json   only when capture and retained outliers exist
  baseline/run-1/scheduler.json     only when the arm declares a sched_ext scheduler
  candidate/run-N/{...same set...}
  lab/scenario.json                 the canonical scenario
  lab/evidence.jsonl                one row per arm/run
  lab/compare.json                  medians, deltas, noise, steal pairs, decision
  report.md                         short human report
```

`workload.json` contains the workload config, per-thread sample counts,
p50/p99/p999/max wake-to-run microseconds, missed deadlines, the aggregate, the
`outliers` array (deadline-ordered, capped at 256, carrying `thread_id` for the
workload slot and `tid` for the kernel thread, plus an `evicted` count), and the
`steal` block (`before`, `after`, `delta_jiffies`, `elapsed_us`).

`attribution.json` consumes those outliers: each retained sample is labelled
`dispatched`, `runqueue_wait`, `preempted`, `migrated`, or `no_capture`, with
the timestamps that matched. A `preempted` sample names its `preemptor` — the
task that took the CPU from it.

Capturing `sched/sched_stat_wait` adds `wait_ns`, the kernel's own measure of
runnable wait rather than an inference from a missing dispatch. Two constraints
are deliberate: schedstats are off by default, so the scenario must declare a
`kernel.sched_schedstats=1` mutation on both arms (validated, and restored like
any other mutation); and this kernel's tracepoint carries no task name, so a
measurement is attributed only when exactly one retained sample's window
contains it. An ambiguous measurement is left unattributed rather than guessed. The match window spans the sample's deadline to
its observed run instant, because a late wakeup happens *after* its deadline by
exactly the latency that was retained. It reports `coverage` (`ok`, `insufficient`,
`truncated`), the events examined, and any capture loss.

`compare.json` is canonical JSON with per-arm medians, `wakeup_p99_pct`,
`missed_deadlines`, `throughput_ratio`, `noise.wakeup_p99_pct`, a `steal` block
(`gated`, `clean_pairs`, `excluded_pairs`, the policy), the scenario thresholds,
and the reasons behind the decision. The workload schema is still accepted at
`v1` for documents written before outliers existed.

---

## Decision

- A regression must exceed both the scenario threshold **and** the baseline's
  measured p99 noise floor to be `FAIL`; above the threshold but inside the
  noise is `INCONCLUSIVE`.
- `missed_deadline_max` is an absolute candidate limit.
- One run per arm cannot establish a noise floor, so it is `INCONCLUSIVE`.
- Host-steal gating is **on by default** (`max_pair_delta_jiffies` 4,
  `min_clean_pairs` 2): a pair whose two arms were descheduled by the host by
  more than the threshold is excluded from both aggregates, and if fewer than
  `min_clean_pairs` survive the result is `INCONCLUSIVE` rather than a
  point-estimate PASS. A pair where neither arm measured steal is kept — that
  is no evidence of contamination — while a pair where only one did is dropped.
  `"steal_policy": {"max_pair_delta_jiffies": 0}` restores the old behaviour.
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
- The decision uses medians. A single pathological run is visible in the raw
  per-run JSON, `max_us`, and the retained outliers, but it does not move the
  median; a stricter tail rule is the next hardening item.
- Steal gating compares the two arms' `steal` counters; it cannot say which
  host event caused a gap. Attribution describes the guest's scheduler
  behaviour, not the hypervisor's.
- A sched_ext arm runs a scheduler binary you supply, built for the kernel under
  test. Measured on this lab kernel, `scx_bpfland` v1.0.20 is *worse* than
  EEVDF for a 1 ms periodic deadline under contention: median wake-to-run went
  from 66 µs to 766 µs and missed deadlines from 87 to 3905 over three
  interleaved runs, so the run decides FAIL. That is the tool doing its job —
  `scx_bpfland` is tuned for interactive desktop latency, not millisecond
  deadlines — and a scheduler regressing this workload is a result, not a
  defect in the lab. `xsprof` proves the scheduler enabled, stayed enabled, and ejected
  nothing, and refuses otherwise. Both directions are covered on real KVM by
  `qa/sched_ext_smoke.sh`: a scheduler that enables and stays clean, and a
  kernel without sched_ext, which refuses. That gate needs artifacts the
  repository does not ship (see below).
- The `cgroup_quota` profile mounts cgroup v2 inside the guest image; an image
  without cgroup v2 refuses instead of silently running unthrottled.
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
./tools/zig build sched-ext-smoke  # KVM sched_ext gate (in-repo artifacts + image)
./tools/zig build bisect-demo      # KVM gate: bisect locates a known regression
```

`sched-ext-smoke` takes its kernel library, scheduler and image from
`XSPROF_SCX_KERNEL_LIB`, `XSPROF_SCX_SCHEDULER` and `XSPROF_SCX_IMAGE`;
set `XSPROF_SCX_WITHOUT=1` with `XSPROF_LAB_KERNEL_BASELINE` to also assert the
refusal when the kernel has no sched_ext. It skips (exit 2) when they are
absent rather than pretending to run.

The fake-smolvm tests drive the full two-arm lifecycle without KVM: per-arm
libraries, six create/start/exec/stop/delete cycles, evidence, refusals, and
cleanup.

Safety: the host is read-only; mutations are guest-only and recorded; guest
files are read through a verified boundary. See `SECURITY.md`.

## 1.0

The 1.0 profiler and viewer are archived on the `archive/xsprof-1.0` branch
and the `v1.0.0` tag. They are not maintained on `main`.

## License

MIT. See `LICENSE`. Security reports: `SECURITY.md`.
