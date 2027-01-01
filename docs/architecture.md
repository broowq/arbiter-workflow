# Workflow and checkpoint contract

## What the library owns

`WorkflowPlan` describes a graph. `WorkflowRules` validates that graph and computes admission order. `Workflow` owns the current state and the attempt attached to each started job. The CLI inspects a fresh plan or a saved checkpoint. It has no executor or checkpoint-writing command.

A host application owns persistence timing, scheduling calls and any external work. Keep one authoritative workflow instance per checkpoint. A Swift value can be copied, so serialize changes in the host, for example in an actor. Two writers using different copies can overwrite one another.

## Plan format, version 1

| Field | Contract |
| --- | --- |
| `version` | Required integer 1 |
| `maxParallel` | Global limit from 1 to 64 |
| `scopes` | Nonempty array of unique project and goal pairs |
| `project`, `goal`, task `id` | Case-sensitive, 1–128 ASCII letters, digits, dots, underscores or hyphens |
| `tasks` | Nonempty per scope, at most 10,000 total |
| `dependencies` | Distinct task IDs within this scope, default `[]` |
| `priority` | 0–100, default 0 |
| `wave` | 0–10,000, default 0 |

Use `StrictJSON.decode` at input boundaries. It checks UTF-8, JSON syntax, object key uniqueness after decoding escapes, and a nesting limit of 128. Typed decoding rejects unknown fields. Calling `JSONDecoder` directly skips the duplicate key check. Constructing a `Workflow` validates the decoded plan.

## Scheduling

1. Build an index per scope. Reject missing prerequisites and edges pointing to later waves. Count unresolved edges, remove ready vertices iteratively and reject any remaining cycle.
2. Count running jobs and jobs awaiting review across the entire plan. Both reserve slots.
3. Skip scopes that need review. In each other scope, find the earliest wave with unfinished work. Only queued jobs in that wave with all prerequisites integrated are eligible.
4. Sort by descending priority, then ascending project, goal and task. Return a prefix that fits the remaining slots. A job already running keeps its slot.

`JobID` stores three separate values. A task named `test` in one scope cannot satisfy or cancel `test` in another. Input ordering does not break ties. `WorkflowRules.nextJobs(in:states:)` requires a complete map keyed by the plan's jobs. Use `Workflow.restore` to validate persisted state.

## Admission reports

`WorkflowRules.explain(in:states:)` and `WorkflowRules.nextJobs(in:states:)` use the same validation, eligibility checks and ranking. `Workflow.explain()` passes the workflow's current states to those rules. The CLI command `explain` always starts from a fresh plan. Neither form starts work, issues an attempt token or writes a checkpoint.

An `AdmissionReport` has `dryRun: true`, the global `maxParallel`, the number of `occupied` slots and `availableSlots` before selection. It also contains the ordered batch in `jobs` and one entry per job in `decisions`. Both arrays use descending priority, then ascending project, goal and task. Filtering decisions by `selected` and taking their IDs yields exactly `jobs`. A blocked job can appear before the first selected job.

Each decision carries the structured `id`, `state`, `priority`, `wave` and a single `reason`. The first matching row wins. Optional details are omitted when they do not apply.

| Condition in precedence order | Reason | Additional fields |
| --- | --- | --- |
| Job is no longer queued | `running`, `needsReview`, `integrated` or `cancelled`, matching the state | None |
| Another job in the scope needs review | `scopeReview` | None |
| A lower wave is unfinished in the scope | `waitingForWave` | `blockingWave` is the earliest unfinished wave |
| Some direct prerequisites are still outstanding | `waitingForDependencies` | `unmetCount` is the exact count. `waitingOn` lists the first three unmet task IDs in ascending order, or all if fewer. These IDs belong to the same project and goal. |
| Eligible and within the available slots | `selected` | `rank` |
| Eligible but all slots were already occupied | `capacity` | `rank` |
| Eligible but other jobs took the available slots | `priorityCutoff` | `rank`, including ties broken by ID |

Rank starts at one and counts only eligible jobs across all scopes. With a fresh CLI plan there are no running or review jobs, so an eligible job outside the first batch has reason `priorityCutoff`. Use `status` or the library to inspect occupied slots or cancelled work.

The evaluator scans dependencies and retains at most three blocker IDs per decision. Sorting a full report costs O(n log n) for n jobs. The report size grows linearly with the job count, even for a dense graph. The CLI encodes a compact JSON object with sorted keys and a trailing newline. It rejects output larger than 16 MiB before writing it, with exit code 4.

## Checkpoint inspection

`arbiter-workflow status <plan.json> <checkpoint.json>` computes the admission report that a host would see immediately after restore. A checkpoint records the last save. It cannot establish whether a process is alive or whether an external effect occurred.

