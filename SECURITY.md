# Security policy

`xsprof` is a read-only host orchestrator for a two-arm VM lab. The host never
changes scheduler or memory policy, writes `/proc` or `/sys`, loads BPF, or
opens a listening socket. Every mutation and measurement happens inside a
microVM.

## Reporting

Report suspected vulnerabilities through the repository's private security
advisory channel (GitHub "Report a vulnerability"), not a public issue. Include
the command, the kernel/host versions, and a minimal sanitized scenario. Never
attach tokens, secrets, or unredacted operator paths.

## Boundary

- **KVM and smolvm are the execution boundary.** `ab` refuses without
  `/dev/kvm`, smolvm `1.38.x`, both kernel libraries, and the static guest
  binaries. It boots no fallback.
- **Guest-only mutations.** Only the scenario's allowlisted `kernel.sched_*`
  and `vm.*` sysctls are written, inside the arm's VM, verified and restored.
  No host syscall applies a policy.
- **Untrusted guest files.** The share is guest-writable. The host reads and
  copies through a verified boundary (non-following lstat, regular-file check,
  size cap, fstat identity re-check, exclusive 0600 destination, bounded
  streaming). See `docs/safety/lab-threat-model.md` for residual races.
- **Bounded input.** Scenarios are ≤64 KiB with bounded arrays and an exact
  sysctl allowlist; guest workload JSON is ≤1 MiB and validated against the
  scenario; capture windows are ≤1 GiB.
- **No network surface.** The product ships no server, listener, telemetry, or
  outbound request. The only network use is smolvm pulling the configured guest
  image.
- **No container runtime.** No podman, docker, or container image build path.
- **Evidence is deterministic.** Canonical JSON, kernel/workload/agent SHA-256
  hashes, and a decision derived only from the recorded rows.

## Out of scope

Hosts where the operator deliberately points `kernel_lib` at an untrusted
library; smolvm or the guest image itself being compromised; side channels
inherent to running untrusted guests under KVM.
