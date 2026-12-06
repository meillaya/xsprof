# Lab kernel

The VM kernel the lab mode runs. It is libkrunfw (the guest firmware smolvm
loads) built from Linux 6.18.60 with tracing and BTF enabled, so the guest has
tracefs, sched tracepoints, kprobes, the BPF tracing hooks, and
`/sys/kernel/btf/vmlinux` for CO-RE.

## Why a custom kernel

The stock libkrunfw kernel sets `CONFIG_BPF_SYSCALL` and
`CONFIG_PERF_EVENTS`, but not `CONFIG_FTRACE` and `CONFIG_DEBUG_FS`. There is no
tracefs, so `bpftrace` fails with:

```
ERROR: Failed to open kernel function info: Error reading events from
/sys/kernel/tracing/available_events (No such file or directory)
```

The stock config also has no BTF (`CONFIG_DEBUG_INFO_NONE=y`), so CO-RE field
access is unavailable there.

## What the patch adds

`config-xsprof.patch` appends 19 options to `config-libkrunfw_x86_64`:

FTRACE, FUNCTION_TRACER, DYNAMIC_FTRACE, TRACEPOINTS, EVENT_TRACING, DEBUG_FS,
KPROBES, KPROBE_EVENTS, UPROBES, UPROBE_EVENTS, KRETPROBES, FTRACE_SYSCALLS,
BPF_EVENTS, BPF_LSM, BPF_JIT, STACKTRACE, DEBUG_INFO, DEBUG_INFO_DWARF5,
DEBUG_INFO_BTF.

BTF gives the guest `/sys/kernel/btf/vmlinux`, so a CO-RE kprobe such as
`kprobe:try_to_wake_up { @[str(((struct task_struct *)arg0)->comm)] = count(); }` attaches.
`CONFIG_DEBUG_INFO_REDUCED` and `CONFIG_DEBUG_INFO_SPLIT` stay off, and
`CONFIG_LSM` keeps `bpf`.

`makefile-strip.patch` runs `$(STRIP) --strip-debug` on `vmlinux` (x86_64 only)
right before `bin2cbundle.py`, so the intermediate stays small. `.BTF` is not a
debug section and is kept. The library would not grow from DWARF either way:
`bin2cbundle.py` copies PT_LOAD segments only, so it grows by the `.BTF`
section plus the alignment padding the larger RX segment adds.

## BTF, CO-RE, and LSM

`CONFIG_DEBUG_INFO_BTF` is what CO-RE needs, and it is the BTF that `bpftool`
and libbpf read from the guest.

BPF LSM is enabled in the kernel (`CONFIG_BPF_LSM`, `bpf` in `CONFIG_LSM`), but
bpftrace has no LSM probe type: PR #1347 "Add lsm probe support" was closed
unmerged and issue #4182 "Add support for LSM hooks" is open. `lsm:file_open`
therefore does not exist in the lab; LSM attach needs a libbpf or bpftool
loader and is planned for a later release.

## Variants

`build.sh` builds one library per variant from one recipe; a variant differs
only by a config overlay:

| variant | preemption | HZ | output |
| --- | --- | --- | --- |
| baseline (default) | `PREEMPT_NONE` with `PREEMPT_DYNAMIC=y` | 250 | `build/libkrunfw/libkrunfw.so.5.5.0` |
| candidate | static `PREEMPT=y`, `PREEMPT_DYNAMIC` off | 1000 | `build/candidate/libkrunfw/libkrunfw.so.5.5.0` |
| sched-ext | static `PREEMPT=y`, `PREEMPT_DYNAMIC` off | 1000 | `build/sched-ext/libkrunfw/libkrunfw.so.5.5.0` |

`sched-ext` is the candidate configuration plus `CONFIG_SCHED_CLASS_EXT=y` and
`CONFIG_SCHEDSTATS=y`, `CONFIG_IKCONFIG`/`CONFIG_IKCONFIG_PROC` so the guest
exposes `/proc/config.gz`, and `CONFIG_CPU_FREQ`/`CONFIG_KALLSYMS_ALL` for the
per-CPU ksyms `scx_lavd` resolves. libbpf refuses any BPF object that declares a
`CONFIG_*` `__kconfig` extern when it cannot read a kernel config, and most
`scx` schedulers declare one, so without those options they fail before
creating a map. A scenario arm can then load a BPF scheduler inside the guest.
Both arms of a sched_ext scenario use this one library and differ only by the
`scheduler_artifact` they run; `lab/scx/build.sh` builds a scheduler for it.

```sh
lab/kernel/build.sh                    # baseline
lab/kernel/build.sh --variant candidate
```

