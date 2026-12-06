# Changelog

## 2.3.0 — 2026-12-06

Productization: a sched_ext-first front page, a reusable KVM CI lane, a p999
tail gate, and the documentation tree.

### Added

- `decide.wakeup_p999_max_regression_pct`: an optional tail gate using the same
  threshold-and-noise rule as p99. It only escalates a verdict; when it is not
  set, decisions and evidence stay byte-identical.
- `qa/benchmark.sh` and `./tools/zig build benchmark`: run a committed
  scenario through the real two-arm lab and keep its evidence under the
  gitignored `lab/scx/build/bench/`.
- `fixtures/ab/scx-lavd.scenario.json`: the EEVDF-vs-`scx_lavd` benchmark
  scenario (both arms on the sched-ext kernel, `scx_lavd` as the candidate).
- `.github/workflows/kvm.yml` and `qa/kvm_ci.sh`: a reusable KVM gate for a
  self-hosted runner. It builds missing kernels and schedulers, caches them by
  exact recipe hash, and fails (rather than skips) when a runner prerequisite
  is missing. Once a runner is registered, `.github/workflows/kvm-push.yml`
  exercises it on every push to `main`; GitHub-hosted runners cannot run it,
  and untrusted pull requests never reach it.
- `qa/docs_links.sh` and `./tools/zig build docs-links`: relative-link checking
  for the documentation tree. `check-ci` now actually runs the documentation
  gate its description promised.
- `docs/`: the reference documentation tree — an intent index plus setup,
  scenarios, sched_ext, evidence, bisect, performance, CI, architecture,
  maintaining, and limitations pages.

### Changed

- The README leads with the sched_ext arm and the benchmark, moves the detail
  into `docs/`, and records the measured EEVDF results. Two stale claims were
  corrected: `lab/scx` applies **one** scheduler patch (the `scx_bpf_error`
  part is a macro, not a patch), and the Zig line count is about 11k, not 8k.
- Version 2.3.0.

### Verified

- `./tools/zig build check`, `check-ci`, and `test` pass; the docs link gate
  checks the tree.
- `qa/sched_ext_smoke.sh` with `scx_lavd` passes; `qa/bisect_demo.sh` finds the
  known regression; `qa/kvm_ci.sh` passes locally and on the registered
  self-hosted runner (sched-ext smoke and bisect demo both PASS, artifacts
  cached).
- EEVDF vs `scx_lavd` was attempted four times on this host (5, 5, 7, and 5
  runs with a looser pair policy). The host was IO-saturated and the steal
  gate left 0, 1, 1, and 1 clean pairs, so every attempt was `INCONCLUSIVE`.
  That is the gate working: no verdict was invented. The recorded
  EEVDF-vs-`scx_bpfland` result (FAIL, 66 µs → 766 µs median, missed 87 →
  3905) remains the concrete scheduler delta.

## 2.2.0 — 2026-12-06

The three-pillar release: a sched_ext arm that works from a clean checkout,
causal attribution, and host-noise filtering by default.

### Added

- `lab/kernel/build.sh --variant sched-ext`: the candidate config plus
  `CONFIG_SCHED_CLASS_EXT=y`, so an arm can load a BPF scheduler in the guest.
  `config-sched-ext.patch` also exposes `/proc/config.gz` (`IKCONFIG`) and the
  per-CPU ksyms the scx schedulers resolve (`CPU_FREQ`, `KALLSYMS_ALL`). The
  kernel build resets its disposable checkout before applying a variant's patch
  set, and now re-reads a changed config overlay instead of silently keeping
  the previous `.config`.
- `lab/scx/`: builds a scheduler for that kernel. Pinned to scx v1.0.20, with
  `vmlinux.h` generated from the lab kernel's BTF and installed into both
  `scx_cargo` and `scx_utils` tarballs, plus one patch: LLC-affinity
  degradation for the missing per-CPU `sd_llc_id`. Output stays in gitignored
  `build/`.
- Attribution now names the **preemptor**: the task that took the CPU from a
  sample classified `preempted` (`preemptor` in `ab-attribution/v1`).
- Measured runqueue wait: `capture.tracepoints` accepts
  `sched/sched_stat_wait` (4 slots now), the guest records it with `--wait`,
  and attribution reports `wait_ns`, promoting a dispatch to `runqueue_wait`
  when the kernel measured a wait longer than a dispatch could hide. Schedstats
  are off by default, so a scenario capturing it must declare a
  `kernel.sched_schedstats=1` mutation on both arms; and because this kernel's
  tracepoint carries no task name, a measurement is attributed only when
  exactly one retained sample's window contains it. Without the tracepoint, no
  wait is invented.
- `workload.profile: interactive_under_load` can now use a real fork/exit storm
  (`workload.fork_storm`) instead of spin load threads.
- `xsprof bisect`: binary-search a linear commit range for the change that
  regresses a scenario. Every probe builds a commit and runs a real two-arm A/B
  with that artifact as the candidate. PASS is good, FAIL is bad, and
  INCONCLUSIVE/REFUSE aborts instead of guessing. Writes `bisect.json` and
  `report.md`; probe evidence stays under `step-N/`.
