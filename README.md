# Arbiter Workflow

See which jobs can start together and why the others have to wait. Track progress and resume interrupted work in your Swift application. The same scheduler powers the command line and the library. It makes no network requests and never executes a task.

**Version 0.3.0** · [MIT License](LICENSE) · No third-party package dependencies

The manifest declares Swift tools 5.9 and a macOS minimum of 13. Version 0.3.0 was tested locally on Apple Silicon with Swift 6.4.4. Linux and the minimum Swift toolchain still need verification for this version.

## Try it

Run from the package root.

```sh
swift test
swift run arbiter-workflow validate Examples/workflow.json
swift run arbiter-workflow plan Examples/workflow.json
```

The [example](Examples/workflow.json) has two independent goals and two available slots. Validation reports four jobs. The dry run returns the following batch, shown with compact formatting.

```json
{
  "dryRun": true,
  "jobs": [
    {"project": "build", "goal": "package", "task": "compile"},
    {"project": "docs", "goal": "guide", "task": "draft"}
  ]
}
```

`compile` ranks ahead of `draft` because its priority is higher. The two remaining jobs depend on those results. Running the command again returns the same batch. `plan` and `explain` start from a fresh plan each time. Use `status` to see saved progress.

### Why is a job waiting?

```sh
swift run arbiter-workflow explain Examples/pipeline.json
```

In this [pipeline](Examples/pipeline.json), only `parse` can start. Even with two free slots, the highest-priority job, `package`, must wait for both checks. Here is its entry in `decisions`.

```json
{
  "id": {"project": "compiler", "goal": "release", "task": "package"},
  "state": "queued",
  "priority": 100,
  "wave": 0,
  "reason": "waitingForDependencies",
  "unmetCount": 2,
  "waitingOn": ["lint", "test"]
}
```

Once a host records `parse` as integrated, the next batch contains `test` and `lint`, in that order. Both must finish before `package` can start.