1. Read and validate the plan first. Read the checkpoint through a separate file descriptor. The CLI rejects nonregular files and final symlinks. It checks each size before reading, counts bytes during reading and checks size again on the open descriptor. Limits are inclusive, 16 MiB for the plan and 64 MiB for the checkpoint. A checkpoint embeds the plan, job states and receipts and can be larger than its input plan.
2. Pass the exact bytes to the same restore logic used by `Workflow.restore(from:matching:)`. Both methods require a version 1 checkpoint. Scope, task and dependency order may differ. The plan version, global limit, scoped identities, dependencies, priority and wave must match. Invalid records, duplicate keys, inconsistent histories and mismatches fail before reporting. The file is never reopened for decoding.
3. Convert saved `running` records to `needsReview` in memory. Each such job and each previously unresolved job reserves one slot. Other queued jobs in that scope show `scopeReview`. Unrelated scopes can still use free capacity. Integrated and cancelled jobs keep their states.
4. Call `Workflow.explain()` on the restored value. Return one sorted-key JSON admission report, at most 16 MiB including the newline. A valid report can have an empty batch. The CLI discards the restored value without saving changes.

Exit 0 indicates success. Wrong argument count returns 2. Invalid input or a mismatch returns 3. File, size and output errors return 4. Input failures produce no stdout. Status diagnostics use fixed messages. Reports expose identifiers, reasons and admission details. If an identifier contains a stored attempt UUID in canonical hyphenated form, including mixed case, `status` rejects the input with code 3 to keep that value out of the report.

The byte limits apply to the CLI. The library's existing file API has its own trusted-input contract. A large plan can produce a checkpoint above the CLI limit. Use a host that can safely handle its size. Use stable local files and atomic saves since two separately opened files are not a transactional snapshot.

## State validation

Both public scheduling methods validate the plan first. Missing or extra job IDs still throw `WorkflowValidationError.stateSetMismatch`. The scheduler and checkpoint reader then apply the same rules to a complete map, before checking for free slots or converting interrupted jobs to review.

| Condition | Required behavior |
| --- | --- |
| A scope contains a cancelled job | Every other job in that scope must be cancelled or integrated. Earlier results are retained. |
| A scope contains work awaiting review | More jobs may await review there, but none may be running in that scope. Other scopes can run. |
| A job is running, awaiting review or integrated | All of its dependencies and all jobs in lower waves of its own scope must be integrated. A cancelled job does not satisfy this rule. |
| Occupied slots | Each running or review job occupies one global slot. Exactly `maxParallel` is valid and yields an empty batch. Exceeding it is an error. |

For a plan with two independent tasks in the same scope and a limit of one, `[a: .running, b: .queued]` has no free slot. Both `[a: .running, b: .running]` and `[a: .cancelled, b: .queued]` are inconsistent. The public scheduler throws `WorkflowStateMapError` on these contradictions. Checkpoint restoration continues to report `WorkflowStateError.invalidCheckpoint` for the same contradictions. A map alone cannot verify attempt receipts or authenticate its history.

The state checks use indexed job lookups and linear passes over tasks and dependency edges. Sorting eligible jobs for the returned batch is a separate step.

## State transitions

| Operation | Required state | Result |
| --- | --- | --- |
| `start` | Queued and in the current batch | Running with a new UUID |
| `integrate` | Running with matching attempt | Integrated, returns true |
| Repeat `integrate` | Integrated with the same attempt | Unchanged, returns false |
| `cancel(project:goal:)` | Existing scope without unresolved work | Queued and running jobs cancelled, their attempts invalidated |
| Restore | Running in saved state | Needs review, original attempt retained |
| `resolve(_:as: .integrated)` | Needs review, effect confirmed | Integrated with the same receipt |
| `resolve(_:as: .retry)` | Needs review, effect confirmed absent | Queued, previous attempt invalidated |

Integrated jobs remain integrated when their scope is cancelled. Cancelled jobs are terminal. Unknown scopes, stale attempts and invalid transitions throw. Cancellation changes local admission and receipt handling only. The caller must stop any external work it started.

## Save and resume

The version 1 checkpoint contains the full plan and one job record per ID, with its state and any attempt token. Task and receipt ordering is normalized for storage. Scope, task or dependency reordering is compatible. Changes to identity, edges, priority, wave or the concurrency limit invalidate the match. The reader checks the version, complete job coverage, token uniqueness, prerequisite and wave consistency, and capacity before returning a workflow.

1. Choose a job from `nextJobs()`, call `start`, and save to a private local file before performing the effect. Stop if that save fails.
2. Use the attempt token to correlate the work with the external result. After confirmation call `integrate` and save again before advancing dependents.
3. After interruption restore with the expected plan. For each job in `.needsReview`, compare `attempt(for:)` with the host's records. An unknown outcome stays unresolved. Save an explicit decision before resuming.

File replacement is atomic at the file level. There is no distributed lock, rollback detection, authentication or transaction spanning a checkpoint and an external effect. An old checkpoint can be internally valid. A caller that loses a save must reconcile the last durable attempt before doing more work.

## Origin and scope

This package implements scheduling behavior first used in Arbiter, including scoped identity, dependency eligibility, wave ordering and explicit review after interruption. The Swift types, JSON formats, tests and CLI were written for this package. The public graph limit, structured IDs and checkpoint format are specific to this library. It does not import the desktop application's data model, UI, agent integrations, assets or stored data. Its checkpoint is not an application backup.
