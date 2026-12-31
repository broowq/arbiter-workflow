# Changelog

## 0.1.0 — 2026-12-31

- Validate scoped dependency graphs and reject cycles, missing prerequisites and duplicate identities.
- Plan the next batch by wave, priority and available capacity.
- Track attempts, scoped cancellation, recorded integrations and explicit recovery of interrupted work.
- Read version 1 JSON plans with `arbiter-workflow validate` and preview the first batch with `arbiter-workflow plan`.
