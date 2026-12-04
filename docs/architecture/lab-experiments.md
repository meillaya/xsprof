# Lab experiments

Status: proposed product decision, 2026-12-03.

`xsprof` records one host read-only. That answers "what happened". It cannot
answer "what changes if". Scheduler, memory, and eBPF work needs a machine you
can break, and a record that survives the breaking.

Lab mode adds that machine without weakening record mode: a Linux VM, declared
mutations, full eBPF, and the same canonical evidence. The host stays read-only.

## Two modes

| Mode | Machine | Mutation | Evidence |
|---|---|---|---|
| record | this host | forbidden | canonical event stream, incident bundle |
| lab | a VM | declared, guest only | event stream plus mutation ledger and guest facts |

Event rows keep `host_mutation=false`; the event schema is closed and has no
guest flag. The guest mutations live in `lab/mutations.jsonl`, one canonical row
per change with before, after, and restored values. There is no third mode and
no implicit mutation.

## Backends

- **smolvm 1.38.3** (libkrun, KVM) is the primary backend. Verified on the
  CachyOS host: boot, `machine exec`, live host mounts, named machines, and the
  create/start/exec/delete lifecycle.
- **unkernel** is the portable replay backend. Verified: the real
  `xsprof 0.7.0` aarch64 release runs in its Debian guest and produces the same
  causal `why` report from a fixture, with a 9p host mount.
- No podman, docker, or container image build path. smolvm boots microVMs
  directly.

## Lab kernel

The stock libkrunfw guest kernel has `CONFIG_BPF_SYSCALL` and
`CONFIG_PERF_EVENTS`, but `CONFIG_FTRACE` and `CONFIG_DEBUG_FS` are not set, so
there is no tracefs and no sched tracepoint. `bpftrace` fails with
`Error reading events from /sys/kernel/tracing/available_events`.

The lab kernel is the pinned libkrunfw build with these options added on top of
Linux 6.18.60: FTRACE, FUNCTION_TRACER, DYNAMIC_FTRACE, TRACEPOINTS,
EVENT_TRACING, DEBUG_FS, KPROBES, KPROBE_EVENTS, UPROBES, UPROBE_EVENTS,
KRETPROBES, FTRACE_SYSCALLS, BPF_EVENTS, BPF_LSM, BPF_JIT, STACKTRACE,
DEBUG_INFO, DEBUG_INFO_DWARF5, DEBUG_INFO_BTF. BTF gives the guest
`/sys/kernel/btf/vmlinux` for CO-RE field access; the build strips DWARF from
`vmlinux` before it is bundled and keeps `.BTF`. `CONFIG_LSM` keeps `bpf`.

Verification on 2026-12-03: the guest reports `/sys/kernel/tracing`, the kernel
registers the mount points from `tracefs_init` and `debugfs_init`, and a three
second `bpftrace` sample of `tracepoint:sched:sched_switch` filled a per-comm
map while a host directory mounted read-write carried a file both ways.

The recipe, the config diff, and the expected sha256 live in `lab/kernel/`. The
built library is a release asset, not a tracked file, because the repository
size budget forbids it. smolvm loads it through `SMOLVM_LIB_DIR`, which must
contain `libkrun.so` and `libkrunfw.so.5` by name. A missing name makes smolvm
fall back to its stock kernel silently, so the lab refuses when the guest has no
`/sys/kernel/tracing` mount point.

## Scenario file

`xsprof/lab-scenario/v1`, canonical JSON, validated like every other wire
schema:

```json
{
  "schema": "xsprof/lab-scenario/v1",
  "vm": {"image": "alpine", "cpus": 4, "memory_mib": 4096},
  "workload": {"argv": ["sh", "-c", "sleep 30"], "seconds": 30},
  "capture": {"tracepoints": ["sched/sched_switch", "sched/sched_wakeup"]},
  "mutations": [
    {"id": "m1", "kind": "sysctl", "key": "kernel.sched_rr_timeslice_ms", "value": "200"}
  ],
  "assert": {"max": {"offcpu.p95_us": 5000}}
}
```

`xsprof lab run scenario.json` boots the VM, applies the mutations, records one
window, restores every sysctl, and writes the evidence bundle.

## Branch A/B

`xsprof lab ab scenario.json --out DIR` answers "what changes if" against a
control that shares the source's state. The source is started with
`machine start --branchable` and records `baseline.ndjson` unmutated. smolvm
then boots an independent child from a CoW checkpoint of the running source
(`machine branch --from SRC --name CHILD --no-wait-ready`); the host waits with
a bounded `exec` probe and applies the scenario's mutations only in the child
before recording `branch.ndjson`. Both machines are stopped and deleted on
success and on refusal.

Evidence:

- `baseline.ndjson`, `branch.ndjson`: the two windows;
- `baseline/` and `branch/`: the normal incident bundle (`window.ndjson`,
  `summary.json`, `report.html`, `trace.json`);
