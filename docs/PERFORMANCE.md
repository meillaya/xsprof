# Performance and benchmarks

How the lab measures, and what it has recorded. Back to the
[documentation index](README.md).

Compare the same workload, kernel, image, and runs; change only the candidate
arm. Record the host, the kernel and scheduler hashes, and the exact scenario.
Run on an otherwise idle host — a desktop running a browser is not an idle
host.

## Protocol

The benchmark scenario is `fixtures/ab/scx-lavd.scenario.json`:

- both arms on the sched-ext kernel library;
- candidate `lab/scx/build/scx_lavd`; baseline runs the kernel's default
  scheduler (EEVDF);
- 4 vCPUs, 2048 MiB, `interactive_under_load`: 2 deadline threads at 1 ms,
  2 load threads, 10 s measured after 2 s warmup;
- 5 interleaved runs, arm order alternating; sched_switch/wakeup capture;
- default steal policy (4 jiffies, 2 clean pairs); p999 tail gate at 30 %,
  p99 at 8 %.

```sh
XSPROF_SMOLVM=/path/to/smolvm sh qa/benchmark.sh
# evidence under lab/scx/build/bench/scx-lavd/
```

The same run through the build system: `./tools/zig build benchmark`.

## EEVDF vs scx_lavd (recorded 2026-12-06): INCONCLUSIVE — host steal

Host: CachyOS 7.3.6-3-cachyos, 16 cores, KVM, smolvm 1.38.3, lab kernel
`6.18.60-xsprof-candidate`. The host was under heavy IO pressure during the
attempts (PSI `io` about 47 %, 15 GiB of zram swap in use), and the guest saw
large, one-sided steal spikes.

| attempt | runs | clean pairs | decision | reason |
| --- | ---: | ---: | --- | --- |
| default policy | 5 | 0 | INCONCLUSIVE | 0 of 5 pairs survived the 4-jiffy policy |
| default policy, repeat | 5 | 1 | INCONCLUSIVE | 1 clean pair, 2 required |
| default policy, confirmation | 7 | 1 | INCONCLUSIVE | 1 clean pair, 2 required |
| exploratory shared-host policy (32 jiffies) | 5 | 1 | INCONCLUSIVE | 1 clean pair, 3 required |

The gate refused a verdict every time. That is the intended behavior: a pair
in which the host descheduled the two arms by very different amounts is not a
scheduler result, and a single clean pair cannot establish a noise floor.

A descriptive look at the seven default-policy runs (all runs, **not a
verdict**) had per-run medians of 135 µs p99 for EEVDF against 178 µs for
`scx_lavd`; the same runs contained host-contaminated outliers of 15 ms and
more. Do not quote those medians as a scheduler result — the lab does not.

The single clean pair in the shared-host attempt was 125 µs vs 149 µs p99
(+19.2 %), one pair and therefore not decidable.

**Reproduce it on an idle host**: the command above with the committed
fixture. On a quiet runner the same scenario can decide PASS, FAIL or
INCONCLUSIVE; the thresholds are scenario-owned, and the verdict is a function
of them.

## EEVDF vs scx_bpfland (recorded earlier, quieter host): FAIL

Recorded before the 2.3 benchmark, on a quieter host, with 3 interleaved runs
and the same workload shape:

| metric | EEVDF | scx_bpfland |
| --- | ---: | ---: |
| median wake-to-run | 66 µs | 766 µs |
| p99 wake-to-run | 1408 µs | 1761 µs |
| missed deadlines | 87 | 3905 |

Decision: **FAIL**. This is the concrete scheduler delta the lab has measured:
`scx_bpfland` is tuned for interactive desktop latency and loses badly on
1 ms deadlines under load. It is a result, not a defect in the lab.

Both scheduler rows are also why the lab exists: a scheduler regression this
large should fail a CI gate, not be discovered by rebooting a workstation.

## Kernel-config A/B (historical): inside the noise

The original use case, kept for comparison: baseline `PREEMPT_NONE`/250 Hz
against candidate `PREEMPT`/1000 Hz, 5 runs per arm.

| benchmark | runs/arm | baseline p99 | candidate p99 | baseline noise | decision |
| --- | ---: | ---: | ---: | ---: | --- |
| lab smoke gate | 5 | 76 µs | 74 µs | 10.5 % | PASS |
| persistent run | 5 | 72 µs | 72 µs | 59.7 % | PASS |

The candidate is inside noise on that host. This is why the product pivoted to
scheduler A/B: a kernel-config delta of a few microseconds is not a compelling
gate, while a scheduler that turns 87 missed deadlines into 3905 is.

## What to compare next

- Run the same protocol for any scheduler in the six-scheduler matrix; keep the
  kernel, image, and runs identical.
- Use `scheduler-vs-scheduler` (two artifacts) to compare two schedulers
  directly; the baseline arm may name one too.
- Capture `sched/sched_stat_wait` (with the schedstats mutation) to distinguish
  dispatch cost from runqueue wait in `attribution.json`.
- Treat the numbers as host-specific. The recorded host and hashes are part of
  the result; a different CPU or background load can move p99 by tens of
  percent.
