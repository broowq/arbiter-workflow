# Changelog

## 0.1.1 — 2026-12-31

- Fixed `WorkflowRules.nextJobs(in:states:)` accepting a partially cancelled scope or returning an empty batch when occupied slots exceeded the global limit.
- Apply the checkpoint consistency rules before scheduling, even at full capacity. Reject jobs advanced before their dependencies or wave and scopes mixing running and review states.
- Report inconsistent state maps with `WorkflowStateMapError`. Existing validation errors, checkpoint errors and the version 1 file formats are unchanged.

## 0.1.0 — 2026-12-31

- Validate scoped dependency graphs and reject cycles, missing prerequisites and duplicate identities.
- Plan the next batch by wave, priority and available capacity.
- Track attempts, scoped cancellation, recorded integrations and explicit recovery of interrupted work.
- Read version 1 JSON plans with `arbiter-workflow validate` and preview the first batch with `arbiter-workflow plan`.
