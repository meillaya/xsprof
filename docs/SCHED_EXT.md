# sched_ext arms

Run a BPF scheduler inside the guest VM, with the host untouched. Back to the
[documentation index](README.md).

A sched_ext scheduler is a `struct_ops` program: its map must match the target
kernel's `sched_ext_ops` layout and it links kfuncs by name, so a binary built
for another kernel attaches nothing. `lab/scx/build.sh` therefore compiles the
scheduler against the lab kernel's own BTF.

## What the arm does

1. The scheduler artifact is checked before any VM exists: a readable regular
   file under 64 MiB, with a path restricted to an inert shell character set.
2. It is hashed and staged into the arm's share.
3. The guest starts it, then waits for `/sys/kernel/sched_ext/state` to reach
   the settled `enabled` state. `enabling` is not accepted.
4. After the workload it requires the scheduler to still be `enabled` and
   `/sys/kernel/sched_ext/nr_rejected` to be zero. A scheduler that errors out,
   is ejected, or is disabled fails the run with exit 46.
5. The guest mounts debugfs before starting the scheduler; `scx_utils`-based
   schedulers need it.
6. `scheduler.json` per run records `state`, `enabled`, and `nr_rejected`; the
   artifact hash is in `guest.json`.

The host never loads a scheduler and issues no BPF syscall.

## The kernel variant

```sh
lab/kernel/build.sh --variant sched-ext
```

This is the candidate preemption config plus:

| option | why |
| --- | --- |
| `CONFIG_SCHED_CLASS_EXT` | the sched_ext class itself |
| `CONFIG_SCHEDSTATS` | exposes `sched/sched_stat_wait` for measured runqueue wait |
| `CONFIG_IKCONFIG`, `CONFIG_IKCONFIG_PROC` | libbpf refuses any object with a `CONFIG_*` `__kconfig` extern when it cannot read `/proc/config.gz`; most scx schedulers declare one |
| `CONFIG_CPU_FREQ` | `scx_lavd` reads `cpufreq_cpu_data` |
| `CONFIG_KALLSYMS_ALL` | the verifier resolves per-CPU ksyms (`cpufreq_cpu_data`, `__preempt_count`) through kallsyms |

The first three shipped in 2.2.0; `CPU_FREQ` and `KALLSYMS_ALL` arrived with
the `scx_lavd` enablement in 2.3.0. Without the config exposure the four schedulers
that declare a `CONFIG_*` extern failed before creating a map with an unnamed
`EINVAL`; see `lab/scx/README.md` for that investigation.

## The pinned scheduler build

```sh
lab/scx/build.sh                          # scx_bpfland
lab/scx/build.sh --variant scx_lavd
lab/scx/build.sh --variant xsprof_fifo    # in-repo reference scheduler
```

- Pinned to scx **v1.0.20**, the newest release whose BPF sources match this
  kernel's sched_ext ABI. Later releases need newer kernel structures or
  kfuncs and do not build against this BTF.
- `vmlinux.h` is dumped from the lab kernel's `vmlinux` and installed into both
  `rust/scx_cargo/vmlinux.tar.zst` and `rust/scx_utils/vmlinux.tar.zst`; the
  first is what the BPF compiler reads, the second feeds bindgen.
- One scheduler patch is applied: `patches/scx_bpfland/0001-llc-affinity-degrade.patch`
  disables bpfland's LLC-affinity heuristic because the kernel exports no
  per-CPU `sd_llc_id` through BTF. The result is **bpfland minus its LLC
  heuristic**, not a stock build; report it that way.
- `scx_lavd` needs no scheduler patch: its requirements are kernel options.
- The build resets its cached checkout first, so a previous variant's patch or
  an experiment cannot leak in.

## The six schedulers

Measured on the sched-ext kernel; every one reaches `enabled` with
`nr_rejected` at zero.

| scheduler | notes |
| --- | --- |
| `xsprof_fifo` | in-repo reference: one global FIFO DSQ, no third-party download |
| `scx_bpfland` | LLC-affinity patch applied |
| `scx_flash` | stock |
| `scx_p2dq` | stock |
| `scx_tickless` | stock |
| `scx_lavd` | stock; needs `CPU_FREQ` and `KALLSYMS_ALL` (above) |

## Scheduler vs scheduler

Both arms may name an artifact, so `scx_bpfland` vs `scx_lavd` is the same
scenario shape with two `scheduler_artifact` paths. Keep the kernel library
identical on both arms. A scheduler-vs-scheduler A/B measures the schedulers,
not a kernel configuration; see [ARCHITECTURE.md](ARCHITECTURE.md).

## Failure modes

| exit | meaning |
| --- | --- |
| 4 | refused: no sched_ext kernel, unreadable/oversized artifact, unsafe path |
| 46 | the scheduler did not reach or stay `enabled`, or it ejected a task |

Both are refusals, not decisions. Capture the scheduler log (`/tmp/scheduler.log`
inside the guest, surfaced on failure) and check the kernel/artifact pairing
first: the two must be built from the same checkout.

## Running one

```sh
XSPROF_SMOLVM=/path/to/smolvm \
./zig-out/bin/xsprof ab fixtures/ab/scx-lavd.scenario.json --out /tmp/scx-lavd
```

The sched-ext smoke gate is the lifecycle check:

```sh
XSPROF_SCX_IMAGE=/path/to/glibc-rootfs \
XSPROF_SCX_SCHEDULER=$PWD/lab/scx/build/scx_lavd \
./tools/zig build sched-ext-smoke
```

It also runs the reference `xsprof_fifo` so both directions are covered.
