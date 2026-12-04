# Maintaining xsprof

## Toolchain

Zig 0.17.0 only, through `./tools/zig` (or `XSPROF_ZIG` in hermetic builds).
`tools/bootstrap.sh` fetches the pinned tarball on first use. No `@cImport`, no
C shims, no vendored stdlib text.

## Build layout

`./tools/zig build` installs:

- `zig-out/bin/xsprof` (host CLI);
- `zig-out/bin/xsprof-guest` (static x86_64-linux-musl capture agent);
- `zig-out/bin/xsprof-workload` (static x86_64-linux-musl workload runner).

The guest binaries are always cross-built for x86_64-linux-musl, regardless of
the host. The host CLI is portable (macOS/Linux) but `ab` needs Linux/KVM to
run.

## Gates

| gate | what it protects |
|:---|:---|
| `build check` | fmt, 1,000-line limit, shell syntax, no-host-mutation, worktree size, CLI smoke, tests |
| `build check-ci` | `check` plus relative documentation links |
| `build test` | host unit tests, schema conformance, workload host test |
| `build lab-smoke` | KVM-only real two-arm A/B gate (not CI) |
| `qa/version_sync.sh` | manifest, runtime, changelog, and README versions agree (inside `check`) |

The fake-smolvm tests in `src/lab/ab_test.zig` drive the entire two-arm
lifecycle with no KVM. `src/workload/main.zig` has a one-second host test for
the measurement loop.

## Canonical output

Every JSON document is written by `src/core/json.zig` (keys strictly ascending,
compact separators, trailing newline) and has a byte test. The scenario is
schema-validated in `tests/schema.zig`. When adding a scenario field, update
the schema, `src/lab/scenario.zig` (parser + canonical writer), the fixture,
and the round-trip test together.

## Guest file rule

Never read or copy a guest-writable share path with a raw path API. Use
`copyGuestFile`/`readGuestFileAlloc` from `src/lab/common.zig`: non-following
lstat, regular-file check, cap, fstat identity re-check, exclusive 0600
destination, cleanup on failure. Host-generated copies (kernel library, guest
binaries) may use `copyFile`.

## Kernel work

`lab/kernel/` and the baseline/candidate kernel builds are owned by the kernel
work. The product copies the declared libraries into per-arm
`SMOLVM_LIB_DIR`s; it does not build or modify kernels. Do not edit
`lab/kernel/` from product changes.

## Releases

Tag-first: publish from a pushed `vX.Y.Z` tag; never rewrite history after a
tag. The 1.0 profiler/viewer line is archived on `archive/xsprof-1.0`; product
changes land on `main` and bump forward.

Release checklist:

1. Bump `build.zig.zon` and `src/core/version.zig` to the same version.
2. Add the `## <version> — <date>` section to `CHANGELOG.md` and update the
   README `Current release: **<version>**` line.
3. Run `sh qa/version_sync.sh`, `./tools/zig build check-ci`, and (on a KVM
   host) `./tools/zig build lab-smoke`. Attach the host gate result to the
   release discussion, not to the tree.
4. Commit, tag `vX.Y.Z`, and push the branch and the tag.
5. The release workflow re-runs `check-ci`, builds with `./tools/zig build`,
   packages `dist/xsprof-<version>-linux-x86_64.tar.gz` with
   `sh tools/package.sh`, verifies the checksums, and publishes the tarball,
   its `.sha256`, and `SHA256SUMS` on the GitHub release.
6. Never publish kernel builds, scenario outputs, or `lab-smoke` evidence.

A `workflow_dispatch` release run is a dry run: it builds and verifies the
tarball, and the publish job is skipped.
