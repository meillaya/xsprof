# Scenarios

The scenario is the whole contract: who runs, what is measured, and when the
result is a regression. Back to the [documentation index](README.md).

A scenario is canonical JSON (strictly ascending keys, compact separators,
trailing newline), at most 64 KiB, validated against
`schemas/xsprof/ab-scenario.v1.schema.json`. Unknown fields fail closed.

## Shape

```json
{
  "baseline":  { "kernel_lib": "..." },
  "candidate": { "kernel_lib": "...", "scheduler_artifact": "..." },
  "capture":   { "tracepoints": ["sched/sched_switch"] },
  "decide":    { "missed_deadline_max": 50, "wakeup_p99_max_regression_pct": 8 },
  "runs": 5,
  "schema": "xsprof/ab-scenario/v1",
  "steal_policy": { "max_pair_delta_jiffies": 4, "min_clean_pairs": 2 },
  "vm": { "cpus": 4, "image": "alpine", "memory_mib": 4096 },
  "workload": { "threads": 2, "period_us": 1000, "seconds": 10, "warmup_seconds": 2 }
}
```

The committed examples are `fixtures/ab/smoke.scenario.json` (kernel A/B),
`fixtures/ab/contention.scenario.json` (contention profile),
`fixtures/ab/sched-ext.scenario.json` (EEVDF vs `scx_bpfland`), and
`fixtures/ab/scx-lavd.scenario.json` (EEVDF vs `scx_lavd`, the benchmark).

## Arms

| field | meaning |
| --- | --- |
| `kernel_lib` | host path to that arm's `libkrunfw.so`; each arm gets its own copied library directory |
| `scheduler_artifact` | optional host path to a scheduler binary, staged into the guest and started there |
| `mutations` | optional allowlisted sysctls (`kernel.sched_*`, `vm.*`), applied, verified, and restored in the guest with a ledger |

Both arms may name a scheduler (scheduler vs scheduler), or only one (EEVDF vs
scheduler). A sched_ext A/B must put both arms on the same kernel library so the
scheduler is the only difference.

## VM

`cpus`, `image`, `memory_mib`. `image` is a registry reference or a local
unpacked rootfs; a local path should start with `./` (or be absolute), or smolvm
will treat it as a registry name. The scheduler binaries need glibc, so Alpine
does not work for sched_ext arms.

## Workload

| field | meaning |
| --- | --- |
| `threads` | measured periodic threads |
| `period_us` | absolute deadline period per thread |
| `seconds`, `warmup_seconds` | measured window and discarded warmup |
| `load_threads` | optional spinners (or background load) |
| `profile` | `periodic` (default), `interactive_under_load`, `wake_all`, `cgroup_quota` |
| `fork_storm` | optional fork/exit storm for `interactive_under_load` |
| `cgroup_quota_us`, `cgroup_period_us` | `cpu.max` quota for `cgroup_quota`; the image must have cgroup v2 mounted |

Profiles exist because schedulers regress different things: a lone sleeper
(`periodic`), a deadline thread under a compile/fork storm
(`interactive_under_load`), a thundering herd (`wake_all`), and a throttled
group (`cgroup_quota`). `interactive_under_load` requires at least one load or
storm source.

## Capture

`sched/sched_switch` and `sched/sched_wakeup` let the lab attribute the worst
wakeups (see [EVIDENCE.md](EVIDENCE.md)). `sched/sched_stat_wait` adds the
kernel's own measured runqueue wait, but schedstats are off by default: the
scenario must declare a `kernel.sched_schedstats=1` mutation on both arms, and
the runner will refuse the capture otherwise.

Capture is evidence only. It never changes the decision.

## Decision

| field | meaning |
| --- | --- |
| `missed_deadline_max` | absolute candidate limit on missed deadlines (median over runs) |
| `wakeup_p99_max_regression_pct` | maximum p99 regression against the baseline, in percent |
| `wakeup_p999_max_regression_pct` | optional p999 tail gate, same rule as p99 |
| `throughput_min_ratio` | optional minimum candidate/baseline completion ratio |

The rule is the same for p99 and p999, and only escalates:

- a metric above its threshold **and** above the baseline's run-to-run spread is
  `FAIL`;
- above the threshold but inside the spread is `INCONCLUSIVE`;
- one run per arm cannot establish a spread, so it is `INCONCLUSIVE`;
- a missed-deadline or throughput breach is `FAIL` on its own.

The spread is `(baseline max − baseline min) / baseline median` for that
metric. The tail gate compares the **median of the per-run p999 values**, not
individual outliers; a single pathological run stays visible in `max_us` and
the retained outliers but is deliberately not a verdict input (see
[LIMITATIONS.md](LIMITATIONS.md)).

## Steal policy

Each run records the guest's `/proc/stat` steal delta. On by default:
`max_pair_delta_jiffies` 4 and `min_clean_pairs` 2.

- A pair whose two arms measured steal differing by at most the maximum is
  clean.
- A pair where neither arm measured steal is kept (no evidence of
  contamination); a pair where only one did is dropped.
- Fewer than `min_clean_pairs` clean pairs is `INCONCLUSIVE`; the point
  estimates are still written.
- `"max_pair_delta_jiffies": 0` disables the gate (the pre-2.2 behavior).

A contaminated pair is not a scheduler result. If a benchmark keeps failing
this gate, the host is noisy; move it, not the threshold.

## Refusals

Missing capabilities, a failed boot/exec/workload, missing metrics, a kernel
that changes between runs, an unreadable scheduler artifact, or identical arms
produce `REFUSE` (exit 4), never a decision. Run evidence is written before the
refusal when it exists.
