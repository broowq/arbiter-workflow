import ArbiterWorkflow
import Foundation
import XCTest

final class AdmissionTests: XCTestCase {
    private func id(_ task: String, project: String = "compiler", goal: String = "release") -> JobID {
        JobID(project: project, goal: goal, task: task)
    }

    private func plan(_ tasks: [WorkflowTask], limit: Int = 2) -> WorkflowPlan {
        WorkflowPlan(maxParallel: limit, scopes: [.init(project: "compiler", goal: "release", tasks: tasks)])
    }

    private func decision(_ report: AdmissionReport, _ id: JobID) throws -> JobDecision {
        try XCTUnwrap(report.decisions.first { $0.id == id })
    }

    private func assertBatch(_ report: AdmissionReport, for workflow: Workflow,
                             _ expected: [JobID], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(report.jobs, expected, file: file, line: line)
        XCTAssertEqual(try workflow.nextJobs(), expected, file: file, line: line)
        XCTAssertEqual(report.decisions.filter { $0.reason == .selected }.map(\.id),
                       expected, file: file, line: line)
    }

    func testPipelineExplainsJoinUntilBothDependenciesIntegrate() throws {
        var flow = try Workflow(plan: plan([
            .init(id: "parse", priority: 80),
            .init(id: "lint", dependencies: ["parse"], priority: 40),
            .init(id: "test", dependencies: ["parse"], priority: 60),
            .init(id: "package", dependencies: ["test", "lint"], priority: 100)
        ]))
        let initialStates = flow.states
        let first = try flow.explain()
        XCTAssertTrue(first.dryRun)
        XCTAssertEqual(first.maxParallel, 2)
        XCTAssertEqual(first.occupied, 0)
        XCTAssertEqual(first.availableSlots, 2)
        XCTAssertEqual(first.decisions.map(\.id), ["package", "parse", "test", "lint"].map { id($0) })
        try assertBatch(first, for: flow, [id("parse")])
        XCTAssertEqual(try decision(first, id("package")).waitingOn, ["lint", "test"])
        XCTAssertEqual(flow.states, initialStates)

        let parse = try flow.start(id("parse"))
        let started = try flow.explain()
        XCTAssertEqual(started.occupied, 1)
        XCTAssertEqual(started.availableSlots, 1)
        XCTAssertEqual(try decision(started, id("parse")).reason, .running)
        XCTAssertEqual(try decision(started, id("test")).reason, .waitingForDependencies)
        XCTAssertTrue(try flow.integrate(parse))
        try assertBatch(flow.explain(), for: flow, [id("test"), id("lint")])

        let test = try flow.start(id("test"))
        let lint = try flow.start(id("lint"))
        XCTAssertTrue(try flow.integrate(test))
        let waiting = try flow.explain()
        XCTAssertEqual(try decision(waiting, id("package")).reason, .waitingForDependencies)
        XCTAssertEqual(try decision(waiting, id("package")).unmetCount, 1)
        XCTAssertEqual(try decision(waiting, id("package")).waitingOn, ["lint"])
        XCTAssertEqual(try decision(waiting, id("test")).reason, .integrated)
        try assertBatch(waiting, for: flow, [])

        XCTAssertTrue(try flow.integrate(lint))
        let ready = try flow.explain()
        try assertBatch(ready, for: flow, [id("package")])
        XCTAssertEqual(try decision(ready, id("package")).rank, 1)
        XCTAssertNil(try decision(ready, id("package")).waitingOn)
    }

    func testPrimaryReasonPrecedenceAndDecisionJSONShape() throws {
        let input = plan([.init(id: "base", wave: 2), .init(id: "free", wave: 2),
                          .init(id: "dependent", dependencies: ["base"], wave: 3)])
        let base = id("base"), free = id("free"), dependent = id("dependent")
        var states: [JobID: TaskState] = [base: .queued, free: .queued, dependent: .queued]
        let waiting = try WorkflowRules.explain(in: input, states: states)
        let waveDecision = try decision(waiting, dependent)
        XCTAssertEqual(waveDecision.reason, .waitingForWave)
        XCTAssertEqual(waveDecision.blockingWave, 2)
        XCTAssertNil(waveDecision.unmetCount)
        XCTAssertNil(waveDecision.waitingOn)
        XCTAssertNil(waveDecision.rank)

        states[base] = .needsReview
        let review = try WorkflowRules.explain(in: input, states: states)
        XCTAssertEqual(try decision(review, base).reason, .needsReview)
        XCTAssertEqual(try decision(review, dependent).reason, .scopeReview)
        XCTAssertEqual(try decision(review, free).reason, .scopeReview)
        XCTAssertTrue(review.jobs.isEmpty)
        let data = try JSONEncoder().encode(review)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["dryRun", "maxParallel", "occupied", "availableSlots", "jobs", "decisions"])
        let rows = try XCTUnwrap(json["decisions"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 3)
        for row in rows {
            XCTAssertEqual(Set(row.keys), ["id", "state", "priority", "wave", "reason"])
        }
    }

