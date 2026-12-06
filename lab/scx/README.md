# Lab scheduler

The sched_ext scheduler a scenario arm can run. `xsprof ab` stages the binary
into the arm's share, the guest starts it, and the run only proceeds if
`/sys/kernel/sched_ext/state` reaches `enabled` with `nr_rejected` at zero.

Nothing here runs a scheduler on the host. The scheduler loads inside the lab
microVM, so a buggy one cannot starve the machine you are working on.

## Why a custom build

A sched_ext scheduler is a BPF `struct_ops` program. The map must match the
target kernel's `sched_ext_ops` layout exactly, and it links kfuncs by name, so
a binary built for another kernel attaches nothing:

```
scx_bpfland ... Failed to load BPF program / Invalid argument (os error 22)
```

An off-the-shelf `scx-*` package is built for whatever kernel its distribution
ships. `build.sh` therefore:

1. dumps `vmlinux.h` from the **lab kernel's** `/sys/kernel/btf/vmlinux`
   equivalent (the `vmlinux` left in the kernel build tree);
2. installs that snapshot into `rust/scx_cargo/vmlinux.tar.zst` **and**
   `rust/scx_utils/vmlinux.tar.zst` — the first is what the BPF compiler reads,
   the second only feeds bindgen, and patching one silently builds against the
   wrong kernel;
3. applies the patches below;
4. builds with `cargo` and installs to `build/<name>`.

`build.sh` also clears libbpf-cargo's cached BPF object, which otherwise
reuses a scheduler compiled against a previous header snapshot.

## The pinned release

`SCX_COMMIT` in `build.sh` pins **v1.0.20**. Newer releases need sched_ext
features this lab kernel predates and do not build against its BTF:

| release | outcome against the lab kernel |
| --- | --- |
| v1.1.3+ | needs `scx_cmask` / cid structures the kernel BTF lacks |
| v1.1.0 – v1.1.5 | builds, then fails to load: needs newer kfuncs |
| **v1.0.20** | builds; all six load (see below) |

## What actually loads (v1.0.20, measured)

| scheduler | builds | reaches `enabled` |
| --- | --- | --- |
| `xsprof_fifo` (ours) | yes | **yes** |
| `scx_bpfland` | yes | **yes** |
| `scx_flash` | yes | **yes** |
| `scx_p2dq` | yes | **yes** |
| `scx_tickless` | yes | **yes** |
| `scx_lavd` | yes | **yes** |

All six load and run with `nr_rejected` at zero. An earlier measurement found
only two because the kernel hid its config and then lacked two per-CPU ksyms;
with both fixed, every pinned scheduler enables.

### The unnamed `EINVAL`: a missing kernel config

Four objects failed at load with `failed to load BPF skeleton: -EINVAL` without
naming a program, and a standalone `bpftool -d struct_ops register` stopped
right after relocations with no verifier dump. That is **not** map creation.
`bpftool struct_ops register` returns `-1` (exit 255) and prints nothing when
`bpf_object__prepare()` fails, and libbpf turns one specific condition into
`-EINVAL` there:

- every failing object declared a `CONFIG_*` `__kconfig` extern —
  `scx_flash` and `scx_tickless` declare `CONFIG_HZ`, `scx_p2dq` declares
  `CONFIG_NR_CPUS` and `CONFIG_X86_64`, `scx_lavd` adds `CONFIG_PREEMPT_RT`;
- libbpf sets `need_config` for any `CONFIG_*` extern, weak or strong, and
  `bpf_object__read_kconfig_file()` reads `/boot/config-$(uname -r)` and then
  `/proc/config.gz`;
- the lab kernel had neither, so libbpf logged `failed to open system Kconfig`,
  got `-ENOENT`, converted it to `-EINVAL`, and aborted before creating a map.

The two objects that always loaded (`xsprof_fifo`, `scx_bpfland`) declare no
`CONFIG_*` extern. That is the whole split.

