<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo.svg"><img src="assets/logo-light.svg" alt="xsprof logo" width="400"></picture>
  <br>
  <b>Reproducible A/B evidence for sched_ext and Linux scheduling changes.</b>
</p>

<p align="center">
  Two microVMs · one workload · EEVDF vs your scheduler · a decision you can audit.
</p>

<p align="center">
  <a href="#run-it">Run it</a> ·
  <a href="#documentation">Documentation</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#limitations">Limitations</a> ·
  <a href="https://github.com/meillaya/xsprof/releases">Releases</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-2.3.0-58d7e8?style=flat-square" alt="version 2.3.0">
  <img src="https://img.shields.io/badge/license-MIT-72d487?style=flat-square" alt="MIT">
  <img src="https://img.shields.io/badge/platform-Linux%20x86__64-8957e5?style=flat-square" alt="Linux x86_64">
  <img src="https://img.shields.io/badge/needs-KVM%20%2B%20smolvm%201.38.x-d29922?style=flat-square" alt="KVM and smolvm">
</p>

`xsprof` boots the same workload on a baseline and a candidate KVM microVM,
interleaves the runs, measures wake-to-run latency and missed deadlines from
inside the guest, and writes **PASS / FAIL / INCONCLUSIVE** with canonical
evidence behind every number. The candidate can be a different kernel, a
different scheduler, or both.

The host only orchestrates. A sched_ext scheduler runs **inside the guest VM**,
so a buggy BPF scheduler cannot starve your desktop or a CI runner. Every
mutation is guest-only, allowlisted, verified, and restored.

> The 1.0 profiler/viewer release is archived on `archive/xsprof-1.0`. `main`
> is the A/B product line.

Current release: **2.3.0** (2026-12-06).

---

## ⚡ What you get

- **A sched_ext arm that is safe to run anywhere.** Both arms may name a
  scheduler binary (scheduler vs scheduler), or only the candidate (EEVDF vs
  scheduler). The guest must reach `enabled` and keep `nr_rejected` at zero
  before and after the workload, or the run refuses.
- **The pinned scheduler matrix.** `xsprof_fifo`, `scx_bpfland`, `scx_flash`,
  `scx_p2dq`, `scx_tickless`, and `scx_lavd` load and run on the lab kernel,
  built against its own BTF.
- **Four contention profiles.** A lone periodic sleeper, a deadline thread
  under a fork/compile storm, a wake-all herd, and a cgroup CPU quota.
- **The worst wakeups, explained.** The runner keeps the 256 worst latencies;
  the guest capture joins them to `sched_switch`/`sched_wakeup` and labels
  each one dispatched, runqueue wait, preempted, migrated, or unattributed —
  naming the preemptor. Evidence only, never a decision input.
- **Host steal, filtered.** Each run records the guest's `/proc/stat` steal
  delta; pairs where the arms were descheduled differently are dropped, and
  too few clean pairs is `INCONCLUSIVE` rather than a point estimate.
- **A decision, not a dashboard.** A change above the scenario threshold but
  inside the baseline's measured spread is `INCONCLUSIVE`; missing evidence is
  `REFUSE`. An optional p999 gate catches tail shifts without changing the
  p99 rule.
- **Bisect included.** `xsprof bisect` binary-searches a scheduler repository's
  history and runs a real A/B per probe, so it names the commit that regressed
  a workload.

## Run it

```sh
./tools/zig build                        # CLI + static guest binaries
lab/kernel/build.sh --variant sched-ext  # kernel that can load a scheduler
lab/scx/build.sh --variant scx_lavd      # the scheduler under test

XSPROF_SMOLVM=/path/to/smolvm \
./zig-out/bin/xsprof ab fixtures/ab/scx-lavd.scenario.json --out out/
```

`--out` must not exist. The one-line result names the decision and the p99
medians; `out/report.md` and `out/lab/compare.json` carry the detail. Exit
codes: `0` PASS, `1` FAIL, `2` usage, `3` INCONCLUSIVE, `4` REFUSE.

The scenario names the kernel libraries, the optional scheduler artifacts, the
workload profile, the thresholds, and the steal policy. Both arms of a
sched_ext run share one kernel library so the scheduler is the only difference.

For a benchmark that keeps its evidence:

```sh
XSPROF_SMOLVM=/path/to/smolvm sh qa/benchmark.sh
```

## Documentation

[`docs/`](docs/README.md) is the reference documentation.

- [SETUP.md](docs/SETUP.md): requirements, the kernel/scheduler/CLI builds, the
  first run, and the fix for each common failure.
