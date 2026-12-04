# xsprof wire schemas

One contract is maintained on the product line:

| schema | document |
|---|---|
| `ab-scenario.v1.schema.json` | Two-arm A/B scenario (`xsprof/ab-scenario/v1`) |

The scenario is parsed and bounded by `src/lab/scenario.zig`; committed
examples live in `fixtures/ab/`. `tests/schema.zig` validates the fixture
against the schema and checks that unknown fields fail closed. The evidence
documents (`lab/evidence.jsonl`, `lab/compare.json`, per-run `guest.json`) are
canonical JSON with byte tests in `src/lab/evidence.zig`; they are written only
by the product, so they do not need input schemas.