`XSPROF_LAB_KERNEL_VARIANT` is the env equivalent, and
`XSPROF_LAB_KERNEL_BUILD` moves the build root (the candidate stays under
`<root>/candidate`). Each variant keeps its own checkout, so switching never
mixes applied patches.

`config-candidate.patch` applies after `config-xsprof.patch`. Disabling
`PREEMPT_DYNAMIC` is what makes the candidate a static full-preempt kernel
instead of a dynamic kernel that defaults to none; together with 1000 Hz it
changes wakeup and preemption behavior while every device, tracing, BPF, and
BTF option stays as in the baseline. The overlay also sets
`CONFIG_LOCALVERSION="-xsprof-candidate"`, so the guest's `uname -r` names the
arm in the A/B evidence (`XSPROF kernel=`), which otherwise reads `6.18.60` for
both.

For an A/B run, give each arm its own `SMOLVM_LIB_DIR` with `libkrun.so`,
`libkrun.so.2`, and that arm's `libkrunfw.so.5`; never share a lib dir or a VM
between the arms.

## Build

```sh
lab/kernel/build.sh
```

Pins libkrunfw at commit `db0518617a013fa4af34722aaa7268962b31085b` (libkrunfw
5.5.0, Linux 6.18.60), applies the base patches (and the candidate overlay when
selected), builds with the host compiler, and leaves the variant's library.
`bc` comes from Nix when the host lacks it; `pyelftools` comes from a
build-local venv. `pahole` must be on `PATH`; 1.32 built these kernels.

## Verify

```sh
lab/kernel/verify.sh
```

Needs `/dev/kvm` and runs on the host, never in CI. It downloads smolvm 1.38.3
into `build/`, assembles a lib dir with `libkrun.so`, `libkrun.so.2`, and the
lab `libkrunfw.so.5`, then boots Alpine, mounts tracefs, traces
`tracepoint:sched:sched_switch` for three seconds, round-trips a host mount,
and runs a create/start/exec/delete lifecycle. Output is tee'd to
`build/evidence/verify-<ts>.log`. The repository-level `qa/lab_smoke.sh` runs
the `btf-core` scenario and requires its CO-RE row to attach with non-empty
map output.

Recorded on 2026-12-04 on the CachyOS host with gcc 16.2.1 and pahole 1.32:

| variant | vmlinux after strip | `.BTF` | library | sha256 |
| --- | ---: | ---: | ---: | --- |
| baseline | 39,383,064 | 4,595,737 | 31,786,688 | `0034cb22c1c397865ae0cd4998ebc1dede6a3bddc912c29430955ab445c16e80` |
| candidate | 39,393,240 | 4,594,882 | 31,852,224 | `11c1eb80fa12f3045eb4f309f4552100c2f4bc234dee5f52fad5c54ddbd9ab8b` |

Both have zero `.debug_*` sections after the strip, a valid `.BTF` section that
`bpftool btf dump` reads, and that section inside the kernel payload (the
candidate's banner reads `6.18.60-xsprof-candidate`). The baseline is 6,291,456
bytes over the earlier 25,495,232-byte build at this pin: 4,595,737 bytes of
`.BTF`, 1,680,420 bytes of `bin2cbundle.py` alignment padding from the larger
RX segment, and the rest section growth and rounding. The candidate is 64 KiB
larger than the baseline: its raw bundle is 12,288 bytes larger and crosses
into the next 64 KiB rounding step, and its `.BTF` is 855 bytes smaller. A
different compiler produces a different hash, so treat these as build records,
not reproducibility claims.

Earlier tracing evidence (2026-12-03) still holds: the guest registered
`/sys/kernel/tracing` and `/sys/kernel/debug`, `bpftrace 0.27.1` filled a
per-comm map (`memfd:agent`, `swapper/N`, `kworker/*`), and the host mount
carried a file both ways.

## Loading it

smolvm only uses the library when `SMOLVM_LIB_DIR` contains `libkrun.so` and
`libkrunfw.so.5` by name. If either is missing it warns and falls back to the
stock kernel, which has no tracefs; `verify.sh` fails on that warning. The lab
command must apply the same rule and REFUSE, never boot the stock kernel.

## Distribution

The built library is a release asset, not a tracked file; the repository size
budget forbids a 31 MiB binary. The recipe, the pinned commit, and the patches
are tracked so anyone can rebuild either variant. libkrunfw and the Linux kernel are
GPL-2.0 only; a distributed binary must be accompanied by the corresponding
source, which is this recipe plus the pinned upstream trees.
