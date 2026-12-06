# Architecture

How a run works and what must stay true. Back to the
[documentation index](README.md).

## Shape

```text
scenario.json
   |
   +-- parse + probe: /dev/kvm, smolvm, both kernel libs, guest binaries,
   |   the scheduler artifact, and non-identical arms
   |
   +-- for run 1..N (alternating arm order)
   |     baseline VM: own state dir, own SMOLVM_LIB_DIR, own kernel lib
   |     candidate VM: own state dir, own SMOLVM_LIB_DIR, own kernel lib
   |       guest: mount debugfs -> apply sysctls -> start scheduler
   |              -> wait enabled -> capture -> workload -> check scheduler
   |              -> restore sysctls
   |       host: read workload/guest/scheduler files through the boundary
   |
   +-- per-arm medians + baseline noise floor + steal pairs -> decision
   |
   +-- evidence: per-run JSON, evidence.jsonl, compare.json, report.md
```

The host CLI never loads BPF, writes `/proc` or `/sys`, changes a scheduler, or
opens a listening socket. Everything that mutates happens in a guest.

## Isolation

- Every arm/run gets its own state directory, its own assembled
  `SMOLVM_LIB_DIR` (`libkrun` plus that arm's `libkrunfw`), and its own VM.
  A VM is never reused across kernels.
- The host share is the only host path the guest sees. Guest-produced files are
  read through `copyGuestFile`/`readGuestFileAlloc`: non-following `lstat`, a
  regular-file check, a size cap, an `fstat` identity re-check, and an
  exclusive 0600 destination.
- Mutations are limited to the scenario's allowlisted `kernel.sched_*` and
  `vm.*` sysctls, applied and verified before the workload and restored after
  it, with a ledger in `guest.json`.
- Every create path has a cleanup path: the machine is stopped and deleted on
  success, failure, and refusal.

## The decision

The verdict is computed from per-arm medians over the interleaved runs, using
the baseline's run-to-run spread as the noise floor:

```text
noise(metric)   = (baseline max - baseline min) / baseline median * 100
delta(metric)   = (candidate median - baseline median) / baseline median * 100
```

- A p99 regression above its threshold and above the noise is `FAIL`; above the
  threshold but inside the noise is `INCONCLUSIVE`.
- The optional p999 gate uses the same rule on the p999 medians, only when the
  scenario declares `wakeup_p999_max_regression_pct`.
- A missed-deadline or throughput breach fails on its own.
- One run per arm cannot establish a noise floor: `INCONCLUSIVE`.
- Steal-contaminated pairs are removed before the medians; too few clean pairs
  is `INCONCLUSIVE`.
- Missing or inconsistent evidence is `REFUSE`.

The rule only escalates: enabling the p999 gate cannot turn a FAIL into a PASS.

## Invariants

1. **Host read-only.** No host scheduler/memory policy, `/proc`, `/sys`, BPF
   syscall, or listener. The only affinity call is in the guest workload.
2. **Guest-only, allowlisted mutations.** Declared sysctls only, verified and
   restored, with a ledger.
3. **Two independent arms.** Separate state, library directory, and VM.
4. **Guest files are untrusted.** Every read goes through the verified boundary.
5. **No partial success.** Missing capabilities, boot/exec/workload failure,
   missing metrics, or inconsistent kernels refuse.
6. **Canonical evidence.** Ascending keys, compact separators, trailing
   newline; the scenario is schema-validated and unknown fields fail closed.
7. **Bounded input.** The scenario is capped at 64 KiB, guest workload JSON at
   1 MiB, capture windows at 1 GiB.
8. **No hidden runtime.** No viewer, daemon, telemetry, or container runtime.
9. **VMs are deleted.** Every create path cleans up on every result.
10. **Tag-first releases.** Publish from a pushed `vX.Y.Z` tag; fix forward.

## Code map

| path | role |
| --- | --- |
| `src/lab/scenario.zig` | scenario contract, parser, canonical writer |
| `src/lab/ab.zig` | orchestration, backend probe, evidence assembly |
| `src/lab/arm.zig` | one arm/run: VM lifecycle, guest script, guest-file reads |
| `src/lab/decision.zig` | noise floor, thresholds, steal gating, verdict |
| `src/lab/attribution.zig` | tail-spike attribution (evidence only) |
| `src/lab/bisect.zig` | binary search over commits, one A/B per probe |
| `src/lab/evidence.zig` | canonical evidence writers and `report.md` |
| `src/lab/smolvm.zig` | smolvm argv and child environment |
| `src/workload/main.zig` | static guest measurement runner |
| `src/guest/main.zig` | static capture agent and scheduler-state verifier |
| `src/core/` | canonical JSON, events, version, sched_ext state parsing |
