# Threats against the A/B lab

Status: product 2.0.0. The 1.0 record/viewer threat model is archived with that
line; this note covers the two-arm lab.

## Trust boundaries

| party | trust |
|:---|:---|
| the operator | trusted to choose the scenario and kernel libraries |
| the host CLI | trusted code, but must stay read-only |
| smolvm | trusted backend process; boots the VMs and owns the 9p share |
| the guest | **untrusted**: root in a VM, controls its kernel and the share |
| the kernel libraries | trusted inputs chosen by the operator |

The host share (`DIR/.lab/<arm>-run-N/share`) is writable by the guest. Every
file the host reads back from it is untrusted.

## Assets

- Host integrity: filesystem, scheduler/memory policy, `/proc`, `/sys`, BPF.
- Evidence integrity: the two arms really used the declared kernels, the
  workload JSON is the guest's, the decision follows from the evidence.
- Availability: a hostile guest must not fill the host disk or leave VMs
  behind.

## Threats and controls

| threat | control | residual |
|:---|:---|:---|
| host mutation via the CLI | host code has no scheduler/`/proc`/`/sys`/BPF writes; `qa/no_host_mutation.sh` | none known |
| guest symlink to a host file | lstat with `follow_symlinks=false`, regular-file only, before open | intermediate directory symlinks inside the share are still followed by path resolution |
| FIFO/device to block or side-effect the host | non-regular kind is refused before open | a regular-file→FIFO swap between lstat and open can still block in `open` |
| oversized window/workload file | pre-open size cap and streamed byte cap; window 1 GiB, workload JSON 1 MiB | a file exactly at the cap is accepted by design |
| partial/overwritten evidence | exclusive 0600 destination, identity re-check after open, delete on failure | in-place edits to a regular file after fstat are not frozen; the host reads and hashes what it actually read |
| kernel substitution | per-arm lib dir, guest `uname -r` reported, per-arm kernel consistency check, kernel SHA in evidence | a rebuilt kernel with the same version string is told apart by hash, not by `uname` |
| misleading decision | medians, baseline noise floor, thresholds, REFUSE on missing metrics | a correlated bias that survives interleaving cannot be detected from two arms |
| hostile scenario | 64 KiB cap, depth cap, unknown fields refused, exact allowlist, bounded arrays | none known |
| image pull network | only smolvm pulling the configured image; the product makes no other requests | the image contents are the operator's choice |
| leftover VMs | stop+delete on every path, child/arm defer | a killed host process can leave a named machine for `smolvm machine list` |

## Evidence honesty

The host writes `guest.json` and the aggregate documents; it never fills a
workload metric. The guest's `workload.json` is validated against the scenario
(config equality, ordered percentiles, sample bounds) and stored byte-for-byte.
The decision is derived only from those rows. A missing or inconsistent metric
is a REFUSE, never a zero.
