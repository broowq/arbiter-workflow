import Foundation
import XCTest
@testable import ArbiterWorkflow

final class WorkflowTests: XCTestCase {
    private let first = JobID(project: "alpha", goal: "build", task: "prepare")
    private let dependent = JobID(project: "alpha", goal: "build", task: "publish")
    private let other = JobID(project: "beta", goal: "build", task: "prepare")

    private func plan(maxParallel: Int = 2) -> WorkflowPlan {
        WorkflowPlan(maxParallel: maxParallel, scopes: [
            WorkflowScope(project: "alpha", goal: "build", tasks: [
                WorkflowTask(id: "prepare", priority: 10),
                WorkflowTask(id: "publish", dependencies: ["prepare"], wave: 1)
            ]),
            WorkflowScope(project: "beta", goal: "build", tasks: [WorkflowTask(id: "prepare")])
        ])
    }

    private func checkpointURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("checkpoint.json")
    }

    func testJobsRespectDependenciesAndAvailableSlots() throws {
        var workflow = try Workflow(plan: plan(maxParallel: 1))
        XCTAssertEqual(try workflow.nextJobs(), [first])
        XCTAssertThrowsError(try workflow.start(dependent))
        XCTAssertThrowsError(try workflow.start(other))
        let attempt = try workflow.start(first)
        XCTAssertEqual(try workflow.nextJobs(), [])
        XCTAssertTrue(try workflow.integrate(attempt))
        XCTAssertEqual(try workflow.nextJobs(), [dependent])
        XCTAssertFalse(try workflow.integrate(attempt))
    }

    func testCancelAffectsOnlyItsScopeAndStalesRunningAttempt() throws {
        var workflow = try Workflow(plan: plan())
        let cancelled = try workflow.start(first)
        let unaffected = try workflow.start(other)
        try workflow.cancel(project: "alpha", goal: "build")
        try workflow.cancel(project: "alpha", goal: "build")
        XCTAssertEqual(workflow.states[first], .cancelled)
        XCTAssertEqual(workflow.states[dependent], .cancelled)
        XCTAssertEqual(workflow.states[other], .running)
        XCTAssertNil(workflow.attempt(for: first))
        XCTAssertThrowsError(try workflow.integrate(cancelled))
        XCTAssertThrowsError(try workflow.resolve(first, as: .retry))
        XCTAssertThrowsError(try workflow.cancel(project: "unknown", goal: "build"))
        XCTAssertTrue(try workflow.integrate(unaffected))
        try workflow.cancel(project: "beta", goal: "build")
        XCTAssertEqual(workflow.states[other], .integrated)
    }

    func testRestoreRequiresReviewAndRetryCreatesFreshAttempt() throws {
        let url = try checkpointURL()
        var workflow = try Workflow(plan: plan())
        let old = try workflow.start(first)
        try workflow.save(to: url)
        var restored = try Workflow.restore(from: url, matching: plan())
        XCTAssertEqual(restored.states[first], .needsReview)
        XCTAssertEqual(restored.attempt(for: first), old)
        XCTAssertEqual(try restored.nextJobs(), [other])
        XCTAssertThrowsError(try restored.integrate(old))
        let beforeCancel = restored.states
        XCTAssertThrowsError(try restored.cancel(project: first.project, goal: first.goal))
        XCTAssertEqual(restored.states, beforeCancel)
        try restored.resolve(first, as: .retry)
        XCTAssertNil(restored.attempt(for: first))
        let fresh = try restored.start(first)
        XCTAssertNotEqual(fresh.token, old.token)
        XCTAssertThrowsError(try restored.integrate(old))
        XCTAssertTrue(try restored.integrate(fresh))
        XCTAssertEqual(try restored.nextJobs(), [dependent, other])
    }

    func testSuccessfulAttemptReplayAfterRestoreAndRepeatedSave() throws {
        let url = try checkpointURL()
        var workflow = try Workflow(plan: plan())
        let original = try workflow.start(first)
        try workflow.save(to: url)
        var restored = try Workflow.restore(from: url, matching: plan())
        try restored.save(to: url)
        restored = try Workflow.restore(from: url, matching: plan())
        try restored.resolve(first, as: .integrated)
        XCTAssertFalse(try restored.integrate(original))
        try restored.save(to: url)
        let saved = try Data(contentsOf: url)
        try restored.save(to: url)
        XCTAssertEqual(try Data(contentsOf: url), saved)
        var reopened = try Workflow.restore(from: url, matching: plan())
        XCTAssertEqual(reopened.attempt(for: first), original)
        XCTAssertFalse(try reopened.integrate(XCTUnwrap(reopened.attempt(for: first))))
        XCTAssertEqual(reopened.states[first], .integrated)
        XCTAssertEqual(try reopened.nextJobs(), [dependent, other])
    }

    func testRestoreRequiresEquivalentPlanAllowsReordering() throws {
        let url = try checkpointURL()
        let input = plan()
        try Workflow(plan: input).save(to: url)
        let reordered = WorkflowPlan(maxParallel: 2, scopes: input.scopes.reversed().map {
            WorkflowScope(project: $0.project, goal: $0.goal, tasks: Array($0.tasks.reversed()))
        })
        XCTAssertEqual(try Workflow.restore(from: url, matching: reordered).nextJobs(), [first, other])
        XCTAssertThrowsError(try Workflow.restore(from: url, matching: plan(maxParallel: 1)))
    }

    func testRestoreRejectsInvalidCheckpointWithNoFileChanges() throws {
        let url = try checkpointURL()
        let input = plan(maxParallel: 1)
        var workflow = try Workflow(plan: input)
        let attempt = try workflow.start(first)
        try workflow.save(to: url)
        let baseline = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let jobs = try XCTUnwrap(baseline["jobs"] as? [[String: Any]])
        XCTAssertEqual(jobs.count, 3)

        func editing(_ index: Int, _ fields: [String: Any]) -> [[String: Any]] {
            var rows = jobs
            for (key, value) in fields { rows[index][key] = value }
            return rows
        }

        let variants: [[String: Any]] = [
            ["version": 2],
            ["unexpected": true],
            ["jobs": jobs + [jobs[0]]],
            ["jobs": Array(jobs.dropLast())],
            ["jobs": editing(0, ["token": NSNull()])],
            ["jobs": editing(0, ["state": "unrecognized"])],
            ["jobs": editing(0, ["id": ["project": "unknown", "goal": "build", "task": "prepare"]])],
            ["jobs": editing(0, ["unexpected": true])],
            ["jobs": editing(2, ["state": "running", "token": attempt.token.uuidString])],
            ["jobs": editing(2, ["state": "running", "token": UUID().uuidString])],
            ["jobs": editing(1, ["state": "integrated", "token": UUID().uuidString])],
            ["jobs": editing(1, ["state": "cancelled"])]
        ]
        for fields in variants {
            let damaged = baseline.merging(fields) { _, replacement in replacement }
            let bytes = try JSONSerialization.data(withJSONObject: damaged)
            try bytes.write(to: url)
            XCTAssertThrowsError(try Workflow.restore(from: url, matching: input))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testRestoreRejectsIntegratedWaveAfterAnEarlierCancelledJob() throws {
        let url = try checkpointURL()
        let input = WorkflowPlan(maxParallel: 2, scopes: [
            WorkflowScope(project: "alpha", goal: "build", tasks: [
                WorkflowTask(id: "prepare"), WorkflowTask(id: "publish", wave: 1)
            ])
        ])
        var workflow = try Workflow(plan: input)
        try workflow.cancel(project: "alpha", goal: "build")
        try workflow.save(to: url)

        var checkpoint = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var jobs = try XCTUnwrap(checkpoint["jobs"] as? [[String: Any]])
        jobs[1]["state"] = "integrated"
        jobs[1]["token"] = UUID().uuidString
        checkpoint["jobs"] = jobs
        let evidence = try JSONSerialization.data(withJSONObject: checkpoint)
        try evidence.write(to: url)

        XCTAssertThrowsError(try Workflow.restore(from: url, matching: input)) {
            XCTAssertEqual($0 as? WorkflowStateError,
                           .invalidCheckpoint("A job advanced before its dependencies or wave."))
        }
        XCTAssertEqual(try Data(contentsOf: url), evidence)
    }

    func testRestorePartiallyCompletedCancelledScopeKeepsOtherScopeIndependent() throws {
        let url = try checkpointURL()
        let input = plan()
        var workflow = try Workflow(plan: input)
        let complete = try workflow.start(first)
        XCTAssertTrue(try workflow.integrate(complete))
        try workflow.start(other)
        try workflow.cancel(project: "alpha", goal: "build")
        try workflow.save(to: url)

        var restored = try Workflow.restore(from: url, matching: input)
        XCTAssertEqual(restored.states[first], .integrated)
        XCTAssertFalse(try restored.integrate(complete))
        XCTAssertEqual(restored.states[dependent], .cancelled)
        XCTAssertEqual(restored.states[other], .needsReview)
        try restored.resolve(other, as: .retry)
        XCTAssertEqual(try restored.nextJobs(), [other])
    }

    func testCheckpointRequiresRegularLocalFile() throws {
        let workflow = try Workflow(plan: plan())
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/checkpoint.json"))
        let path = try checkpointURL()
        let directory = path.deletingLastPathComponent()
        for url in [remote, directory] {
            XCTAssertThrowsError(try workflow.save(to: url))
            XCTAssertThrowsError(try Workflow.restore(from: url, matching: plan()))
        }
        try workflow.save(to: path)
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        XCTAssertThrowsError(try workflow.save(to: link))
        XCTAssertThrowsError(try Workflow.restore(from: link, matching: plan()))
    }
}
