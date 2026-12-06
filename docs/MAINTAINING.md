# Maintaining

Toolchain, gates, and the rules for changing the contract. Back to the
[documentation index](README.md).

## Toolchain

Zig **0.17.0 only**, through `./tools/zig` (or `XSPROF_ZIG` in hermetic
builds). Read the pinned stdlib before guessing; no `@cImport`, no C shims, no
vendored stdlib text. The guest binaries are always x86_64-linux-musl.

## Tree

```text
src/lab/      scenario, arms, decision, attribution, bisect, evidence
src/workload/ the guest measurement runner
src/guest/    the guest capture agent and sched_ext verifier
src/core/     canonical JSON, events, version, state parsing
src/cli/      ab, bisect, help, version, exit codes
schemas/      the scenario contract; fixtures/ab/ committed examples
qa/           host and CI gates
lab/kernel/   libkrunfw recipe (kernel work owns it)
lab/scx/      scheduler build, patches, compat notes
docs/         this documentation tree
```

`lab/*/build/` is gitignored. No binary kernels, scheduler binaries, or
evidence are committed.

## Gates

| gate | what it protects |
| --- | --- |
| `./tools/zig build check` | format, line limits, shell syntax, host-read-only, sizes, CLI smoke, tests |
| `./tools/zig build check-ci` | `check` plus relative documentation links |
| `./tools/zig build docs-links` | every relative Markdown link resolves |
| `./tools/zig build test` | unit, schema, decision, and workload tests |
| `./tools/zig build lab-smoke` | KVM two-arm kernel A/B (host only) |
| `./tools/zig build sched-ext-smoke` | KVM scheduler lifecycle (host only, needs artifacts) |
| `./tools/zig build bisect-demo` | KVM bisect locates a known regression |
| `./tools/zig build benchmark` | KVM benchmark run, evidence kept under `build/` |
| `sh qa/version_sync.sh` | manifest, runtime, changelog, and README versions agree |
| `sh qa/kvm_ci.sh` | all KVM gates, fail-closed, used by CI |

`check` needs no KVM, display, Python, or root. KVM gates exit 2 when a
prerequisite is missing; `qa/kvm_ci.sh` treats that as a failure because a CI
run that silently skips is worse than no run.

## Adding a scenario field

1. Add the field to `schemas/xsprof/ab-scenario.v1.schema.json` (and `required`
   only if it is not optional).
2. Parse it in `src/lab/scenario.zig`, with the allowlist in `checkFields` and
   the same bounds style as its neighbours.
3. Write it in `writeCanonical` in **ascending key order**. The writer is
   caller-ordered; `p999` sorts before `p99`, for example.
4. Add or update a fixture in `fixtures/ab/`, and add the fixture to both
   round-trip lists (`src/lab/scenario.zig` and `tests/schema.zig`).
5. If it affects the decision, update `src/lab/decision.zig` and the evidence
   writers, and add a decision test. Keep the disabled path byte-identical.
6. Update the relevant page (usually [SCENARIOS.md](SCENARIOS.md) and
   [EVIDENCE.md](EVIDENCE.md)) and the CHANGELOG.

## Canonical JSON

Every JSON document is written by `src/core/json.zig`: keys strictly ascending,
compact separators, trailing newline. The scenario is schema-validated. Adding
an optional field must not change the bytes of a document that does not set it;
tests enforce this for the fixtures. Guest output is copied byte-for-byte after
validation, never re-encoded.

## Documentation

- `docs/README.md` is the index; keep it current when adding a page.
- Every page starts with an H1 and a backlink to the index.
- Relative links are checked by `docs-links`; run it after editing.
- Recorded measurements include the host, date, kernel/scheduler hashes, and
  the exact command. Numbers are recorded baselines, not claims.
- No committed evidence, binaries, or images.

## Kernel and scheduler builds

```sh
lab/kernel/build.sh [--variant baseline|candidate|sched-ext]
lab/scx/build.sh [--variant scx_bpfland|scx_lavd|scx_flash|scx_p2dq|scx_tickless|xsprof_fifo]
```

`lab/kernel/` is owned by the kernel work; product changes do not edit it. The
scheduler build is pinned to scx v1.0.20 and applies one documented patch. Both
build scripts reset their cached checkouts first; the kernel build also re-reads
a changed config overlay. See `lab/kernel/README.md` and
[SCHED_EXT.md](SCHED_EXT.md).

## Release

Tag-first:

1. Bump the version in `build.zig.zon`, `src/core/version.zig`, `CHANGELOG.md`,
   and the README `Current release:` line; run `qa/version_sync.sh`.
2. Run `./tools/zig build check-ci` and the KVM gates on a real host.
3. Commit, tag `vX.Y.Z`, push the tag. The release workflow builds and
   publishes; it refuses a tag that does not match the manifest.

The 1.0 profiler/viewer lives on `archive/xsprof-1.0` and is not maintained
here.
