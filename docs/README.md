# Documentation

Every page, by what you want to do. Back to the [project README](../README.md).

## Start here

- [SETUP.md](SETUP.md): host requirements, the kernel/scheduler/CLI builds, environment variables, the first run, and the fix for each common failure.
- [SCENARIOS.md](SCENARIOS.md): the scenario contract, the four workload profiles, the decision thresholds (including the optional p999 tail gate), steal policy, and the committed fixtures.

## Scheduler work

- [SCHED_EXT.md](SCHED_EXT.md): running a BPF scheduler inside the guest — the kernel options, the pinned scx build and its one patch, the six-scheduler matrix, and scheduler-vs-scheduler A/B.
- [BISECT.md](BISECT.md): `xsprof bisect` — searching a scheduler repository's history for the commit that regressed a scenario.

## Measure

- [PERFORMANCE.md](PERFORMANCE.md): the benchmark protocol and the recorded EEVDF vs `scx_lavd` and `scx_bpfland` results, plus the older kernel-config A/B.
- [EVIDENCE.md](EVIDENCE.md): what every run writes — the workload JSON, the guest facts, tail attribution, the scheduler state, `compare.json`, and `report.md`.

## Operate

- [CI.md](CI.md): the reusable self-hosted KVM workflow, its inputs and caching, and how to run the same gates from a scheduler repository.
- [LIMITATIONS.md](LIMITATIONS.md): what the lab cannot tell you, stated plainly.

## Engineering

- [ARCHITECTURE.md](ARCHITECTURE.md): the two-arm lifecycle, isolation boundaries, the decision math, and the invariants every change must preserve.
- [MAINTAINING.md](MAINTAINING.md): toolchain, gates, adding a scenario field, canonical JSON, releases, and ownership of `lab/kernel/`.
