# Product invariants

These are the properties every change must preserve.

1. **Host read-only.** The host CLI never changes scheduler/memory policy,
   writes `/proc` or `/sys`, loads BPF, or applies a recommendation. The only
   mutation-capable code is the guest-only workload's affinity pinning.
2. **Guest-only, allowlisted mutations.** Only `kernel.sched_*` and `vm.*`
   sysctls declared in the scenario are written, only inside an arm's VM, and
   each is verified applied and restored. There is no implicit mutation.
3. **Two independent arms.** Each arm/run uses its own state dir, its own
   `SMOLVM_LIB_DIR`, and its own VM. A VM is never reused across kernels.
4. **Guest files are untrusted.** Every share-sourced read/copy goes through
   the verified boundary; no raw path copy of a guest file.
5. **No partial success.** Missing capabilities, boot/exec/workload failures,
   missing metrics, or inconsistent kernels refuse; they never yield a decision.
6. **Canonical evidence.** Every JSON document has ascending keys, compact
   separators, a trailing newline, and a byte test. The scenario is
   schema-validated and unknown fields fail closed.
7. **Bounded input.** The scenario is capped at 64 KiB with bounded arrays;
   guest workload JSON at 1 MiB; capture windows at 1 GiB.
8. **No hidden runtime.** No viewer, daemon, listener, telemetry, or container
   runtime. The only network use is smolvm pulling the configured image.
9. **VMs are deleted.** Every create path has a defer that stops and deletes
   the machine; refusals clean up before returning.
10. **Tag-first releases.** Publish from pushed tags; fix forward.