- `qa/bisect_demo.sh` (`./tools/zig build bisect-demo`): builds a small
  scheduler history with one known regression, pins a reference build from the
  good commit as the baseline arm, and asserts bisect names that commit. It
  requires both verdicts to appear, so a search that never sees a PASS fails.
- `lab/scx/build.sh --variant xsprof_fifo`: the repository's own reference
  scheduler (one global FIFO DSQ), so a scheduler-vs-scheduler A/B needs no
  third-party download.
- The guest mounts debugfs for sched_ext arms; `scx_lavd` needs it.
- `CONFIG_SCHEDSTATS=y` in the sched-ext variant, so the guest exposes
  `sched/sched_stat_wait` for measured runqueue wait.

### Verified this round

- `qa/sched_ext_smoke.sh` proves the scheduler lifecycle for `scx_bpfland`,
  `scx_flash` and `scx_lavd`, each against the in-repo `xsprof_fifo` reference:
  the two-arm run reaches a decision, both schedulers reach `enabled`, and
  neither ejects a task.
- All six pinned schedulers load and run on the rebuilt sched-ext kernel:
  `xsprof_fifo`, `scx_bpfland`, `scx_flash`, `scx_p2dq`, `scx_tickless` and
  `scx_lavd`, all with `nr_rejected` at zero. The four that had failed with an
  unnamed `EINVAL` were not an arena or per-CPU-accessor problem: the guest
  kernel hid its config, and libbpf turns a missing `/proc/config.gz` into
  `-EINVAL` for any object that declares a `CONFIG_*` `__kconfig` extern.
  `scx_lavd` then needed `CPU_FREQ` and `KALLSYMS_ALL` for its per-CPU ksyms.
  Both lab build recipes now reset their cached checkouts, so the overlay and
  patch set are what get built.

### Changed

- **Host-steal gating is on by default** (`max_pair_delta_jiffies` 4,
  `min_clean_pairs` 2). A pair where neither arm measured steal is kept — no
  evidence of contamination — while a pair where only one arm measured it is
  dropped. `max_pair_delta_jiffies: 0` restores the previous behaviour.
  `fixtures/ab/smoke.scenario.json` pins that previous behaviour explicitly so
  the KVM gate stays comparable.
- `qa/sched_ext_smoke.sh` defaults to this repository's kernel and scheduler
  builds; only the guest image has to be supplied. It accepts PASS or FAIL —
  the gate verifies the scheduler lifecycle, not that the scheduler wins.
- `lab/scx/build.sh` resets its cached scx checkout before applying a
  scheduler's patches, so a previous variant's patch — or an experiment left in
  the tree — cannot leak into the build.
- `fixtures/ab/sched-ext.scenario.json` puts both arms on the sched-ext kernel
  library and points the candidate at a built scheduler: a scheduler A/B, not a
  kernel A/B.

## 2.1.0 — 2026-12-06

Scheduler-regression lab: contention profiles, worst-wakeup attribution,
host-steal gating, and a guest-only sched_ext arm.

### Added

- `xsprof/workload/v2`: the runner keeps the 256 worst wake-to-run latencies
  (deadline, thread slot, kernel tid, CPU, `late_us`) in a fixed ring with
  deterministic eviction, and records the guest `/proc/stat` steal delta over
  the measured window. `v1` documents are still accepted.
- Workload profiles: `interactive_under_load`, `wake_all` (all threads share one
  absolute epoch, via `--aligned-start`), and `cgroup_quota` (the runner joins a
  cgroup v2 `cpu.max` quota before `exec`). `periodic` is unchanged and default.
- Every measured thread is named `xsprof-w<slot>`; `sched_switch` events now
  carry the previous task's name in `detail`.
- `lab/attribution.json`: the retained outliers joined to the guest
  `sched_switch`/`sched_wakeup` capture by task name — not by pid, because
  tracepoints report pids in the initial namespace while a guest may see its
  own — and labelled `dispatched`, `runqueue_wait`, `preempted`, `migrated`, or
  `no_capture`, with coverage and loss reported. The match window spans each
  sample's deadline to its observed run instant. Evidence only; the decision is
  unchanged.
- `steal_policy`: per-pair steal deltas can exclude contaminated runs. If fewer
  than `min_clean_pairs` survive, the decision is INCONCLUSIVE. Unmeasured steal
  cannot be proven clean and is excluded.
- sched_ext arms: an arm may name a `scheduler_artifact`. It is hashed, staged
  into the arm's share, started inside the guest VM, and must reach `enabled`
  with zero ejected tasks before and after the workload. The guest agent gained
  `scheduler-state` to verify sysfs without any host BPF syscall.
- `lab/evidence.jsonl` rows carry `outlier_count` and `steal_delta_jiffies`;
  `lab/compare.json` gains a `steal` block and `guest.json` a
  `scheduler_artifact_sha256`.
- Fixtures `fixtures/ab/contention.scenario.json` and
  `fixtures/ab/sched-ext.scenario.json`; every fixture round-trips through the
  canonical writer and validates against the schema.
- Scheduler artifact paths are restricted to an inert-in-shell charset so the
  guest marker line cannot break out of its quoting.
- The scheduler artifact is preflighted before any VM exists (readable regular
  file, bounded size) and refuses with a precise reason.
