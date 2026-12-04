# Changelog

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
