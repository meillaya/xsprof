# Lab mode threat model

Lab mode, 0.8.0. This covers `xsprof lab run` and `xsprof lab ab` as the code
implements them. The design is
[lab experiments](../architecture/lab-experiments.md); where code and design
differ, this file follows the code.

The host runs the tool and the VMM. The VM is the mutation boundary. Guest
output is reported evidence; the host cannot prove the guest's account.

## Assets and trust boundaries

The assets are host policy (`/proc/sys`, scheduler and memory knobs, tracefs,
cgroups, BPF), host files outside `--out`, the evidence bundle, and the supply
chain.

| Party | Trust | Basis |
|---|---|---|
| Host kernel, operator, `xsprof` | trusted | runs as that user; writes only under `--out` |
| smolvm, libkrun, pinned kernel | trusted host code | operator-supplied; version and path checked, not verified |
| Guest root | untrusted for host safety | confined by the VM; controls everything inside |
| Scenario, BPF text, share files | untrusted input | size-checked, parsed, allowlisted; producer not authenticated |
| Guest workload | not launched | `workload.argv` is validated and stored only |

## The guest/host boundary

The lab mounts one host path: `DIR/.lab/share` at `/share`, read-write.
`createArgv` builds one `-v`; no home, state, SSH agent, or secret is mounted.
The agent is copied there and run as `/share/xsprof-guest` through
`machine exec -- sh -c SCRIPT`.

The host writes only under `DIR`: `.lab/{state,home,tmp,lib,share}` plus the
evidence tree. It writes no host `/proc`, `/sys`, tracefs, cgroup, scheduler,
or BPF state; `qa/no_host_mutation.sh` scans for those patterns. Mutations and
BPF are guest-only: the host composes a shell script, the guest runs it as
root, and every sysctl write targets `/proc/sys/...` in the VM. No container
runtime is started; smolvm boots the microVM directly.

The share is guest-writable, so the guest can replace the window, BPF files, or
agent after boot; in A/B the source and child share it. The host checks sizes,
parses the window, and does not authenticate the producer. The machine is
stopped and deleted on every success and refusal path after create, child first
in A/B.

## Mutation authority

The parser accepts one kind, `sysctl`: a `kernel.sched_*` or `vm.*` key and a
decimal value, with bounded count and unique ids and keys. Anything else
refuses before the probe and before the output directory exists.

The guest reads each key into `beforeN`, installs an EXIT trap that restores it,
writes the declared value, and reads `afterN`; it exits 42 unless the read
matches. After recording it restores, reads `restoredN`, and exits 44 unless
the read equals the original. The host repeats both checks.

`lab/mutations.jsonl` records id, key, kind, before, after, restored, and
result. `restored` is the rollback evidence; there is no `target`, command
hash, or separate rollback field. The ledger is written only on success, so a
refused mutation leaves only the refusal line.

Guest root can still write any sysctl, load BPF, change scheduler attributes,
crash the kernel, or attack the network. The allowlist constrains the request;
the VM is the containment boundary.

## Evidence integrity

Every lab document is canonical JSON: keys ascending, compact separators,
trailing newline. `lab/scenario.json` round-trips byte-stably, and the other
lab files use the core writer. Only the scenario has a schema; `lab-run/v1`
does not exist, so the others are canonical but not schema-validated.

The window is `xsprof/event/v1` NDJSON. The serializer hardcodes
`host_mutation=false`, and the closed event schema has no guest flag. The guest
mutations live in `lab/mutations.jsonl`; the event rows do not carry them.

`lab/bpf.jsonl` holds one ordered row per program: sha256, attached, exit, and
the output and error files; the host hashes the program and requires the
guest's hash marker to match. `lab/branches.jsonl` holds baseline and branch
rows with window hash, bytes, events, kernel, vm, and mutation ids; `lab run`
records no window hash.

The kernel marker is the tracefs path. The guest mounts tracefs and must see
`/sys/kernel/tracing/events/sched/sched_switch`, or exits 41 and the host
refuses, naming the stock-kernel fallback. A stock libkrunfw is never accepted
as lab evidence. `guest.json` records `uname -r` and a fixed path.

The evidence cannot prove that the guest booted the pinned library, that the
window came from the recorder, that `host_mutation=false` is a fact, or that
`before`/`after`/`restored` came from the kernel rather than a guest that
controls `cat`. The BPF hash covers the bytes at hash time, not the loaded
file; `attached` means the process survived a one-second settle, not that the
verifier accepted it. The image is a name, not a digest.

## eBPF

Up to eight bpftrace programs of 8192 bytes. The guest hashes each, starts it
with `ulimit -f`, and stops it with SIGINT so maps dump; a program alive after
30 seconds is SIGKILLed and refused.

The host caps output at 1 MiB and error at 256 KiB and refuses on a hash
mismatch, early exit, failed attach, SIGKILL, missing file, or over-cap file.
Rows are kept when the refusal happens after the markers exist, so the
verifier or attach error stays in `lab/bpf/<id>.err`. Missing bpftrace or
`apk add` is exit 45; no attach is 46.