- `sched_ext` state parsing moved to `src/core/sched_ext_state.zig` with host
  tests: only the settled `enabled` state counts, a transient `enabling` does
  not, and an unreadable rejection counter is never assumed zero.
- The guest script creates the tracefs mountpoint, so capture works on images
  that do not ship `/sys/kernel/tracing`.

### Verified on KVM

- The sched_ext arm is exercised end to end against a kernel built with
  `CONFIG_SCHED_CLASS_EXT=y`: a minimal FIFO scheduler built from that kernel's
  own BTF enables, keeps `nr_rejected` at zero across the workload, is stopped
  and unregisters cleanly, and the run decides PASS with `scheduler.json`
  recording `{"enabled":true,"nr_rejected":0,"state":"enabled"}`.
- The same arm refuses (exit 4, no `compare.json`) against a kernel without
  sched_ext, and against a scheduler that cannot load or that the kernel ejects.
- `qa/sched_ext_smoke.sh` + `./tools/zig build sched-ext-smoke` package this as
  a repeatable host gate that skips when its (unshipped) artifacts are absent.

### A real sched_ext scheduler

- `scx_bpfland` v1.0.20 was built for the lab kernel (its vmlinux.h, an
  `scx_bpf_error` shim, LLC affinity degraded) and run as a candidate arm. It
  enables, keeps `nr_rejected` at zero, and unregisters cleanly.
- EEVDF vs `scx_bpfland`, 3 interleaved runs, 2 deadline threads at 1 ms under
  4 load threads: median wake-to-run 66 us -> 766 us, missed deadlines
  87 -> 3905, p99 1408 us -> 1761 us, decision FAIL. A scheduler that suits
  interactive latency loses badly on millisecond deadlines, which is exactly
  what the lab is for.
- `qa/sched_ext_smoke.sh` accepts PASS *or* FAIL: it verifies the scheduler
  lifecycle and that a decision was reached, not that the scheduler wins.

### Verified this round

- `qa/sched_ext_smoke.sh` now proves **two** schedulers: `scx_bpfland` and the
  in-repo `xsprof_fifo`, each reaching `enabled` with zero ejections.
- Scheduler compatibility is measured, not assumed. At the pinned scx v1.0.20,
  `xsprof_fifo` and `scx_bpfland` load; `scx_lavd`, `scx_flash`, `scx_p2dq` and
  `scx_tickless` build but fail with a skeleton-level `EINVAL` that names no
  program. Degrading the shared per-CPU symbol accessors was tried and did not
  change the outcome, so it was reverted rather than shipped.
- `scx_lavd`, `scx_flash`, `scx_p2dq` and `scx_tickless` build via
  `lab/scx/build.sh` and are documented as not loading here.

### Changed

- `qa/lab_smoke.sh` asserts the v2 workload schema, bounded and deadline-ordered
  outliers, the steal block, and `compare.json`'s `steal` block.

## 2.0.0 — 2026-12-04

Product pivot: `main` is now a reproducible two-arm A/B lab for Linux
scheduling changes. `xsprof ab SCENARIO --out DIR` boots a baseline and a
candidate microVM, interleaves N runs, and decides against a measured noise
floor. The 1.0 profiler/viewer line is archived on `archive/xsprof-1.0`.

### Added

- Two-arm A/B: each arm boots its own libkrunfw kernel library from its own
  assembled `SMOLVM_LIB_DIR` and its own state directory; runs alternate arm
  order so drift affects both.
- `xsprof-workload`, a static x86_64-linux-musl periodic workload: per-CPU
  pinned threads, absolute `CLOCK_MONOTONIC` deadlines, wake-to-run
  p50/p99/p999/max, missed deadlines, optional spin load, no allocation in the
  measured loop.
- Decision layer: per-arm medians, baseline p99 run-to-run noise floor, and
  PASS / FAIL / INCONCLUSIVE, with REFUSE for missing or inconsistent evidence.
- Canonical evidence: per-run `workload.json` and `guest.json` (kernel, input
  hashes, mutation ledger), optional `window.ndjson`, `lab/evidence.jsonl`,
  `lab/compare.json`, and `report.md`.
- `xsprof/ab-scenario/v1` schema with bounds and unknown-field refusal;
  committed fixture at `fixtures/ab/smoke.scenario.json`.
- `qa/version_sync.sh`: manifest, runtime, changelog, and README versions must
  agree; wired into `build check`.

### Removed

- The viewer and host-profiler surface: `src/app/`, `src/platform/`,
  `lib/xsui/`, `src/tui/`, `design/`, host record/daemon/incident verbs, the
  branch-based lab, and their tests, screenshots, and packaging. Archived on
  `archive/xsprof-1.0`; Debian packages, AppImages, and the display/media CI
  jobs do not ship from `main`.

### Verification

- `./tools/zig build check`, `check-ci`, and `test` pass without KVM.
- `./tools/zig build lab-smoke` runs the real A/B gate on a KVM host and is
  not part of CI.

## 1.0.0 — 2026-12-04

Stability release for the lab pivot: the pinned lab kernel now ships BTF, the
eBPF lane proves CO-RE field access, and host-side evidence collection treats
the guest-writable share as untrusted input. Record mode is unchanged and
read-only; the viewer stays frozen and lab windows replay through it.

### Added

