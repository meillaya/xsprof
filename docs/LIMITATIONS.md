# Limitations

What the lab cannot tell you. Back to the [documentation index](README.md).

## Measurement

- **The numbers are host-specific.** Recorded benchmarks name the host, kernel,
  and scheduler hashes; they are baselines, not universal claims. A different
  CPU, hypervisor, or background load can move p99 by tens of percent.
- **The decision aggregates by per-run median.** The optional p999 gate is
  median-of-runs, so it catches a sustained tail shift, not one pathological
  run. A single bad run stays visible in `max_us`, the retained outliers, and
  `attribution.json`, but it is deliberately not a verdict input.
- **One run per arm cannot establish a noise floor.** The result is
  `INCONCLUSIVE` regardless of the point estimate.
- **Host steal is filtered, not explained.** The guest records a per-run
  `/proc/stat` steal delta, and pairs whose arms differ by more than the
  scenario's policy are dropped. The lab cannot say which hypervisor event
  caused a gap. On a noisy host it may drop enough pairs that the only honest
  result is `INCONCLUSIVE`; that is the gate working.
- **Capture is evidence only.** Attribution labels the worst wakeups but never
  changes the decision.

## Scope

- **Linux x86_64 only**, with KVM and smolvm 1.38.x. The guest binaries are
  x86_64-linux-musl and the lab kernels are x86_64 builds.
- **No kernel-image bisection.** `xsprof bisect` searches a scheduler
  repository and keeps the kernel fixed. Bisecting a kernel patch series would
  rebuild libkrunfw per probe (about 12 minutes each) and needs a different
  artifact contract; it is not implemented.
- **Scheduler compatibility is a pinned matrix.** scx v1.0.20 is the newest
  release whose BPF sources match this kernel's sched_ext ABI; newer releases
  need kernel structures or kfuncs this lab kernel does not have.
- **The guest image is yours.** The repository ships no rootfs and no kernel or
  scheduler binaries; the sched_ext gates need a glibc image that can run the
  scheduler. Alpine's musl userspace cannot.

## Operations

- **CI needs a self-hosted KVM runner.** GitHub-hosted runners have no nested
  virtualization; the KVM workflow is opt-in and never runs on pull requests.
- **No viewer, daemon, or network surface.** Evidence is files; the only
  network use is smolvm pulling the configured image.
- **The host is read-only.** The lab cannot measure a change that requires
  host scheduler policy; that is a feature, not a gap.
- **No external user yet.** The pilot is the next step.
