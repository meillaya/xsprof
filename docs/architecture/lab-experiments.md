# Two-arm A/B lab design

Status: product 2.0.0, 2026-12-04.

`xsprof` compares a baseline and a candidate Linux kernel on a controlled
periodic workload. The host is read-only; every mutation and measurement
happens inside a microVM.

## Shape

```
scenario.json
   |
   +-- backend probe: KVM, smolvm 1.38.x, both kernel libs, agent, workload
   |
   +-- for run 1..N (alternating arm order)
   |     baseline VM: own state dir, own SMOLVM_LIB_DIR, own kernel lib
   |     candidate VM: own state dir, own SMOLVM_LIB_DIR, own kernel lib
   |       guest: apply sysctls -> workload (+ optional recorder) -> restore
   |       host: read workload.json/guest facts through the safe boundary
   |
   +-- per-arm medians + baseline noise floor -> PASS/FAIL/INCONCLUSIVE
   |
   +-- evidence: per-run JSON, evidence.jsonl, compare.json, report.md
```

The two arms are always separate VMs. The product does not branch a running
VM: a branch copied from one kernel cannot produce a candidate on another
kernel.

## Workload

`xsprof-workload` is a static x86_64-linux-musl binary. Each periodic thread is
pinned to a CPU and sleeps until an **absolute** `CLOCK_MONOTONIC` deadline;
wake-to-run lateness is recorded in a fixed 4096 µs histogram plus an overflow
bucket, with the exact maximum kept. Warmup samples are discarded. A wake more
than one period late counts as a missed deadline. Optional spin threads create
load. The hot loop does not allocate; output is one canonical
`xsprof/workload/v1` document. Percentiles are histogram-quantized to 1 µs
(overflow reports the exact maximum).

## Runs and decision

Runs alternate arm order (`baseline,candidate`, then `candidate,baseline`, ...)
so slow drift affects both arms. The decision uses per-arm medians:

- `wakeup_p99_pct = (candidate_p99 - baseline_p99) / max(baseline_p99, 1)`.
- noise floor = baseline p99 `(max - min) / median * 100` over its runs.
- FAIL if the candidate misses more than `missed_deadline_max`.
- FAIL if `throughput_min_ratio` is declared and the candidate/baseline
  completed-period ratio is below it.
- FAIL if `wakeup_p99_pct` exceeds the scenario threshold **and** the noise
  floor; INCONCLUSIVE if it exceeds the threshold but not the noise floor.
- Fewer than two runs per arm is INCONCLUSIVE: there is no noise floor.
- Missing samples/elapsed or a requested throughput metric without a ratio is
  a REFUSE, not a decision.

## Evidence

Canonical JSON everywhere: `lab/scenario.json`, `lab/evidence.jsonl`,
`lab/compare.json`, per-run `guest.json`; the guest's `workload.json` is stored
byte-for-byte after validation. `report.md` is the only human file. Kernel
library, workload, and agent SHA-256 hashes are recorded so a decision can be
reproduced against the same inputs.

Guest-produced files are read through the verified boundary: non-following
lstat, regular-file check, size cap, fstat identity re-check after open,
streamed copy into an exclusive 0600 destination. The window cap is 1 GiB; the
workload JSON cap is 1 MiB.

## Refusals

No KVM; missing/unsupported smolvm; missing kernel library; missing agent or
workload runner; boot/exec/workload/recorder failure; missing or inconsistent
metrics; a kernel that changes between runs of an arm; identical arms.
Refusals never create the output directory before the probe and never leave a
VM.

## Non-goals

No viewer, host recorder, daemon, incident tooling, container runtime, or
network service. The host never applies a scheduler or memory policy. The
optional recorder is an evidence aid, not a host profiler.