- BTF in the lab kernel: `CONFIG_DEBUG_INFO_BTF` on the same libkrunfw 5.5.0 /
  Linux 6.18.60 pin. A Makefile patch strips DWARF before the bundle; `.BTF`
  survives and the guest exposes `/sys/kernel/btf/vmlinux`. The btf-core fixture
  attaches a CO-RE kprobe (`struct task_struct` field access through `arg0`).
- Guest-share boundary: the host refuses symlinks and non-regular files,
  requires the opened inode and size to match the `lstat`, and copies with an
  exclusive bounded stream (1 GiB window; 1 MiB/256 KiB BPF).
- Lab windows replay through the existing viewer; no new route until
  `ui-spec/v2`.

### Changed

- The lab kernel asset is rebuilt: 31,786,688 bytes (+24.7%; `.BTF` plus
  bin2cbundle alignment padding), new sha256, recipe updated.
- LSM attach is not part of 1.0: bpftrace has no LSM probe type, so it needs a
  libbpf/bpftool lane. The kernel keeps `CONFIG_BPF_LSM` and `bpf` in
  `CONFIG_LSM` for that lane.
- The tracked-tree budget is 13 MiB: the 12 MiB post-diet target plus the lab
  subsystem, still with no evidence, media, or vendor trees.
- Lab docs now match the code: markers instead of a result file, the ledger as
  the mutation record (no guest flag in the closed event schema), and the
  guest-file residual races in the threat model.

### Verification

- `qa/lab_smoke.sh` on the CachyOS host: mutation, eBPF, BTF/CO-RE, and A/B
  cases pass; the BTF kprobe map contains real comm names.
- `qa/unkernel_replay.sh`: aarch64 CLI and canonical `why`/`metrics` in
  Debian 13 aarch64 under unkernel.
- `./tools/zig build check` and `test`; `version_sync`, `docs_links`, and
  `repo_size` pass.

## 0.8.0 — 2026-12-04

VM lab mode: a disposable Linux guest where declared mutations and eBPF are
legal, with the same canonical evidence as record mode. Record mode is
unchanged and still read-only, and the optional viewer is untouched.

### Added

- `xsprof lab run`: boots the pinned lab kernel under smolvm, applies
  allowlisted `kernel.sched_*` and `vm.*` sysctls inside the guest, records a
  bounded sched window, restores and verifies the values, and writes the
  incident bundle plus `lab/scenario.json`, `lab/guest.json`, and
  `lab/mutations.jsonl`.
- `xsprof lab ab`: a branchable source records an unmutated baseline, smolvm
  branches it into a CoW child, the child applies the scenario's mutations and
  records the branch window; evidence adds `lab/branches.jsonl`, the branch
  ledger, and a standard `xsprof/compare/v1` report.
- Guest eBPF lane: a scenario declares up to eight bpftrace programs; the guest
  installs bpftrace, attaches them beside the recorder, and files
  `lab/bpf.jsonl` plus per-program `.bt`/`.txt`/`.err` evidence with hashes,
  attach outcome, and exit status.
- `xsprof/lab-scenario/v1` schema and fixtures, plus the pinned lab kernel
  recipe in `lab/kernel/`: libkrunfw 5.5.0 on Linux 6.18.60 with ftrace,
  tracefs, kprobes, and BPF events.
- Lab mode quickstart in `docs/guides/lab.md`.
- A lab threat model in `docs/safety/lab-threat-model.md`.
- A portable no-KVM replay lane that runs an aarch64 `xsprof` in Debian under
  unkernel and checks the canonical `why` report.

### Changed

- The hard rules now scope read-only to the host: lab mutations are guest-only
  and recorded, BPF is guest-only, the lab never uses podman or docker, and the
  lab kernel is pinned. A stock kernel boot is refused, never accepted as lab
  evidence.
- Every missing piece is an explicit refusal with a reason: no `/dev/kvm`, no
  smolvm 1.38.x, no lab kernel library, no guest agent, a guest without
  tracefs, a rejected branch, an unapplied or unrestored mutation, or a failed
  bpftrace attach.

### Verification

- Lab smoke on the CachyOS host: 503,831 events for the mutation lane; 526,190
  events with a `sched_switch` tracepoint and a `try_to_wake_up` kprobe
  attached; 505,879 baseline and 505,153 branch events for A/B, with the
  mutation applied and restored in the child only.
- `./tools/zig build check` and `test` pass; both lab fixtures validate against
  the schema; `qa/lab_smoke.sh` passes all three cases.

## 0.7.0 — 2026-11-13

Adoption-oriented release: causal latency attribution, a noise-aware CI
regression gate, a durable write-scoped VM verification lab, and opt-in
experimental stack sampling with perf-script interop. The capture path stays
read-only; there is no new runtime dependency, no network surface, and the
optional viewer is unchanged.

### Added

- **Causal latency attribution.** `why` (text and JSON), `metrics`, incident
  summaries and the offline `report.html` now break off-CPU time down by the
  decoded `sched_switch` `prev_state` cause (interruptible, uninterruptible,
  stopped/traced, idle, zombie, unknown), count preemptions and their p95 cost,
  and expose bounded wakeup chains (depth <= 8, cycle-cut, roots counted)
  alongside the existing per-task wait p50/p95/p99/max. Additive optional fields
  in `metrics.v1`, `why.v1` and `incident-summary.v1` keep old documents valid;
  a synthetic fixture plus byte-stable golden lock the wire bytes;
  `qa/latency_smoke.sh` gates analysis (fast) and live VM modes.