- `dryRun` is true. The ordered `jobs` array matches `plan` for the same input.
- `maxParallel`, `occupied` and `availableSlots` describe capacity before selection. With `explain` every job starts queued, so `occupied` is zero.
- `decisions` gives one primary reason per job. Eligible jobs have a one-based `rank`. A wave barrier includes `blockingWave`. Dependency blockers include the total `unmetCount` and up to three local IDs in `waitingOn`.
- The CLI prints one compact JSON object, at most 16 MiB including the newline. A plan can contain up to 10,000 jobs. See [reason precedence and ordering](docs/architecture.md#admission-reports).

### What can resume after an interruption?

```sh
swift run arbiter-workflow status Examples/workflow.json Examples/interrupted.checkpoint.json
```

`status <plan.json> <checkpoint.json>` shows what the library would admit after restoring the saved workflow. It reads both files and restores in memory. It never writes a checkpoint or starts, retries or resolves work.

In the [synthetic checkpoint](Examples/interrupted.checkpoint.json), `compile` was running at the last save. One of two slots stays occupied. Only `draft` is selected.

| Job | Reason | What it means |
| --- | --- | --- |
| `build/package/compile` | `needsReview` | Check whether the attempt completed before deciding how to resume. |
| `build/package/package` | `scopeReview` | This goal waits for that decision. |
| `docs/guide/draft` | `selected` | An independent goal can use the other slot. |
| `docs/guide/review` | `waitingForWave` | The earlier wave in this goal is unfinished. |

The JSON has the same fields as `explain`. It describes a snapshot. A running record becomes `needsReview` in the report even if a separate process is still active. The original file keeps its saved state. Confirm the outcome in your host application before using [the recovery API](#interrupted-work).

### Write a plan

```json
{
  "version": 1,
  "maxParallel": 1,
  "scopes": [
    {
      "project": "docs",
      "goal": "guide",
      "tasks": [
        {"id": "draft", "priority": 50},
        {"id": "review", "dependencies": ["draft"]}
      ]
    }
  ]
}
```

The task ID is local to the project and goal pair. Omitted dependencies default to an empty list. Priority and wave default to zero. A dependency must be in the same scope and the same or an earlier wave. See [format and scheduling rules](docs/architecture.md).

Every command takes a plan up to 16 MiB. Only `status` takes a second file, a version 1 checkpoint up to 64 MiB. These limits include whitespace. Both inputs must be regular local UTF-8 JSON files. The CLI rejects unknown fields, repeated keys and a symlink as the final path component. It writes diagnostics to standard error.

`status` checks the saved plan against the supplied plan and requires a complete, consistent job history. It omits attempt tokens from the report and avoids quoting input in errors. Identifiers remain visible. See [checkpoint inspection](docs/architecture.md#checkpoint-inspection) for the matching rules and output limits.

| Exit code | Meaning |
| --- | --- |
| 0 | Success or help |
| 2 | Invalid command or argument count |
| 3 | Malformed JSON, invalid workflow, invalid checkpoint or plan mismatch |
| 4 | Input or output error, including a size limit violation |

## Use the library

Add this dependency to the `dependencies` array in your `Package.swift`.

```swift
.package(url: "https://github.com/broowq/arbiter-workflow.git", from: "0.3.0")
```

Add `.product(name: "ArbiterWorkflow", package: "arbiter-workflow")` to your target’s dependencies. For a local checkout, use `.package(path: "../arbiter-workflow")` instead of the remote dependency.

### Plan from existing task states

Call `try flow.explain()` on a live or restored workflow, or `try WorkflowRules.explain(in: plan, states: states)` with a complete state map. Both return an `AdmissionReport` without changing any state. A restored job awaiting confirmation has reason `needsReview`. Its queued siblings show `scopeReview`.

`WorkflowRules.nextJobs(in:states:)` checks that every job has a state and that the states agree with the workflow. For example, cancelling a goal closes all unfinished tasks in it. A map with one cancelled task and one queued sibling throws `WorkflowStateMapError`. A valid map with all slots occupied still returns an empty batch. See [state validation](docs/architecture.md#state-validation) for the full contract.

### Save and resume

The following program simulates one completed job in a new temporary directory.

```swift
import ArbiterWorkflow
import Foundation

let plan = WorkflowPlan(maxParallel: 1, scopes: [
    WorkflowScope(project: "docs", goal: "guide", tasks: [
        WorkflowTask(id: "draft"),
        WorkflowTask(id: "review", dependencies: ["draft"])
    ])
])
let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: directory) }
let file = directory.appendingPathComponent("guide.checkpoint.json")

var flow = try Workflow(plan: plan)
let draft = JobID(project: "docs", goal: "guide", task: "draft")
let attempt = try flow.start(draft)
try flow.save(to: file) // Save before performing work.

// Here the caller has confirmed that the synthetic result was applied.
try flow.integrate(attempt)
try flow.save(to: file)

var resumed = try Workflow.restore(from: file, matching: plan)
print(try resumed.integrate(attempt)) // false, already recorded
let report = try resumed.explain()
let batch = try resumed.nextJobs()
precondition(report.jobs == batch)
print(report.jobs.map { $0.task }) // ["review"]
```

For file input, decode with `try StrictJSON.decode(WorkflowPlan.self, from: data)` and pass the result to `Workflow(plan:)` to validate it.

### Interrupted work

Give each checkpoint a single writer. If a process stops after the first save, the running job returns as `.needsReview`. Check the recorded attempt against your own result before calling `resolve(draft, as: .integrated)` or `resolve(draft, as: .retry)`. Persist that decision. An unresolved job reserves its slot and pauses admission for its scope.

A recorded completion cannot be applied twice through the same workflow. External operations still need their own idempotency or reconciliation. Read the [recovery contract](docs/architecture.md) and [security policy](SECURITY.md) before connecting an executor.

[Contributing](CONTRIBUTING.md) · [Changes](CHANGELOG.md)