BPF arena was not the cause. `bpftool feature probe kernel` reports `eBPF
map_type arena is available` on the sched-ext kernel, and `scx_flash` and
`scx_tickless` contain no arena map at all (their objects have no
`.addr_space` section). The arena correlation was real only because
`bpf_arena_spin_lock.h` declares `CONFIG_NR_CPUS` for the schedulers that use
it; the header was a passenger, not the cause.

The controlled check used the same object and the same guest, toggling only the
config file:

| `/boot/config-<release>` | `bpftool -d struct_ops register scx_flash.bpf.o` |
| --- | --- |
| absent | exit 255, log ends at `failed to open system Kconfig` |
| present | exit 0, `Registered sched_ext_ops flash_ops` |

The fix is a kernel build option, but not an arena one: the sched-ext variant
sets `CONFIG_IKCONFIG=y` and `CONFIG_IKCONFIG_PROC=y`, so the guest has
`/proc/config.gz`. Measured on the rebuilt kernel, `scx_flash`, `scx_p2dq` and
`scx_tickless` register and run end-to-end — `/sys/kernel/sched_ext/state`
reads `enabled` with `nr_rejected` at zero. `qa/sched_ext_smoke.sh` also passes
with `scx_flash` as the candidate arm: the two-arm run reaches a decision, both
`scx_flash` and the reference `xsprof_fifo` enable, and neither ejects a task.

Degrading the shared per-CPU symbol accessors (`scheds/include/scx/percpu.bpf.h`)
changed nothing because the object never reached the verifier; that experiment
was reverted and the accessor code is untouched.

### Why lavd needed two more kernel options

`scx_lavd` reads `cpufreq_cpu_data` and the per-CPU `__preempt_count`. Both are
per-CPU ksyms: libbpf resolves them from BTF, and the verifier looks their
address up in kallsyms. The sched-ext kernel therefore sets
`CONFIG_CPU_FREQ=y` (so `cpufreq_cpu_data` exists) and `CONFIG_KALLSYMS_ALL=y`
(so per-CPU data symbols are in kallsyms). Without `KALLSYMS_ALL` the object
loads past libbpf and then fails in the verifier with
`ldimm64 failed to find the address for kernel symbol '__preempt_count'`.

`scx_lavd` itself is stock: no scheduler patch is needed, and none is applied.
The two options are constants across the arms, and the VM has no cpufreq driver,
so `cpufreq_cpu_data` stays NULL and lavd's capacity heuristic falls back.

## The patch

One patch, and the reason is recorded as evidence of *why* the build is not
stock:

- `0001-llc-affinity-degrade.patch` — the kernel exports no per-CPU `sd_llc_id`
  through BTF, and libbpf fails the whole object with `ENOENT` when it cannot
  resolve that symbol. `same_llc()` therefore reports "not shared", dropping the
  LLC-affinity heuristic and keeping every other decision.

Nothing else is needed. v1.0.20 already defines `scx_bpf_error()` as a macro
over `scx_bpf_error_bstr()`, so this kernel's missing variadic kfunc costs
nothing — and shadowing that macro with a hand-written shim breaks the
sleepable `bpfland_init` program, which the kernel then rejects with `EACCES`.

The result is **bpfland minus its LLC heuristic**, not a stock build. Report it
that way; the measured differences are large enough that the heuristic does not
explain them, but the distinction matters.

## Build

```sh
lab/kernel/build.sh --variant sched-ext   # the kernel this scheduler targets
lab/scx/build.sh                          # build/scx_bpfland
```

Then run it as a candidate arm — both arms use the same kernel library and
differ only by `scheduler_artifact`:

```sh
xsprof ab fixtures/ab/sched-ext.scenario.json --out out/
```

The fixture's `vm.image` points at `lab/scx/build/rootfs`; substitute any image
whose userspace can run the scheduler binary (the scx binaries need glibc, not
Alpine).

`build/` is gitignored: no binaries or kernel trees are committed.