- **Noise-aware regression gate.** `compare` accepts up to eight captures per
  side, pools bounded per-comm histograms, and fails only when a delta exceeds
  both the configured threshold and the observed run-to-run noise floor.
  `--fail-on` covers `wait.p50|p95|p99|max`, `offcpu.p95`, `preemptions`,
  `migrations` and `loss`; missing/trimmed data stays unknown. Additive
  `compare.v1` fields, `qa/compare_ci_smoke.sh`, and a composite
  `.github/actions/xsprof-compare` action.
- **Durable write-scoped VM verification lab.** `tools/vm_lab.sh` provisions a
  disposable KVM podman machine from a rootless podman client, stages the
  committed HEAD, runs probe/live/service/retention/latency/stacks/studies
  lanes with fail-closed PASS criteria (exit 0 + gate marker + postconditions),
  and writes canonical `xsprof/vm-evidence/v1` manifests plus per-gate logs
  under `dist/vm/evidence/<run-id>/`. All mutable host state is pinned under
  `.vm/` (scoped `HOME`/`XDG_*`/`TMPDIR`); the harness refuses root and host
  `sudo`, never retries gates, and records `REFUSE` instead of fabricating a
  pass. `tools/vm_evidence.sh` bundles/verifies/prunes evidence for release
  attachment; `--backend podman-container` provides an unprivileged lane on
  hosts without `/dev/kvm`. `qa/vm_acceptance.sh` remains a thin wrapper.
- **Experimental stack sampling (opt-in).** `record --sample cpu --stacks fp
  --pid PID` samples software CPU-clock stacks (frame-pointer userspace plus
  kernel-unwinder frames only); `export --format folded|perf-script` produces
  flamegraph/perf-compatible output; `import --perf-script` strictly converts
  the documented `perf script` subset of `sched:sched_switch` /
  `sched:sched_wakeup` lines into canonical events. New `stack_sample` kind and
  optional bounded `stack` array are additive in `event.v1`; compact `.xsraw`
  v1 is unchanged and refuses non-empty stack payloads (no codec v2). DWARF,
  JIT symbolization and system-wide sampling are explicitly out of scope;
  symbolization is analysis-time only and stores no process paths.
- **Adoption docs/evidence.** `docs/guides/latency-forensics.md` (incident
  walkthrough, trade-offs vs perf sched/bpftrace/strace, limitations),
  `qa/studies/` deterministic latency-scenario harness, `qa/import_smoke.sh`,
  and `qa/stack_smoke.sh` (analysis and live VM modes).

### Changed

- CLI: hidden automation verbs `export` and `import` added; `record` help
  documents the sampling lane; `compare` usage documents repeatable captures,
  `--min-runs`, and output formats. `packaging/cli-manifest.json` regenerated.
- `docs/maintaining.md` release checklist now runs the durable VM lab
  (`tools/vm_lab.sh gates --all --bundle`) and attaches its evidence bundle;
  gate tiers/docs point at the lab instead of the old `docs/evidence` path.

### Fixed

- Compact recorder: the append-only event-kind table covers the new
  `stack_sample` kind and explicitly refuses events with a non-empty `stack`
  payload (fail-closed) instead of silently dropping frames.

### Verification

- `./tools/zig build check` and the CI-tier gates pass on this host, including
  the new latency/compare/stack/import smokes and the v0.6.1 CPU-portability
  protection for packaged artifacts.
- A full-lane KVM run (`sh tools/vm_lab.sh gates --all --bundle`) exercises
  probe/live/service/retention/latency/stacks/studies in a disposable Fedora
  CoreOS VM; its canonical evidence manifest, per-gate logs and
  `xsprof-0.7.0-vm-evidence-*.tar.gz` bundle are attached to the release, never
  committed. The `--audit-writes` lane independently checks that no tool-owned
  state escaped this repository.

## 0.6.1 — 2026-11-12

Fix-forward release for the published v0.6.0 AppImage. Releases are tag-first,
so `v0.6.0` and its notes stay as published; the broken artifact is superseded
by this release.

### Fixed

- The published `Xsprof-0.6.0-x86_64.AppImage` trapped with `SIGILL` (exit 132)
  on x86_64 hosts without the CI runner's AVX-512 feature set. `gdb` showed
  `vmovups %zmm0` in `start.main`: `tools/package_appimage.sh` compiled the
  host-native binary with the runner's CPU features. All packaging scripts now
  pin `-Dcpu=baseline` (`tools/package.sh` already did;
  `tools/package_appimage.sh` and `tools/package_deb.sh` are fixed), so artifacts
  use the target's baseline CPU feature set instead of the build host's. The
  v0.6.0 tarball and Debian package were already baseline-built and are
  unaffected; the v0.6.0 AppImage is superseded by this release.
- Added a fail-closed ISA-portability gate: `qa/cpu_portability.sh --binary
  FILE` disassembles each packaged binary and rejects VEX/EVEX-encoded x86_64
  instructions (and SVE/SVE2 on aarch64). `qa/appimage_smoke.sh` and
  `qa/package_layout.sh` run it on every artifact, and the release lane runs
  those gates with `XSPROF_REQUIRE_TOOLS=1`, so a missing `readelf`/`objdump`
  fails the lane instead of silently skipping the check.

