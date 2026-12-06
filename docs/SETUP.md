# Setup

Requirements, the three builds, and the first run. Back to the
[documentation index](README.md).

## What you need

- Linux x86_64 with `/dev/kvm` writable by you. Everything runs in microVMs;
  the host is never mutated.
- [smolvm](https://github.com/smol-machines/smolvm) 1.38.x, on `PATH` or in
  `XSPROF_SMOLVM`.
- Zig 0.17.0 through `./tools/zig` (it bootstraps the pinned toolchain).
- A guest userspace that can run the scheduler binary. The `scx_*` binaries
  are glibc-dynamic, so Alpine's musl userspace will not execute them. An
  unpacked rootfs directory works: pass it as `vm.image` with a `./` prefix
  (for example `./lab/scx/build/rootfs`) or through `XSPROF_SCX_IMAGE`, which
  the sched_ext gates use.
- About 40 GB of free disk if you build all three kernels, and a quiet host for
  measurements (see [PERFORMANCE.md](PERFORMANCE.md)).

No root, display, Python, or container runtime is required.

## Build the CLI and guest binaries

```sh
./tools/zig build
```

This installs `zig-out/bin/xsprof` (host CLI), `xsprof-guest` (static capture
agent), and `xsprof-workload` (static workload runner). The guest binaries are
always x86_64-linux-musl.

## Build the kernels

```sh
lab/kernel/build.sh                     # baseline: PREEMPT_NONE, 250 Hz
lab/kernel/build.sh --variant candidate # PREEMPT, 1000 Hz
lab/kernel/build.sh --variant sched-ext # candidate config + sched_ext support
```

The builds are pinned to libkrunfw and Linux 6.18.60 (see
`lab/kernel/README.md`). They take about 12 minutes each on 16 cores. The
sched-ext variant is the one a scheduler arm needs; both arms then share that
library and differ only by the scheduler artifact.

The kernel build caches its source tree. A changed config overlay is re-read on
the next build; an unchanged recipe does not rebuild.

## Build a scheduler

```sh
lab/scx/build.sh                          # scx_bpfland, the default example
lab/scx/build.sh --variant scx_lavd       # the EEVDF comparison in the docs
lab/scx/build.sh --variant xsprof_fifo    # the in-repo reference scheduler
```

The scheduler is compiled against the lab kernel's own BTF, which is what makes
its `struct_ops` map match the guest kernel. A scheduler built for another
kernel attaches nothing and fails with `EINVAL`. See
[SCHED_EXT.md](SCHED_EXT.md).

## Run one A/B

```sh
XSPROF_SMOLVM=/path/to/smolvm \
./zig-out/bin/xsprof ab fixtures/ab/scx-lavd.scenario.json --out /tmp/scx-ab
```

`--out` must not exist. The command prints one line with the decision and the
p99 medians, then writes the evidence tree. Exit codes: `0` PASS, `1` FAIL,
`2` usage, `3` INCONCLUSIVE, `4` REFUSE.

For a measurement that keeps its evidence for the docs, use the benchmark
runner:

```sh
XSPROF_SMOLVM=/path/to/smolvm sh qa/benchmark.sh
# evidence under lab/scx/build/bench/<scenario>/
```

## Environment

| variable | meaning |
| --- | --- |
| `XSPROF_SMOLVM` | smolvm binary, when it is not on `PATH` |
| `XSPROF_SCX_IMAGE` | glibc image/rootfs for the sched_ext smoke and bisect gates |
| `XSPROF_SCX_KERNEL_LIB` | kernel library override for the smoke gate |
| `XSPROF_SCX_SCHEDULER` | scheduler artifact override for the smoke gate |
| `XSPROF_BENCH_OUT` | benchmark evidence root (default `lab/scx/build/bench`) |
| `XSPROF_LAB_KERNEL_BUILD` | kernel build root (default `lab/kernel/build`) |
| `XSPROF_SCX_BUILD` | scheduler build root (default `lab/scx/build`) |

## Common failures

| symptom | cause and fix |
| --- | --- |
| `this kernel has no sched_ext support` (exit 4) | the arm is using a baseline/candidate library; point both arms at the sched-ext variant |
| `the scheduler did not reach enabled` (exit 46) | scheduler and kernel were built for different BTFs, or the guest cannot run the binary (glibc vs musl); rebuild both from this checkout |
| `pull image: ... UNAUTHORIZED` | `vm.image` was read as a registry reference; prefix a local path with `./` or use an absolute path |
| `failed to open system Kconfig` in the scheduler log | the guest kernel has no `/proc/config.gz`; use the sched-ext variant from this recipe |
| `No debugfs mount found` | run the scheduler outside the arm without mounting debugfs; the arm mounts it, manual runs must too |
| `/dev/kvm is not available` (exit 2) | run on a KVM host or a self-hosted CI runner; the gates skip rather than pretend |
| `INCONCLUSIVE` with a steal reason | the host descheduled the two arms differently; re-run on a quiet host — that is the gate doing its job |

The full gate list is in [MAINTAINING.md](MAINTAINING.md).