- [SCHED_EXT.md](docs/SCHED_EXT.md): the guest scheduler arm, kernel options,
  the pinned scx build, and the six-scheduler matrix.
- [SCENARIOS.md](docs/SCENARIOS.md): the scenario contract, profiles, decision
  thresholds, and steal policy.
- [EVIDENCE.md](docs/EVIDENCE.md): the evidence tree, attribution, and
  `compare.json`.
- [BISECT.md](docs/BISECT.md): `xsprof bisect`, exit codes, and limits.
- [CI.md](docs/CI.md): the reusable self-hosted KVM workflow and how to gate a
  custom scheduler in your own CI.
- [PERFORMANCE.md](docs/PERFORMANCE.md): the protocol and the recorded
  benchmarks.
- [ARCHITECTURE.md](docs/ARCHITECTURE.md), [MAINTAINING.md](docs/MAINTAINING.md),
  [LIMITATIONS.md](docs/LIMITATIONS.md): how it works, how to change it, and
  what it cannot tell you.

## Benchmarks

Recorded on CachyOS 7.3.6, 16 cores, KVM, smolvm 1.38.3; details and protocol in
[PERFORMANCE.md](docs/PERFORMANCE.md).

| benchmark | runs/arm | EEVDF | candidate | decision |
| --- | ---: | ---: | ---: | --- |
| EEVDF vs `scx_lavd`, 1 ms deadline under load | 5 | — | — | INCONCLUSIVE — host steal gated every attempt |
| EEVDF vs `scx_bpfland`, same workload | 3 | 66 µs median | 766 µs median | FAIL (missed 87 → 3905) |
| `PREEMPT_NONE`/250 Hz vs `PREEMPT`/1000 Hz | 5 | 76 µs p99 | 74 µs p99 | PASS, inside noise |

The `scx_lavd` benchmark is the newest input and could not be decided on this
host: the host was IO-saturated, the steal gate dropped every contaminated
pair, and the lab refused a verdict rather than report one. Run
`qa/benchmark.sh` on an idle host to reproduce it. The `scx_bpfland` row is the
recorded scheduler regression that shows what the gate is for.

## Decision

- A p99 regression must exceed both the scenario threshold **and** the
  baseline's measured spread to be `FAIL`; above the threshold but inside the
  spread is `INCONCLUSIVE`.
- An optional p999 gate applies the same rule to the tail.
- `missed_deadline_max` is an absolute candidate limit; an optional throughput
  ratio covers the quota profile.
- Host-steal gating is on by default (`max_pair_delta_jiffies` 4,
  `min_clean_pairs` 2); too few clean pairs is `INCONCLUSIVE`.
- One run per arm cannot establish a noise floor; missing or inconsistent
  evidence is `REFUSE`. Every VM is stopped and deleted on every path.

## Limitations

- The numbers are host-specific; a recorded benchmark is a baseline, not a
  universal claim. An IO-saturated host produces `INCONCLUSIVE`, not a result.
- The decision aggregates per-run medians (with the optional p999 tail); a
  single pathological run is visible in the evidence but is not a verdict
  input.
- `xsprof bisect` searches scheduler artifacts against a fixed kernel; kernel
  image bisection is not implemented.
- KVM and smolvm are required, and the sched_ext gates need a glibc guest image
  the repository does not ship.

See [LIMITATIONS.md](docs/LIMITATIONS.md) for the full list.

## Build and test

```sh
./tools/zig build              # CLI + static guest agent + static workload
./tools/zig build check        # format, limits, scripts, no-host-mutation, sizes, CLI, tests
./tools/zig build check-ci     # check + documentation links
./tools/zig build lab-smoke        # KVM two-arm gate (host only)
./tools/zig build sched-ext-smoke  # KVM scheduler lifecycle gate
./tools/zig build bisect-demo      # KVM bisect gate
./tools/zig build benchmark        # KVM benchmark run
```

`check` needs no KVM, display, Python, or root. The KVM gates skip (exit 2)
when a prerequisite is absent; `qa/kvm_ci.sh` turns that into a CI failure
rather than a silent pass. See [MAINTAINING.md](docs/MAINTAINING.md).

Safety: the host is read-only; mutations are guest-only and recorded; guest
files are read through a verified boundary. See [SECURITY.md](SECURITY.md).

## 1.0

The 1.0 profiler and viewer are archived on the `archive/xsprof-1.0` branch
and the `v1.0.0` tag. They are not maintained on `main`.

## License

MIT. See [LICENSE](LICENSE). Security reports: [SECURITY.md](SECURITY.md).