## 0.6.0 — 2026-11-10

Brownfield repositioning to a trust-first Linux scheduler flight recorder with
an optional, frozen native viewer. This release was tagged `v0.6.0` and
published on 2026-11-10; its AppImage artifact is superseded by 0.6.1.

### Changed

- The product surface is the recorder and its evidence tooling. The lab lane,
  legacy 5-screen UI, view-only live fallback, microVM verification lane,
  devenv, Homebrew/notarization tooling, and macOS release artifacts are
  removed. macOS remains a Nix-built viewer only.
- Tracked tree dieted from ~59.9 MB to ~11 MB: no vendored stdlib corpus,
  committed evidence/media/prototype screenshots, or oversized captures. Real
  captures are deterministic prefixes; the full capture is a release asset.
- LIVE view no longer round-trips through canonical NDJSON: compact segments
  decode directly into bounded event batches (no per-event serialize/parse).
- Retention is planned purely and applied; delete failures emit one
  `retention_loss` marker and retry. Startup reconciles `segments/` with the
  manifest (orphan adoption) and fsyncs the state directory. `verify`
  cross-checks footer counts (`footer_mismatch` => REFUSE).
- Capability probes report real per-collector coverage: READY only when every
  declared collector is up, otherwise DEGRADED with exact reasons. Capture
  summary carries optional `rings`/`reason`.
- One loss registry (10 kinds) replaces substring accounting; metrics, session,
  index, and incident counts include every kind (`loss_by_kind` additive wire).
- Manifest/CLI: one command registry drives dispatch/help/completions and a
  committed `packaging/cli-manifest.json`; exit codes are an enum; state dirs
  are resolved from an injected environment and honor `XSPROF_STATE_DIR` for
  every verb.
- Wire: canonical JSON schemas stay the source of truth; a bounded validator
  and 21k-document conformance registry run in `check`; `xsprof validate`
  validates one document or an NDJSON stream. Five schemas gained optional
  fields; no required-field or byte-stability changes.
- Viewer: accessibility is registered while painting and serialized by one
  bounded tree/writer across snapshot, Linux JSON and the macOS bridge; idle
  windows block on events instead of polling; the 16 MiB glyph atlas is lazy;
  screenshots re-render byte-identically in the gate; GL/CPU parity runs under
  Xvfb fail-closed.
- Gates are tiered: fast `check` (no display/Python/root), strict `check-ci`
  (no silent SKIPs), `check-media` (screenshot re-render), `check-vm` (root
  live/service/retention). CI covers Linux x86_64/aarch64 and macOS; the
  release workflow is tag-first and attaches its check-ci log + provenance.
- A headless quickstart smoke (why, metrics, validate, offscreen snapshot,
  incident bundle, doctor) runs in the fast gate. Strict `check-ci` executes
  the Xvfb CPU-vs-GL parity for `home`/`overview` and treats a SKIP as a
  failure; the measured software-GLX delta is documented in the GPU map.

### Fixed

- Live store could grow `pending` without bound after a full/corrupt feed and
  keep a stale LIVE state; ingest now latches one DEGRADED reason, emits one
  loss marker, and stops the source.
- `fixtures/ui/healthy.ndjson` rows missing canonical `"c"` were corrected;
  schemas/`$id`s are canonical and schema-conformance is enforced.
- `metrics` accepts its documented `--json` flag.
- Retention delete failures no longer silently stop trimming; crash orphans
  are adopted instead of becoming invisible; state-dir rename is fsynced.
- The GL renderer adapter vtable no longer points at a stack temporary; the
  Xvfb parity readback that exposed the fault now runs and passes.

## 0.5.1 — 2026-11-10

### Added

- A disposable microvm.nix verification lane: `nix run .#xsprof-microvm-tcg`
  (or `sh qa/microvm_verify.sh`) boots a throwaway NixOS guest that smoke-checks
  the Nix-packaged binary — version/help, canonical-JSON
  doctor/capabilities/preflight, byte-identical CPU snapshots, the
  accessibility tree, and `xsprof lab` — and prints strict PASS/FAIL markers.
  The harness builds the KVM or TCG variant, captures the serial console, and
  writes canonical evidence under `docs/evidence/microvm/`. Root
  perf/live/service/retention gates remain in `qa/vm_acceptance.sh`. The
  committed TCG run passed all 10 checks in 50 s on a container host with no
  `/dev/kvm` (qemu fell back to TCG). The microVM lane and that guide were
  later removed from the repository.
- A deterministic light/dark native screenshot set
  (`design/screenshots/native/{dark,light}/`, 1280x720, canonical provenance)
  plus `tools/screenshots.sh`, whose `--check` verifies committed bytes,
  sha256, dimensions, and the provenance schema without a renderer.
- A manual `microvm` GitHub Actions workflow (`workflow_dispatch`) that
  reproduces the disposable microVM verification on a hosted Linux runner and
  uploads its evidence, plus `qa/script_syntax.sh` (offline shell-syntax gate)
  wired into `zig build check` and a CI step that runs the gate together with
  `tools/screenshots.sh --check`.

