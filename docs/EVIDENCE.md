# Evidence

What every run writes, and how to read it. Back to the
[documentation index](README.md).

Every number in the final report traces to a per-run file. The decision is
derived from those files only; nothing is recomputed from a summary.

## Tree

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

`lab/scenario.json` is byte-identical to what the run consumed, so the evidence
is reproducible without trusting the original file. Every JSON document is
canonical: ascending keys, compact separators, trailing newline. Guest-produced
files are copied through a verified boundary (non-following `lstat`, regular
file, size cap, identity re-check, exclusive 0600 destination).

## workload.json

`xsprof/workload/v2` (v1 is still accepted) contains:

- the workload config and per-thread sample counts;
- `aggregate` p50/p99/p999/max wake-to-run microseconds, missed deadlines,
  samples, and elapsed microseconds;
- `outliers`: the 256 worst latencies, deadline-ordered, each with the thread
  slot, kernel tid, CPU, deadline and observed time, and `late_us`, plus an
  `evicted` count;
- `steal`: the guest `/proc/stat` steal delta (`before`, `after`,
  `delta_jiffies`) over the measured window.

Warmup samples are discarded. A wake more than one period late counts as a
missed deadline. Percentiles are histogram-quantized to 1 µs; `max_us` is the
exact maximum.

## attribution.json

Evidence only — never a decision input. It joins the retained outliers to
`sched_switch`/`sched_wakeup` by task name (tracepoints report pids in the
initial namespace, which a guest may see differently) and labels each one:

| class | meaning |
| --- | --- |
| `dispatched` | wakeup and dispatch observed; the latency is dispatch cost |
| `runqueue_wait` | woken but not dispatched inside the window; it waited on a runqueue |
| `preempted` | switched out near the deadline while runnable; names the `preemptor` |
| `migrated` | wakeup and dispatch landed on different CPUs |
| `no_capture` | no scheduler event matched |

`coverage` is `ok`, `insufficient`, or `truncated`; the document reports events
examined and any capture loss. A sample with no matching event keeps
`no_capture`; an ambiguous one is not guessed.

Capturing `sched/sched_stat_wait` adds `wait_ns`, the kernel's own runnable-wait
measurement, and can promote a dispatch to `runqueue_wait` when the measured
wait is longer than the dispatch window. Schedstats are off by default, so the
scenario must set `kernel.sched_schedstats=1` on both arms; without the
tracepoint no wait is invented.

## guest.json and scheduler.json

`guest.json` records the arm/run, VM name, image, kernel release, kernel library
path, kernel/workload/agent SHA-256, the guest command line, the mutation ledger
(before/after/restored), and the scheduler artifact SHA-256 when one ran.

`scheduler.json` exists only for sched_ext arms:

```json
{"enabled":true,"nr_rejected":0,"state":"enabled"}
```

The arm requires this before and after the workload; see
[SCHED_EXT.md](SCHED_EXT.md).

## compare.json

Canonical JSON with:

- `baseline`, `candidate`: per-arm medians (runs, samples, missed, p50, p99,
  p999, max);
- `deltas`: `wakeup_p99_pct`, `missed_deadlines`, `throughput_ratio`, and —
  only when the scenario enables the tail gate — `wakeup_p999_pct`;
- `noise`: `wakeup_p99_pct`, and `wakeup_p999_pct` when enabled;
- `thresholds`: the scenario's decision limits, including the optional
  `wakeup_p999_max_regression_pct`;
- `steal`: `gated`, `clean_pairs`, `excluded_pairs`, the policy;
- `decision` and `reasons`;
- `host_mutation`: always false (the host is read-only).

The p999 keys are omitted entirely when the gate is off, so a pre-2.3 document
remains byte-compatible.

## report.md

The human summary: the decision, the per-arm table, the p99 noise floor (and
p999 when enabled), the steal policy result, the deltas, the reasons, and the
inputs (kernel libraries, runs, workload shape). It repeats the canonical
numbers; it does not add any.

## Reading a run

```sh
cat out/report.md
cat out/lab/compare.json
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["decision"], d["reasons"])' \
  out/lab/compare.json
```

A refusal leaves whatever evidence exists before the failure; it never writes a
decision.