BPF is guest-only: no code under `src/lab/` issues a host BPF syscall, and
`qa/no_host_mutation.sh` forbids `linux.bpf` outside `src/capture/bpf.zig`. The
`bpf-gate` command is the only host BPF path, requires a hypervisor marker, and
is not lab mode; see [BPF gate](./bpf.md). Only three sched tracepoints are
accepted; kprobes and uprobes live in the program text.

## Supply chain

The lab kernel is libkrunfw 5.5.0 on Linux 6.18.60 at commit
`db0518617a013fa4af34722aaa7268962b31085b`. `lab/kernel/build.sh` checks out
that commit, applies the tracing config patch, and builds with the host
compiler.

The library is not tracked (budget 13 MiB total, 2 MiB per file; it is about
25 MiB), so it ships as a release asset or is built locally. The host copies it
into `.lab/lib`, creates `libkrunfw.so.5`, and sets `SMOLVM_LIB_DIR`; the probe
checks the path, not the hash.

smolvm comes from `XSPROF_SMOLVM` or `PATH`; the probe accepts any version
string starting `1.38.`, and 1.38.3 is the verified release. The lab verifies
no signature or hash, and smolvm runs on the host, so it is trusted. libkrunfw
and Linux are GPL-2.0: a distributed binary must carry the recipe, patch, and
pinned upstream trees.

## Mounts, network, ports, and secrets

One mount: `DIR/.lab/share` at `/share`, read-write, for the agent, window, and
BPF files. No other host path is mounted, and the guest receives no host
secret.

The child env is an allowlist: `PATH`, `TMPDIR`, `LANG`, `LC_ALL`, `USER`,
`LOGNAME`, with `HOME` and the XDG dirs under `.lab/home`, `TMPDIR` under
`.lab/tmp`, and `SMOLVM_LIB_DIR` and `--state-dir` under `.lab`. The three
`XSPROF_*` paths are read on the host and not forwarded.

Every machine gets `--net`. The lab publishes no host port; `createArgv` has no
publish or forward flag. The guest can reach whatever smolvm's network routes
to, and the lab configures no private network or firewall.

A scenario chooses the image name, CPUs and memory within caps, tracepoints,
sysctl writes, and BPF text. It cannot add a mount, publish a port, add a
device, or choose the output directory. The BPF text is guest-root code, so a
scenario is code.

The lab mounts no host secrets because the guest is untrusted and the share is
guest-writable. The host collects guest files through a verified boundary:
`lstat` with `follow_symlinks=false`, require a regular file within the byte
cap, open it, and require the opened inode and size to match the `lstat`; the
copy is exclusive and bounded (1 GiB window; 1 MiB/256 KiB BPF). A
final-component symlink or non-regular file is refused, not read.

## Out of scope

Hostile local co-tenants, other host users, other VMs, KVM bugs, and side
channels. A malicious host operator, who supplies the smolvm, kernel library,
image, and output path. The cloud control plane: there is none. Memory safety
of smolvm, libkrun, libkrunfw, and Linux: a VMM escape is outside this model.
The guest image's own services. The unkernel replay lane, which is not `lab
run` or `lab ab`; see the [lab guide](../guides/lab.md).

## Failure modes

| Refusal | Where | Why fail-closed |
|---|---|---|
| Invalid scenario | `scenario.parse`, before probe | no VM, no out dir |
| No KVM, smolvm, version, kernel, or agent | `backend.probe` | no VM, no out dir |
| Output dir exists, or bundle/compare write fails | `run` / `ab` | no overwrite, no success |
| `create`/`start`/`exec` fails | `smolvm.run` | machine deleted, no PASS |
| No tracefs or `sched_switch` | guest 41 | no fallback, no window |
| Mutation or restore differs | guest 42/44 and host check | trap restores, refuse |
| Recorder fails, window missing or empty | guest 43, `run` / `ab` | no window, no empty arm |
| bpftrace missing, no attach, hash mismatch, early exit, SIGKILL, over cap | guest 45/46, `bpf.collect` | refuse, rows and `.err` kept |
| Branch rejected, not ready, kernel mismatch | `ab` | both VMs deleted |

Every path returns `ok` or `refused`; the CLI prints `lab: REFUSE: <reason>`
and exits 1. A refused run writes no success record.

## Known gaps

- The eBPF design still names `xsprof/bpf-event/v1` rows, libbpf objects, and
  an attach-point record; the code writes `lab/bpf.jsonl`, runs bpftrace text
  only, and keeps the attach point in the `.bt` file.
- The host follows symlinks when copying the window and BPF files out of the
  guest-writable share, and it copies each file whole before the size check.
- `lab run` records no window hash, and the lab does not hash the kernel
  library, smolvm, or the guest agent at run time. BPF attach evidence is
  liveness; the verifier record is in `.err` only when attach fails.
- `workload.argv` is not launched and `assert` is not evaluated.
- The guest-file boundary protects the final component. A guest can still
  replace an intermediate directory in the share with a symlink, swap a regular
  file for a FIFO between `lstat` and open (the open can block before the
  `fstat` refuses), or rewrite the inode's bytes after `fstat`; the byte cap
  and the hash of the copied bytes still hold.
