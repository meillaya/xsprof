# Lab mode quickstart

Record mode captures this host read-only. Lab mode runs Linux in a microVM with
a tracing kernel, so you can change the machine, load eBPF, and still write the
same canonical evidence.

The VM is disposable. The host stays read-only. There is no podman or docker
anywhere in this path.

## Prerequisites

- Linux with `/dev/kvm` accessible to your user.
- **smolvm 1.38.x** (daemonless microVM runtime), on `PATH` or in
  `XSPROF_SMOLVM`.
- The **lab kernel library**: build it once, or use the asset attached to a
  release and point `XSPROF_LAB_KERNEL_LIB` at it.
- The repository toolchain: `./tools/zig` (pinned 0.17.0).

Build the kernel (about five minutes, pins libkrunfw and Linux 6.18.60 with
ftrace, tracefs, kprobes, and BPF events):

```sh
lab/kernel/build.sh
lab/kernel/verify.sh     # optional: boots it and traces sched_switch
```

Build the agent and host binary:

```sh
./tools/zig build        # zig-out/bin/xsprof and the static xsprof-guest
```

## One scenario

```sh
XSPROF_SMOLVM=/path/to/smolvm \
./zig-out/bin/xsprof lab run fixtures/lab/sched-tunable.scenario.json --out /tmp/lab
```

The run boots the pinned kernel, mounts tracefs, records a bounded
`sched_switch` window, applies `kernel.sched_rr_timeslice_ms=200` inside the
guest, verifies it, records, restores it, verifies the restore, then deletes the
VM. The output directory holds:

```text
window.ndjson              the canonical event window from the guest
summary.json               metrics and the advisor input
report.html                the human report
trace.json                 Chrome Trace export
lab/scenario.json          canonical scenario that produced the run
lab/guest.json             kernel, perf_event_paranoid, tracefs proof
lab/mutations.jsonl        before/after/restored for the sysctl ledger
```

Nothing in `lab/` claims host mutation: the event rows keep
`host_mutation=false`, and the ledger says the change was guest-only and
restored.

## eBPF beside the recorder

```sh
XSPROF_SMOLVM=/path/to/smolvm \
./zig-out/bin/xsprof lab run fixtures/lab/bpf-sched.scenario.json --out /tmp/bpf
```

The scenario declares bpftrace programs. The guest installs bpftrace, runs each
program beside the recorder, and stops them with SIGINT so maps dump. Evidence
adds `lab/bpf.jsonl` plus `lab/bpf/<id>.{bt,txt,err}` with the program hash,
attach outcome, exit status, and sizes. A program that fails to attach refuses
the run; it is never logged as a partial success.

## A/B on a branch

```sh
XSPROF_SMOLVM=/path/to/smolvm \
./zig-out/bin/xsprof lab ab fixtures/lab/ab-sched.scenario.json --out /tmp/ab
```

The source starts branchable and records an unmutated baseline. smolvm then
branches the running VM into a CoW child, the scenario's mutations apply only in
the child, and the child records the branch window. Both VMs are deleted, child
first. Evidence keeps both windows, both incident bundles, `lab/branches.jsonl`,
the branch mutation ledger, and a standard `xsprof/compare/v1` report.

## Refusals

Every missing piece is an explicit refusal with a reason, never a silent
fallback or a fabricated window:

- no `/dev/kvm`, no smolvm 1.38.x, no lab kernel library, no guest agent;
- a guest without `/sys/kernel/tracing`, which means smolvm ignored
  `SMOLVM_LIB_DIR` and booted its stock kernel;
- tracefs without `sched_switch`;
- a mutation outside `kernel.sched_*` or `vm.*`, or one that does not verify;
- a branch smolvm rejects, a child that never becomes ready, mismatched kernels,
  or a `bpf` scenario passed to `lab ab` (the eBPF lane is single-VM).

## Limits

M1 records `workload.seconds`; it validates and stores `workload.argv` but does
not launch the workload yet, and `assert` is not evaluated. The viewer has no
lab route until `ui-spec/v2`; evidence is read from the files and the existing
reports.

Details: [lab experiments](../architecture/lab-experiments.md), and the kernel
recipe in `lab/kernel/README.md`.
