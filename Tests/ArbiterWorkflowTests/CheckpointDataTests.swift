import ArbiterWorkflow
import Foundation
import XCTest

final class CheckpointDataTests: XCTestCase {
    private let parsed = JobID(project: "build", goal: "compiler", task: "parse")
    private let active = JobID(project: "build", goal: "compiler", task: "test")
    private let waiting = JobID(project: "build", goal: "compiler", task: "package")
    private let cancelled = JobID(project: "docs", goal: "guide", task: "revise")
    private let independent = JobID(project: "publish", goal: "release", task: "prepare")

    private func plan(limit: Int = 2) -> WorkflowPlan {
        WorkflowPlan(maxParallel: limit, scopes: [
            WorkflowScope(project: "build", goal: "compiler", tasks: [
                WorkflowTask(id: "parse", priority: 10),
                WorkflowTask(id: "test", dependencies: ["parse"], priority: 10),
                WorkflowTask(id: "package", dependencies: ["test"], wave: 1)
            ]),
            WorkflowScope(project: "docs", goal: "guide", tasks: [WorkflowTask(id: "revise")]),
            WorkflowScope(project: "publish", goal: "release", tasks: [WorkflowTask(id: "prepare")])
        ])
    }

    private func checkpointURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("checkpoint.json")
    }

    func testSavedCheckpointMatchesURL() throws {
        let url = try checkpointURL()
        let input = plan()
        var workflow = try Workflow(plan: input)
        let completedAttempt = try workflow.start(parsed)
        XCTAssertTrue(try workflow.integrate(completedAttempt))
        let cancelledAttempt = try workflow.start(cancelled)
        try workflow.cancel(project: cancelled.project, goal: cancelled.goal)
        let interruptedAttempt = try workflow.start(active)
        try workflow.save(to: url)
        let evidence = try Data(contentsOf: url)
        let equivalent = WorkflowPlan(maxParallel: input.maxParallel, scopes: Array(input.scopes.reversed()))

        let fromURL = try Workflow.restore(from: url, matching: equivalent)
        var restored = try Workflow.restore(checkpointData: evidence, matching: equivalent)
        XCTAssertEqual(restored.states, fromURL.states)
        XCTAssertEqual(try restored.explain(), try fromURL.explain())
        XCTAssertEqual(restored.attempt(for: parsed), completedAttempt)
        XCTAssertEqual(restored.attempt(for: active), interruptedAttempt)
        XCTAssertNil(restored.attempt(for: cancelled))
        XCTAssertFalse(try restored.integrate(completedAttempt))
        XCTAssertThrowsError(try restored.integrate(interruptedAttempt)) {
            XCTAssertEqual($0 as? WorkflowStateError, .staleAttempt(active))
        }
        XCTAssertThrowsError(try restored.integrate(cancelledAttempt)) {
            XCTAssertEqual($0 as? WorkflowStateError, .staleAttempt(cancelled))
        }

        let report = try restored.explain()
        XCTAssertEqual(report.jobs, [independent])
        XCTAssertEqual(report.occupied, 1)
        XCTAssertEqual(report.availableSlots, 1)
        XCTAssertEqual(report.decisions.first { $0.id == active }?.reason, .needsReview)
        XCTAssertEqual(report.decisions.first { $0.id == waiting }?.reason, .scopeReview)
        XCTAssertEqual(report.decisions.first { $0.id == parsed }?.reason, .integrated)
        XCTAssertEqual(report.decisions.first { $0.id == cancelled }?.reason, .cancelled)
        XCTAssertEqual(try Data(contentsOf: url), evidence)
    }

    func testValidationOrderAndPlanMismatch() throws {
        let url = try checkpointURL()
        let invalidPlan = plan(limit: 0)
        let malformed = Data([0xff])
        try malformed.write(to: url)
        XCTAssertThrowsError(try Workflow.restore(checkpointData: malformed, matching: invalidPlan)) {
            XCTAssertEqual($0 as? WorkflowValidationError, .invalidParallelLimit(0))
        }
        XCTAssertThrowsError(try Workflow.restore(from: url, matching: invalidPlan)) {
            XCTAssertEqual($0 as? WorkflowValidationError, .invalidParallelLimit(0))
        }
        let input = plan()
        try Workflow(plan: input).save(to: url)
        let evidence = try Data(contentsOf: url)
        XCTAssertThrowsError(try Workflow.restore(checkpointData: evidence, matching: plan(limit: 1))) {
            XCTAssertEqual($0 as? WorkflowStateError, .planMismatch)
        }
        XCTAssertThrowsError(try Workflow.restore(from: url, matching: plan(limit: 1))) {
            XCTAssertEqual($0 as? WorkflowStateError, .planMismatch)
        }
    }

    func testStrictDecoderRejectsMalformedBytesAndRepeatedKeys() throws {
        let url = try checkpointURL()
        let input = plan()
        let cases: [(Data, StrictJSON.Issue)] = [
            (Data([0xff]), .invalidUTF8),
            (Data("{".utf8), .syntax(offset: 1)),
            (Data(#"{"version":1,"\u0076ersion":1}"#.utf8), .duplicateMember(offset: 13))
        ]
        for (evidence, expected) in cases {
            try evidence.write(to: url)
            XCTAssertThrowsError(try Workflow.restore(checkpointData: evidence, matching: input)) {
                XCTAssertEqual($0 as? StrictJSON.Issue, expected)
            }
            XCTAssertThrowsError(try Workflow.restore(from: url, matching: input)) {
                XCTAssertEqual($0 as? StrictJSON.Issue, expected)
            }
            XCTAssertEqual(try Data(contentsOf: url), evidence)
        }
    }

    func testInvalidAttemptAndHistoryMatchURL() throws {
        let url = try checkpointURL()
        let input = plan()
        var workflow = try Workflow(plan: input)
        let attempt = try workflow.start(parsed)
        try workflow.save(to: url)
        let saved = try Data(contentsOf: url)
        let baseline = try XCTUnwrap(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let jobs = try XCTUnwrap(baseline["jobs"] as? [[String: Any]])
        let index = try XCTUnwrap(jobs.firstIndex {
            ($0["id"] as? [String: String])?["task"] == active.task
        })
        let cases = [
            (attempt.token, WorkflowStateError.invalidCheckpoint("Missing or duplicate attempt token.")),
            (UUID(), WorkflowStateError.invalidCheckpoint("A job advanced before its dependencies or wave."))
        ]
        for (receipt, expected) in cases {
            var damaged = baseline
            var alteredJobs = jobs
            alteredJobs[index]["state"] = "running"
            alteredJobs[index]["token"] = receipt.uuidString
            damaged["jobs"] = alteredJobs
            let evidence = try JSONSerialization.data(withJSONObject: damaged)
            try evidence.write(to: url)
            XCTAssertThrowsError(try Workflow.restore(checkpointData: evidence, matching: input)) {
                XCTAssertEqual($0 as? WorkflowStateError, expected)
            }
            XCTAssertThrowsError(try Workflow.restore(from: url, matching: input)) {
                XCTAssertEqual($0 as? WorkflowStateError, expected)
            }
            XCTAssertEqual(try Data(contentsOf: url), evidence)
        }
    }
}
