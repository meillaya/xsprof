# CI

Run the KVM gates from CI without a workstation reboot. Back to the
[documentation index](README.md).

## Why self-hosted

The lab boots microVMs, so it needs `/dev/kvm`. GitHub-hosted runners are
themselves virtual machines without nested virtualization; there is no KVM
device to hand out. The CI lane is therefore a **self-hosted KVM runner**,
opted in explicitly. Nothing in the default CI depends on it, and a repository
without such a runner never queues a KVM job.

## The workflow

`.github/workflows/kvm.yml` is the reusable gate. It runs on a runner labelled
`[self-hosted, linux, x64, kvm]` and is triggered by `workflow_dispatch`,
`workflow_call`, and — through `.github/workflows/kvm-push.yml` — every push to
`main`. Keeping the push trigger in a caller leaves the gate's inputs always
defined. It never runs on `pull_request`: an untrusted PR must not reach a
runner that can boot VMs.

Inputs:

| input | default | meaning |
| --- | --- | --- |
| `full` | `false` | also build the baseline/candidate kernels and run `lab-smoke` |
| `scheduler` | `lab/scx/build/scx_bpfland` | scheduler artifact to run |
| `image` | empty | glibc image/rootfs; falls back to the `XSPROF_SCX_IMAGE` repository variable |
| `smolvm` | empty | smolvm path; falls back to `XSPROF_SMOLVM` or `PATH` |
| `runner_labels` | `["self-hosted", "linux", "x64", "kvm"]` | JSON array for `runs-on` |

The steps are: checkout, restore caches, bootstrap Zig 0.17.0, build the CLI and
guest binaries, then `sh qa/kvm_ci.sh`. The script fails (exit 2) on a missing
KVM device, smolvm, or image instead of skipping; the individual host gates
skip so a workstation without KVM is not broken.

Manual dispatch:

```sh
gh workflow run kvm -f scheduler=lab/scx/build/scx_lavd -f full=false
```

Call it from another workflow in this repository:

```yaml
jobs:
  kvm:
    uses: ./.github/workflows/kvm.yml
    with:
      scheduler: lab/scx/build/scx_lavd
```

## Registering the runner

On the KVM host, register the runner once with the `kvm` label, then start it:

```sh
# registration token (repo admin)
gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token --jq .token

# actions/runner linux-x64 release
./config.sh --url https://github.com/<owner>/<repo> --token "$TOKEN" \
  --name xsprof-kvm --labels kvm --work _work --unattended --replace
./run.sh
```

Set the two repository variables the gate reads:

```sh
gh variable set XSPROF_SMOLVM --body /path/to/smolvm
gh variable set XSPROF_SCX_IMAGE --body /path/to/glibc-rootfs
```

The runner user needs `/dev/kvm`, the build toolchain, and read access to the
image. A `nohup`/systemd start keeps it online; `docs/CI.md` is the contract,
not an installer.

## What the gate runs

1. Build whatever is missing: the sched-ext kernel, the selected scheduler, and
   `xsprof_fifo`; with `full`, also the baseline and candidate kernels.
2. `qa/sched_ext_smoke.sh`: the selected scheduler and the reference scheduler
   each reach `enabled`, keep `nr_rejected` at zero, and stop cleanly.
3. `qa/bisect_demo.sh`: bisect locates the demo's known regression.
4. With `full`, `qa/lab_smoke.sh`: the kernel-config A/B against the committed
   smoke scenario.

The built kernel libraries and scheduler binaries are cached with an exact key
derived from `lab/kernel/` and `lab/scx/` recipe files. A cache miss rebuilds;
a stale kernel is never reused. First run with an empty cache is roughly 20–25
minutes (12 of them the sched-ext kernel); cached runs are a few minutes.
`full` adds the two kernel-config builds.

## Runner requirements

- Linux x86_64, `/dev/kvm` readable and writable by the runner user.
- 16 cores and about 40 GB free disk for kernel builds (less if artifacts are
  pre-provisioned); more time than CPU parallelism matters.
- smolvm 1.38.x, on `PATH` or in `XSPROF_SMOLVM`.
- `XSPROF_SCX_IMAGE`: a glibc image or unpacked rootfs that can run the
  scheduler binaries. The repository does not ship one; the sched_ext gates
  require it.
- The build toolchain: gcc, clang, cargo, bpftool, `bc` (or Nix), and `pahole`
  1.32 for the kernel. Network access for the libkrunfw and scx fetches.
- Optional: pre-provisioned `lab/kernel/build/*/libkrunfw/…` and
  `lab/scx/build/scx_*`; set `XSPROF_KVM_BUILD=0` to forbid rebuilding and fail
  loudly when one is missing.

No secrets are used and the workflow's token is read-only.

## Running a custom scheduler in your CI

The reusable workflow tests this repository's pinned schedulers. To gate a
scheduler you maintain, add a job to *your* repository that:

1. checks out your scheduler and builds it **against the lab kernel's BTF**
   (reuse the header installation from `lab/scx/build.sh`; a scheduler built
   for your workstation kernel will not attach);
2. checks out `xsprof` beside it and builds the CLI;
3. runs `xsprof ab` with a scenario whose candidate `scheduler_artifact` points
   at your binary, using the same kernel library and image as the smoke gate;
4. treats exit `0`/`1`/`3` as a result and `4` as a refusal — the same contract
   as the gates.

The run is a real two-arm measurement, so use a trusted self-hosted runner for
it, and keep the scenario and thresholds in the scheduler repository so the
gate is auditable.

## Local equivalent

```sh
XSPROF_SMOLVM=/path/to/smolvm \
XSPROF_SCX_IMAGE=/path/to/glibc-rootfs \
XSPROF_SCX_SCHEDULER=$PWD/lab/scx/build/scx_lavd \
sh qa/kvm_ci.sh
```

Add `XSPROF_KVM_FULL=1` to include the kernel-config gate. This is the same
code the workflow runs; it is the fastest way to debug a red CI run locally.