    func testDependencyPreviewIsSortedAndBoundedWithExactCount() throws {
        let target = WorkflowTask(id: "join", dependencies: ["zeta", "delta", "beta", "alpha", "gamma", "done"])
        let tasks = [target] + target.dependencies.map { WorkflowTask(id: $0) }
        var states = Dictionary(uniqueKeysWithValues: tasks.map { (id($0.id), TaskState.queued) })
        states[id("done")] = .integrated
        let report = try WorkflowRules.explain(in: plan(tasks), states: states)
        let blocked = try decision(report, id("join"))
        XCTAssertEqual(blocked.reason, .waitingForDependencies)
        XCTAssertEqual(blocked.waitingOn, ["alpha", "beta", "delta"])
        XCTAssertEqual(blocked.unmetCount, 5)
        XCTAssertNil(blocked.rank)
        let data = try JSONEncoder().encode(blocked)
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(row.keys), ["id", "state", "priority", "wave", "reason", "unmetCount", "waitingOn"])
    }

    func testPriorityAndNamespacedTiesGiveStableRanksAndEncoding() throws {
        let tasks = [WorkflowTask(id: "same"), WorkflowTask(id: "urgent", priority: 90)]
        let first = WorkflowScope(project: "a", goal: "x", tasks: tasks)
        let second = WorkflowScope(project: "a", goal: "y", tasks: tasks)
        let third = WorkflowScope(project: "z", goal: "x", tasks: tasks)
        let original = WorkflowPlan(maxParallel: 4, scopes: [third, second, first])
        let permuted = WorkflowPlan(maxParallel: 4, scopes: [first, second, third].map {
            .init(project: $0.project, goal: $0.goal, tasks: Array($0.tasks.reversed()))
        })
        let flow = try Workflow(plan: original)
        let equivalent = try Workflow(plan: permuted)
        let expected = [id("urgent", project: "a", goal: "x"), id("urgent", project: "a", goal: "y"),
                        id("urgent", project: "z", goal: "x"), id("same", project: "a", goal: "x")]
        let report = try flow.explain()
        try assertBatch(report, for: flow, expected)
        XCTAssertEqual(report.decisions.map(\.rank), (1...6).map { Optional($0) })
        XCTAssertEqual(try decision(report, id("same", project: "a", goal: "y")).reason, .priorityCutoff)
        XCTAssertEqual(try decision(report, id("same", project: "z", goal: "x")).reason, .priorityCutoff)
        let permutedReport = try equivalent.explain()
        XCTAssertEqual(report, permutedReport)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(report), try encoder.encode(permutedReport))
    }

    func testCapacityAndTerminalReasonsAcrossScopes() throws {
        let input = WorkflowPlan(maxParallel: 1, scopes: [
            .init(project: "compiler", goal: "release", tasks: [
                .init(id: "base"), .init(id: "delivery", dependencies: ["base"])
            ]),
            .init(project: "other", goal: "release", tasks: [.init(id: "base", priority: 100), .init(id: "delivery")])
        ])
        var flow = try Workflow(plan: input)
        let other = id("base", project: "other")
        let occupied = try flow.start(other)
        let full = try flow.explain()
        XCTAssertEqual(full.availableSlots, 0)
        XCTAssertEqual(full.occupied, 1)
        XCTAssertEqual(try decision(full, other).reason, .running)
        XCTAssertEqual(try decision(full, id("base")).reason, .capacity)
        XCTAssertEqual(try decision(full, id("base")).rank, 1)
        XCTAssertEqual(try decision(full, id("delivery", project: "other")).rank, 2)
        XCTAssertEqual(try decision(full, id("delivery")).reason, .waitingForDependencies)
        try assertBatch(full, for: flow, [])

        XCTAssertTrue(try flow.integrate(occupied))
        try flow.cancel(project: "other", goal: "release")
        let cancelled = try flow.explain()
        XCTAssertEqual(try decision(cancelled, other).reason, .integrated)
        XCTAssertEqual(try decision(cancelled, id("delivery", project: "other")).reason, .cancelled)
        try assertBatch(cancelled, for: flow, [id("base")])
    }

    func testRestoredReviewExplainsWithoutMutatingCheckpointOrAttempts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let checkpoint = root.appendingPathComponent("checkpoint.json")
        let input = plan([.init(id: "base"), .init(id: "next", dependencies: ["base"])])
        var flow = try Workflow(plan: input)
        let base = id("base"), next = id("next")
        let oldAttempt = try flow.start(base)
        try flow.save(to: checkpoint)
        let bytes = try Data(contentsOf: checkpoint)
        var restored = try Workflow.restore(from: checkpoint, matching: input)
        let before = restored.states
        let report = try restored.explain()
        XCTAssertEqual(report, try restored.explain())
        XCTAssertEqual(report.occupied, 1)
        XCTAssertEqual(try decision(report, base).reason, .needsReview)
        XCTAssertEqual(try decision(report, next).reason, .scopeReview)
        try assertBatch(report, for: restored, [])
        XCTAssertEqual(restored.states, before)
        XCTAssertEqual(try Data(contentsOf: checkpoint), bytes)

        try restored.resolve(base, as: .retry)
        try assertBatch(restored.explain(), for: restored, [base])
        let retry = try restored.start(base)
        XCTAssertThrowsError(try restored.integrate(oldAttempt)) {
            XCTAssertEqual($0 as? WorkflowStateError, .staleAttempt(base))
        }
        XCTAssertTrue(try restored.integrate(retry))
        try assertBatch(restored.explain(), for: restored, [next])
    }

    func testInvalidPlansAndStateMapsPreserveExistingErrors() throws {
        let a = id("a"), b = id("b")
        let valid = plan([.init(id: "a"), .init(id: "b")], limit: 1)
        let cycle = plan([.init(id: "a", dependencies: ["b"]), .init(id: "b", dependencies: ["a"])])
        for (input, states, expected) in [(cycle, [a: TaskState.queued], WorkflowValidationError.cycle(project: "compiler", goal: "release")),
                                         (valid, [a: .queued], .stateSetMismatch),
                                         (valid, [a: .queued, b: .queued, id("extra"): .queued], .stateSetMismatch)] {
            XCTAssertThrowsError(try WorkflowRules.explain(in: input, states: states)) {
                XCTAssertEqual($0 as? WorkflowValidationError, expected)
            }
            XCTAssertThrowsError(try WorkflowRules.nextJobs(in: input, states: states)) {
                XCTAssertEqual($0 as? WorkflowValidationError, expected)
            }
        }
        let invalidStates: [([JobID: TaskState], WorkflowStateMapError)] = [
            ([a: .running, b: .running], .parallelLimitExceeded(occupied: 2, limit: 1)),
            ([a: .cancelled, b: .queued], .mixedCancellation(project: "compiler", goal: "release")),
            ([a: .running, b: .needsReview], .runningDuringReview(project: "compiler", goal: "release"))
        ]
        for (states, expected) in invalidStates {
            XCTAssertThrowsError(try WorkflowRules.explain(in: valid, states: states)) {
                XCTAssertEqual($0 as? WorkflowStateMapError, expected)
            }
            XCTAssertThrowsError(try WorkflowRules.nextJobs(in: valid, states: states)) {
                XCTAssertEqual($0 as? WorkflowStateMapError, expected)
            }
        }
    }

    func testReportAtTaskLimitAndValidationAboveIt() throws {
        let longProject = String(repeating: "p", count: 128)
        let longGoal = String(repeating: "g", count: 128)
        let prefix = String(repeating: "t", count: 123)
        let tasks = (0..<10_000).map { index in
            WorkflowTask(id: prefix + String(index), priority: index % 100)
        }
        let scope = WorkflowScope(project: longProject, goal: longGoal, tasks: tasks)
        let flow = try Workflow(plan: WorkflowPlan(maxParallel: 64, scopes: [scope]))
        let report = try flow.explain()
        XCTAssertEqual(report.decisions.count, 10_000)
        XCTAssertEqual(report.jobs.count, 64)
        XCTAssertEqual(report.decisions.last?.rank, 10_000)
        try assertBatch(report, for: flow, flow.nextJobs())
        XCTAssertLessThan(try JSONEncoder().encode(report).count + 1, 16 * 1024 * 1024)

        let excessiveScope = WorkflowScope(project: longProject, goal: longGoal,
                                           tasks: tasks + [.init(id: "extra")])
        let excessive = WorkflowPlan(maxParallel: 64, scopes: [excessiveScope])
        XCTAssertThrowsError(try WorkflowRules.explain(in: excessive, states: [:])) {
            XCTAssertEqual($0 as? WorkflowValidationError, .tooManyTasks)
        }
    }
}