- `lab/branches.jsonl`: one canonical row per role (role, vm, kernel, events,
  window_bytes, window_sha256, mutation ids; the baseline list is empty);
- `lab/mutations.jsonl`: the branch ledger only;
- `lab/scenario.json`: the canonical scenario;
- `lab/compare.json`: a standard `xsprof/compare/v1` report built from the two
  windows through the same analysis path as `xsprof compare`.

Refusal is fail-closed: a branch smolvm rejects (its own message, including
"was not started as branchable"), a child that never becomes ready, either
capture failing, or a mutation that is missing, unapplied, or unrestored. A
scenario with `bpf` programs is refused by `ab` rather than silently dropped;
the eBPF lane is a single-VM feature.

## Session protocol

- Control: `smolvm machine exec`.
- Evidence: a host directory mounted into the guest. The guest agent writes the
  canonical NDJSON window; the shell script prints `XSPROF key=value` markers on
  stdout, which the host parses after the exec returns. No socket and no result
  file are required.
- Guest agent: a static Zig binary built from `src/guest/`, reusing
  `src/capture/` and `src/core/`. It runs as root inside the VM.

## Mutations

M0 and M1 accept one kind, `sysctl`: an exact `kernel.sched_*` or `vm.*` key and
a decimal value. cgroup v2 knobs, module load, and BPF attach/detach are
planned for M3 and are not accepted yet.

Each entry records id, key, kind, before, after, and restored. Restore is a
direct sysctl write-back, checked in the guest and again on the host. The VM
snapshot and `keep_vm` options are not implemented; A/B uses smolvm's branch
checkpoint, not a per-mutation snapshot.

## eBPF

Tracepoints, kprobes, uprobes, and CO-RE field access from `bpftrace` text;
libbpf objects are not implemented. The guest writes each program, attaches it
beside the recorder, and stops it with SIGINT so maps dump. Evidence is
`lab/bpf.jsonl` (sha256, attach liveness, exit status, sizes) plus
`lab/bpf/<id>.{bt,txt,err}`; an attach or verifier failure keeps the error file
and refuses the run. The attach point is the program text, and a verifier
record exists only when attach fails. CO-RE kprobes are covered by
`fixtures/lab/btf-core.scenario.json`. The kernel enables BPF LSM, but bpftrace
has no LSM probe type (PR #1347 closed unmerged, issue #4182 open), so LSM
attach needs a libbpf or bpftool lane and is not part of 1.0.

## Evidence

The existing incident bundle plus:

- `lab/guest.json`: kernel, image, perf_event_paranoid, tracefs proof, mutation result;
- `lab/mutations.jsonl`: the ledger;
- `lab/bpf/`: programs, verifier output, events;
- `lab/scenario.json`: the canonical scenario that produced the run.

No guest evidence is accepted without the lab kernel marker. A stock kernel is
REFUSE, never a silent fallback.

## Refusal states

- no KVM: REFUSE with the reason;
- smolvm missing or unsupported: REFUSE;
- stock kernel, no `/sys/kernel/tracing` mount point: REFUSE;
- tracefs present but `sched_switch` absent: REFUSE;
- mutation outside the allowlist: REFUSE before boot.
- A/B only: branch rejected or the child never ready, a missing/empty window,
  an unapplied or unrestored branch mutation, or a `bpf` scenario: REFUSE.

## Gates

- schema and unit tests in `check`; scenario fixtures under `fixtures/lab/`;
- `lab-smoke`, KVM only: `lab run` on the mutation, bpf, and btf-core fixtures
  and one `lab ab` case, with evidence/branches/compare assertions;
- replay lane, no KVM: `qa/unkernel_replay.sh` cross-builds the aarch64 CLI and
  runs `why` and `metrics` on a fixture in Debian 13 aarch64 under unkernel,
  asserting canonical bytes against the expected report; this is the portable
  CI lane;
- `no_host_mutation.sh` keeps record rows at `host_mutation=false`; lab
  mutation evidence is the ledger, not an event field.

## Milestones

- **M0** (two weeks): `lab run` command, scenario v1, smolvm backend, one
  sysctl mutation, evidence bundle.
- **M1** (four weeks): eBPF lane, checkpoint and branch A/B, `lab-smoke` gate.
- **M2** (six weeks): unkernel replay lane, docs, release 0.8. Lab windows
  replay through the existing viewer (`xsprof ui --replay DIR/window.ndjson`);
  a dedicated Lab route waits for `ui-spec/v2`.
- **M3** (shipped in 1.0): BTF and CO-RE kprobes with the btf-core fixture and
  lab-smoke attachment checks; BPF LSM is enabled but needs a libbpf or
  bpftool lane; threat model and the measured 1.0 evidence.

## Out of scope

Writing a VMM, container runtimes, a cloud service, and a viewer rewrite.

## Open decisions

- Scenario encoding: canonical JSON only, or TOML for hand editing.
- Evidence transport for M0: file at exit, or a streamed channel over the
  mounted directory.
- Lab kernel delivery: release asset (default) or built on demand.
