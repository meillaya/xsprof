# Bisect

Find the commit that introduced a scheduler regression. Back to the
[documentation index](README.md).

`xsprof bisect` binary-searches a linear commit range. Every probe is a real
two-arm run in microVMs: the candidate arm is pointed at the artifact that
commit produced, and the baseline stays on the same kernel. A verdict of PASS
means good, FAIL means bad; INCONCLUSIVE or REFUSE aborts the search rather than
guessing.

## Usage

```sh
xsprof bisect --scenario S --out DIR --repo DIR --good REV --bad REV \
              --build "cargo build --release -p scx_bpfland" \
              --artifact target/release/scx_bpfland [--runs N]
```

| argument | meaning |
| --- | --- |
| `--scenario` | an A/B scenario without `scheduler_artifact`; bisect fills the candidate arm |
| `--out` | output directory; must not exist |
| `--repo` | git repository to search |
| `--good`, `--bad` | `good` must be an ancestor of `bad`; the range must be linear |
| `--build` | command run with the repository as cwd for each probe |
| `--artifact` | path the build must produce, relative to the repository |
| `--runs` | runs per arm for each probe (default 3) |

The run uses `XSPROF_SMOLVM`, `XSPROF_GUEST_BIN`, and `XSPROF_WORKLOAD_BIN`
from the environment, like the rest of the lab.

Each probe checks out the commit in a disposable worktree, runs the build
command, and then runs one `xsprof ab` with the built artifact. The probe
evidence stays in `DIR/step-N/`; `DIR/bisect.json` and `DIR/report.md` summarise
the search.

## Exit codes

| exit | meaning |
| --- | --- |
| 0 | first bad commit found |
| 1 | no regression in the range |
| 2 | usage |
| 3 | a probe was inconclusive or refused; the search stopped |
| 4 | cannot bisect (bad range, build failed, artifact missing) |

Stopping at an inconclusive probe is deliberate: a noisy probe is not a
verdict, and a bisect that skips it would name the wrong commit.

## The demo

```sh
XSPROF_SCX_IMAGE=/path/to/glibc-rootfs \
./tools/zig build bisect-demo
```

`qa/bisect_demo.sh` builds a small scheduler history with one known regression,
pins a reference build from the good commit as the baseline arm, and asserts
bisect names that commit. It requires both PASS and FAIL to appear, so a search
that never sees a good commit fails. The recorded run found the bad commit in
three probes.

## Limits

- **Scheduler artifacts only.** The artifact is a scheduler binary; the kernel
  library stays fixed. Kernel-image bisection would rebuild libkrunfw per probe
  (about 12 minutes each) and swap the kernel library; it is not implemented.
  See [LIMITATIONS.md](LIMITATIONS.md).
- **Linear history only.** Merge-heavy ranges are refused rather than searched
  with an ambiguous order.
- **Real runs, real cost.** Every probe boots two VMs, runs the workload, and
  counts toward the wall-clock time; budget accordingly.
- **Quiet host.** A probe that the steal policy marks inconclusive stops the
  search; that is a host problem, not a bisect bug.