### Changed

- README rewritten around the Ambxst-style layout: branded logo header,
  light/dark screenshots, installation and deployment-option explainers,
  NixOS configuration, extensions/theming, safety, verification lanes, known
  limits, and credits.
- New logo system (`assets/logo.svg`, `assets/logo-light.svg`,
  `assets/logo-mark.svg`) and refreshed AppImage/deb/desktop icon
  (`packaging/linux/xsprof.svg`): a sampled X built from two crossing scheduler
  trace lanes.
- The Overview light/dark stills now render the committed real VM capture
  instead of the healthy replay, and the topbar ellipsizes long session
  identities deterministically instead of overlapping the REPLAY/LOSS/safety
  chips.

### Fixed

- Live tail stop no longer stalls when the bounded feed fills up. The feed now
  trims to half capacity in one step; trimming only the exact overflow copied
  the whole store for every appended event once full (a catch-up/stop stall).
  See [docs/history/audits/live-feed-stall.md](docs/history/audits/live-feed-stall.md).
- Recorder probe SKIP/REFUSE is no longer displayed as FAILED; the reason is
  shown with the capture permission requirement and the Recorder screen keeps
  in-app export/verify actions instead of shell snippets.
- Capture permission guidance added in docs/guides/capture-permissions.md
  (setcap, privileged daemon + follow-recorder, systemd service).
- Clock-dependent recorder tests no longer panic or fail on freshly booted CI
  runners: the torn-tail test uses a deterministic monotonic base instead of
  subtracting 120 s from the host monotonic clock (u64 underflow), and the
  window/markers bounds tests timestamp events away from the wall-derived
  cutoff so scheduling jitter cannot filter them.
- The topbar truncates long session identity strings with a measured,
  codepoint-safe trailing ellipsis and keeps the right-aligned status chips
  readable at 1280 px.
- The TCG microVM guest uses the q35 machine because the microvm machine type
  wedges this kernel in early KASLR under qemu TCG; the KVM variant keeps the
  lighter microvm machine.
- The release workflow's pinned appimagetool URL now uses the real release
  asset names (`appimagetool-<arch>.AppImage`, no version in the filename);
  the previous URL 404'd on the first dispatch. Duplicate
  `dist/*.AppImage.sha256` globs were also removed from the publish step, which
  otherwise hit `HTTP 422: ReleaseAsset.name already exists`. The v0.5.1
  unsigned prerelease now publishes and its `SHA256SUMS` verifies.
- The microVM harness infers KVM vs TCG from qemu's explicit fallback line and
  the host `/dev/kvm` writability instead of the guest `kvm-clock` line, which
  the guest console loglevel can filter (a GitHub runner with usable `/dev/kvm`
  was previously mislabeled as TCG).

## 0.5.0 — 2026-11-06

### Removed

- The shipped browser surface: `xsprof serve`, the loopback HTTP/SSE bridge,
  `/api/*`, wasm32/WebGL2, `web/` assets, the web CLI/help/completions
  entries, `ui-session` schema, Playwright evidence scripts, and browser
  packaging installs.
- The standalone xsui package's WebGL2/wasm backend; CPU, Metal, and GL remain.
- `xsprof demo`'s browser fallback; it now opens the bundled capture in the
  native console and fails with a native-only reason when headless.
- `xsprof serve` fails closed as a removed 0.5.0 verb.

### Added

- A tested AppImage artifact (native binary, desktop/icon, fixtures, AppRun; no
  bundled X11/GL drivers; `--appimage-extract-and-run` smoke).
- Native offscreen showcase media covering Home/onboarding, live-capture
  replay, recorder, audit, replay, settings, picker, and accessibility, with
  canonical provenance and no real-window capture.
- KVM podman VM evidence for live/service/retention gates under
  `docs/evidence/v0.5.0-vm/`.

### Changed

- The design prototype is frozen non-runtime design input; native snapshots and
  native media replace browser screenshots/videos.
- Version 0.5.0 across manifest, runtime, tests, release workflow, and docs.

## 0.4.0 — 2026-11-06

### Added

- UI-first product console: Home, Recorder, Audit, and Settings routes plus
  first-run onboarding, GPU picker/text entry, settings/recents/audit
  persistence, and action/effect dispatch on native and web surfaces.
- Native live capture: Linux in-process compact recorder (cooperative stop,
  no signal-handler theft), recorder tail for live view, macOS/any-OS
  follow-recorder, bounded feed/index, 4 Hz model rebuild, stable selection
  remap, explicit sample/feed loss, and fail-closed READY/SKIP/REFUSE states.
- Native window resize and pointer work on macOS (AppKit/Metal) and Linux
  (X11/GLX), including size hints, ConfigureNotify, motion/drag/release,
  dirty ticking, and hidden resize smokes.
- Platform-neutral `xsprof/a11y-tree/v1` accessibility tree from the same
  draw/hit pass; web DOM/ARIA mirror and macOS NSAccessibility proxies. Linux
  emits canonical tree JSON and reports AT-SPI2 as DEGRADED with a reason.
