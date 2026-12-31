# Changelog

## 0.2.0 — 2026-12-31

- Added `arbiter-workflow explain <file>` to show the first batch and one structured reason per job in a fresh plan.
- Added `Workflow.explain()` and `WorkflowRules.explain(in:states:)` for current and restored states. Reports include capacity, eligible ranks, wave barriers and a bounded sample of unmet dependencies.
- Shared the admission calculation with `nextJobs`. Existing validation errors, batch ordering and version 1 plan and checkpoint formats are unchanged.

## 0.1.1 — 2026-12-31

- Fixed `WorkflowRules.nextJobs(in:states:)` accepting a partially cancelled scope or returning an empty batch when occupied slots exceeded the global limit.
- Apply the checkpoint consistency rules before scheduling, even at full capacity. Reject jobs advanced before their dependencies or wave and scopes mixing running and review states.
- Report inconsistent state maps with `WorkflowStateMapError`. Existing validation errors, checkpoint errors and the version 1 file formats are unchanged.

## 0.1.0 — 2026-12-31

- Validate scoped dependency graphs and reject cycles, missing prerequisites and duplicate identities.
- Plan the next batch by wave, priority and available capacity.
- Track attempts, scoped cancellation, recorded integrations and explicit recovery of interrupted work.
- Read version 1 JSON plans with `arbiter-workflow validate` and preview the first batch with `arbiter-workflow plan`.
