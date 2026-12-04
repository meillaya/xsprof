# Lab kernel

The VM kernel the lab mode runs. It is libkrunfw (the guest firmware smolvm
loads) built from Linux 6.18.60 with tracing enabled, so the guest has tracefs,
sched tracepoints, kprobes, and the BPF tracing hooks.

## Why a custom kernel

The stock libkrunfw kernel sets `CONFIG_BPF_SYSCALL` and `CONFIG_PERF_EVENTS`,
but not `CONFIG_FTRACE` and `CONFIG_DEBUG_FS`. There is no tracefs, so
`bpftrace` fails with:

```
ERROR: Failed to open kernel function info: Error reading events from
/sys/kernel/tracing/available_events (No such file or directory)
```

## What the patch adds

`config-xsprof.patch` appends 16 options to `config-libkrunfw_x86_64`:

FTRACE, FUNCTION_TRACER, DYNAMIC_FTRACE, TRACEPOINTS, EVENT_TRACING, DEBUG_FS,
KPROBES, KPROBE_EVENTS, UPROBES, UPROBE_EVENTS, KRETPROBES, FTRACE_SYSCALLS,
BPF_EVENTS, BPF_LSM, BPF_JIT, STACKTRACE.

`CONFIG_DEBUG_INFO_BTF` stays off: the first release traces tracepoints, not
CO-RE. `CONFIG_LSM` already keeps `bpf` after `olddefconfig`.

## Build

```sh
lab/kernel/build.sh
```

Pins libkrunfw at commit `db0518617a013fa4af34722aaa7268962b31085b` (libkrunfw
5.5.0, Linux 6.18.60), applies the config patch, builds with the host compiler,
and leaves `build/libkrunfw/libkrunfw.so.5.5.0`. `bc` comes from Nix when the
host lacks it; `pyelftools` comes from a build-local venv.

## Verify

```sh
lab/kernel/verify.sh
```

Needs `/dev/kvm` and runs on the host, never in CI. It downloads smolvm 1.38.3
into `build/`, assembles a lib dir with `libkrun.so`, `libkrun.so.2`, and the
lab `libkrunfw.so.5`, then boots Alpine, mounts tracefs, traces
`tracepoint:sched:sched_switch` for three seconds, round-trips a host mount, and
runs a create/start/exec/delete lifecycle. Output is tee'd to
`build/evidence/verify-<ts>.log`.

Recorded on 2026-12-03 on the CachyOS host: the guest registered
`/sys/kernel/tracing` and `/sys/kernel/debug`, `bpftrace 0.27.1` filled a
per-comm map (`memfd:agent`, `swapper/N`, `kworker/*`), the host mount carried a
file both ways, and the lifecycle passed. The built library hashed
`dea7863c70c8e5236e124ca407cc75bbda331e13be99281ddd81b8c4fe17b1d0` with gcc
16.2.1; a different compiler produces a different hash, so treat that value as
the build record, not a reproducibility claim.

## Loading it

smolvm only uses the library when `SMOLVM_LIB_DIR` contains `libkrun.so` and
`libkrunfw.so.5` by name. If either is missing it warns and falls back to the
stock kernel, which has no tracefs; `verify.sh` fails on that warning. The lab
command must apply the same rule and REFUSE, never boot the stock kernel.

## Distribution

The built library is a release asset, not a tracked file; the repository size
budget forbids a 25 MiB binary. The recipe, the pinned commit, and the config
patch are tracked so anyone can rebuild it. libkrunfw and the Linux kernel are
GPL-2.0 only; a distributed binary must be accompanied by the corresponding
source, which is this recipe plus the pinned upstream trees.