- Compact raw segments (`.xsraw`, `xsprof/raw-segment/v1`): 64-byte header,
  CRC-32C 32 KiB blocks, footer clean-close proof, varint/zigzag records,
  block-local string tables, privacy-at-rest, streaming reader, bounded window
  loader, `verify`, and legacy NDJSON compatibility. The 2 GiB budget now
  covers the ten-minute age cap instead of about 94 seconds of canonical JSON.
- Bounded recorder-window sampling and `capture --markers-only`/
  `--max-events`/`--max-window-bytes`; `incident` refuses oversized windows
  rather than silently truncating.
- Simplified CLI: bare `xsprof` opens the console only on an interactive
  graphical TTY; visible help/completions are ui/record/top/why/incident/
  doctor; every automation verb remains a hidden working alias; `help --all`
  and `completions <shell> --all` list everything.
- Nix flake for Linux x86_64/aarch64 and macOS arm64/x86_64, hash-pinned Zig
  0.17.0, Linux runtime wrapper, Darwin SDK/sign hook, opt-in NixOS recorder
  module, checks, and devShell.
- Fail-closed macOS release tooling: notarization result capture, canonical
  `xsprof/macos-notarization/v1` attestation verifier, artifact/Gatekeeper/
  staple/arch checks, attestation-gated Homebrew cask, unsigned preview names,
  and local tap dry-run tests.
- Linux packaging polish: desktop entry/icon, sysusers, completions,
  reproducible tarball, hardened .deb fields/arch, layout and checksum gates.

### Changed

- Recorder raw segments are compact by default; `capture`, `incident`,
  `why`, and the UI still emit canonical `xsprof/event/v1` NDJSON.
- The design contract is v2 with eight routes and new overlays; the pinned
  prototype remains the visual source for the five analysis screens and the
  new routes are documented as the console extension.
- Settings are canonical `xsprof/ui-settings/v1`; audit is
  `xsprof/ui-audit/v1`; the accessibility tree is `xsprof/a11y-tree/v1`.
- The macOS file open panel is gone; native pickers are GPU-drawn.
- Version 0.4.0 across the package manifest, runtime, CLI parity, release
  workflow, and docs.
- Nix uses a second locked nixpkgs input for Intel macOS because current
  nixos-unstable dropped x86_64-darwin.

### Fixed

- The UI can no longer leak frame-arena labels into accessibility bridges.
- Event/slice row ids are no longer capped by the legacy 1000-1999 data range.
- Recorder restart after a stop queues the new capture effect instead of
  dropping the decision.
- Compact tails, corrupt/truncated blocks, rotation gaps, and retention drops
  are explicit markers/messages rather than corrupt rows or silent loss.
- Packaged `demo`/`doctor` locate web assets and fixtures through
  `XSPROF_WEB_DIR`/`XSPROF_FIXTURES_DIR` and standard share paths.
- Stale "native live hook not attached" and fixed-size-window documentation.

### Known limits

- Real Developer ID notarization, Gatekeeper acceptance, and public tap
  publication require external Apple/tap credentials; only fail-closed tooling
  and local dry-runs are in the repository.
- Linux AT-SPI2 screen-reader bridging is not built; tree JSON, keyboard focus,
  and a visible DEGRADED state are provided. macOS VoiceOver needs a human-run
  audit.
- 1x native rendering; Retina 2x crispness, X11 IME/paste parity, and web
  recorder control remain follow-ups.
- The root-only live/service/retention gates must be run in a disposable Linux
  VM with readable tracefs/CAP_PERFMON.

## 0.3.0 — 2026-11-06

### Added

- `xsprof top`: live, read-only ranked scheduler view with `--json`/`--once`.
- `xsprof why`: streaming root-cause report with wakeup-chain attribution.
- `xsprof report` alias, `completions bash|zsh|fish`, command help, quickstart.
- Wakeup-pair metrics, `out_of_order`, and split minor/major page faults.
- Incremental live web updates (`web_ui_append_journal`) that preserve the view.
- QA gates: unsafe-verb matrix, no-host-mutation scan, privacy scan, web UI
  smoke, version sync, and a root VM `live-smoke`.
- MIT LICENSE, CHANGELOG, SECURITY, quickstart/top-why guides, event semantics
  and audit documents.

### Changed

- Capture batches are timestamp-sorted; replay reports old skew.
- `record` streams to a timestamped file by default (`--output -` for stdout).
- `capture` streams and refuses overwrite unless `--force`.
- `incident` defaults to `./xsprof-incident-<timestamp>`; `--force` available.
- History sidecars use a 60 s interval and 24 h retention by default.
- `serve` prints the token in the URL fragment, validates the journal before
  binding, adds CSP/referrer/frame headers, and fails closed for `--live`
  without perf.
- `doctor` is human-readable by default; `--json` remains.
- Plain `zig build` installs web assets; `demo` works from a clean build.
- Release CI runs the full gate before publishing and uploads checksums.

### Fixed

- Duplicate loss markers.
- Whole-window buffering in one-shot record/capture.
- Uncleaned SIGTERM shutdown.
- Unbounded sidecars and silent sidecar failures.
- Manifest/sidecar path/schema/mutation validation.
- Live-dir partial-line and rotation-tail loss.
- Missing wasm wheel/pointer-leave exports.
- Event pid/comm display mismatch, CPU-ID overflow, and dead CPU busy code.
- Chrome Trace detail redaction and UI detail redaction.
