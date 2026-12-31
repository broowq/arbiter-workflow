import Foundation
import XCTest
import ArbiterWorkflow

final class WorkflowRulesTests: XCTestCase {
    private func plan(_ tasks: [WorkflowTask], limit: Int = 2) -> WorkflowPlan {
        WorkflowPlan(maxParallel: limit, scopes: [.init(project: "project", goal: "goal", tasks: tasks)])
    }

    private func job(_ task: String, project: String = "project", goal: String = "goal") -> JobID {
        JobID(project: project, goal: goal, task: task)
    }

    private func expect(_ error: WorkflowValidationError, _ workflow: WorkflowPlan, line: UInt = #line) {
        XCTAssertThrowsError(try WorkflowRules.validate(workflow), line: line) {
            XCTAssertEqual($0 as? WorkflowValidationError, error, line: line)
        }
    }

    func testInvalidPlanBoundsAndIdentities() throws {
        let task = WorkflowTask(id: "build")
        expect(.unsupportedVersion(2), WorkflowPlan(version: 2, maxParallel: 2, scopes: plan([task]).scopes))
        expect(.invalidParallelLimit(0), plan([task], limit: 0))
        expect(.invalidParallelLimit(65), plan([task], limit: 65))
        expect(.emptyPlan, WorkflowPlan(maxParallel: 2, scopes: []))
        expect(.emptyScope(project: "project", goal: "goal"), plan([]))
        expect(.tooManyTasks, plan(Array(repeating: task, count: 10_001)))
        let scope = try XCTUnwrap(plan([task]).scopes.first)
        expect(.duplicateScope(project: "project", goal: "goal"), WorkflowPlan(maxParallel: 2, scopes: [scope, scope]))
        expect(.duplicateTask(job("build")), plan([task, task]))

        for id in ["", "a/b", "two words", "café", String(repeating: "a", count: 129)] {
            expect(.invalidIdentifier(field: "task"), plan([WorkflowTask(id: id)]))
        }
        let edge = WorkflowTask(id: String(repeating: "A", count: 125) + "-._", priority: 100, wave: 10_000)
        try WorkflowRules.validate(plan([edge], limit: 64))
        expect(.invalidPriority(job("build"), -1), plan([.init(id: "build", priority: -1)]))
        expect(.invalidPriority(job("build"), 101), plan([.init(id: "build", priority: 101)]))
        expect(.invalidWave(job("build"), -1), plan([.init(id: "build", wave: -1)]))
        expect(.invalidWave(job("build"), 10_001), plan([.init(id: "build", wave: 10_001)]))
    }

    func testRejectsUnknownDependencyDuplicateEdgeCycleAndLaterWave() throws {
        expect(.unknownDependency(job("a"), "missing"), plan([.init(id: "a", dependencies: ["missing"])]))
        expect(.duplicateDependency(job("a"), "b"), plan([.init(id: "a", dependencies: ["b", "b"]), .init(id: "b")]))
        expect(.cycle(project: "project", goal: "goal"), plan([.init(id: "a", dependencies: ["a"])]))
        expect(.cycle(project: "project", goal: "goal"), plan([
            .init(id: "a", dependencies: ["b"]),
            .init(id: "b", dependencies: ["c"]),
            .init(id: "c", dependencies: ["a"]),
            .init(id: "unrelated")
        ]))
        expect(.laterWaveDependency(job("a"), "b"), plan([.init(id: "a", dependencies: ["b"]), .init(id: "b", wave: 1)]))
    }

    func testLongChainAndSharedShortIDsAreValid() throws {
        let chain = (0..<9_999).map { WorkflowTask(id: "task-\($0)", dependencies: $0 == 0 ? [] : ["task-\($0 - 1)"]) }
        let other = WorkflowScope(project: "project", goal: "other", tasks: [.init(id: "task-0")])
        try WorkflowRules.validate(WorkflowPlan(maxParallel: 2, scopes: plan(chain).scopes + [other]))
        XCTAssertNotEqual(job("task-0"), job("task-0", goal: "other"))
        XCTAssertNotEqual(job("task-0"), job("task-0", project: "other"))
        XCTAssertNotEqual(job("c", project: "a", goal: "b-c"), job("c", project: "a-b", goal: "c"))
        XCTAssertEqual(try JSONDecoder().decode(JobID.self, from: JSONEncoder().encode(job("task-0"))), job("task-0"))
    }

    func testResolvesDependenciesAndWavesWithoutReleasingCancelledPrerequisites() throws {
        let workflow = plan([
            .init(id: "first"),
            .init(id: "dependent", dependencies: ["first"], priority: 100),
            .init(id: "next", wave: 1)
        ])
        var states: [JobID: TaskState] = [job("first"): .queued, job("dependent"): .queued, job("next"): .queued]
        XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), [job("first")])
        states[job("first")] = .cancelled
        XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states))
        states[job("first")] = .integrated
        XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), [job("dependent")])
        states[job("dependent")] = .cancelled
        XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states))
        states[job("dependent")] = .integrated
        XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), [job("next")])
        states[job("next")] = .cancelled
        XCTAssertTrue(try WorkflowRules.nextJobs(in: workflow, states: states).isEmpty)
    }

    func testRejectsQueuedJobInCancelledScope() {
        let workflow = WorkflowPlan(maxParallel: 2, scopes: [
            .init(project: "app", goal: "ship", tasks: [.init(id: "a"), .init(id: "b")])
        ])
        let states: [JobID: TaskState] = [
            job("a", project: "app", goal: "ship"): .cancelled,
            job("b", project: "app", goal: "ship"): .queued
        ]
        XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states))
    }

    func testRejectsRunningJobsBeyondParallelLimit() {
        let workflow = WorkflowPlan(maxParallel: 1, scopes: [
            .init(project: "app", goal: "ship", tasks: [.init(id: "a"), .init(id: "b")])
        ])
        let states: [JobID: TaskState] = [
            job("a", project: "app", goal: "ship"): .running,
            job("b", project: "app", goal: "ship"): .running
        ]
        XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states))
    }

    func testRejectsRunningOrReviewingJobsInCancelledScope() {
        let workflow = plan([.init(id: "a"), .init(id: "b")])
        for state in [TaskState.running, .needsReview] {
            let states: [JobID: TaskState] = [job("a"): .cancelled, job("b"): state]
            XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states), "\(state)")
        }
    }

    func testRejectsReviewJobsBeyondGlobalLimitAcrossScopes() {
        let workflow = WorkflowPlan(maxParallel: 1, scopes: [
            .init(project: "project", goal: "first", tasks: [.init(id: "a")]),
            .init(project: "project", goal: "second", tasks: [.init(id: "a")])
        ])
        let states: [JobID: TaskState] = [
            job("a", goal: "first"): .needsReview,
            job("a", goal: "second"): .needsReview
        ]
        XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states))
    }

    func testRejectsJobsAdvancedBeforeDependenciesEvenAtFullCapacity() {
        let workflow = plan([.init(id: "a"), .init(id: "b", dependencies: ["a"])], limit: 1)
        for state in [TaskState.integrated, .running, .needsReview] {
            let states: [JobID: TaskState] = [job("a"): .queued, job("b"): state]
            XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states), "\(state)")
        }
    }

    func testRejectsJobsAdvancedBeforeTheirWaveEvenAtFullCapacity() {
        let workflow = plan([.init(id: "a"), .init(id: "b", wave: 1)], limit: 1)
        for state in [TaskState.integrated, .running, .needsReview] {
            let states: [JobID: TaskState] = [job("a"): .queued, job("b"): state]
            XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states), "\(state)")
        }
        let cancelled: [JobID: TaskState] = [job("a"): .cancelled, job("b"): .integrated]
        XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: cancelled))
    }

    func testRejectsRunningAndReviewingInSameScopeAtFullCapacity() {
        let workflow = plan([.init(id: "a"), .init(id: "b")])
        let states: [JobID: TaskState] = [job("a"): .running, job("b"): .needsReview]
        XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states))
    }

    func testMultipleReviewsWithinCapacityOnlyBlockTheirScope() throws {
        let scopes = [
            WorkflowScope(project: "project", goal: "first", tasks: [.init(id: "a"), .init(id: "b"), .init(id: "c", priority: 100)]),
            WorkflowScope(project: "project", goal: "second", tasks: [.init(id: "a")])
        ]
        let states: [JobID: TaskState] = [
            job("a", goal: "first"): .needsReview,
            job("b", goal: "first"): .needsReview,
            job("c", goal: "first"): .queued,
            job("a", goal: "second"): .queued
        ]
        XCTAssertEqual(
            try WorkflowRules.nextJobs(in: WorkflowPlan(maxParallel: 3, scopes: scopes), states: states),
            [job("a", goal: "second")]
        )
        XCTAssertTrue(try WorkflowRules.nextJobs(in: WorkflowPlan(maxParallel: 2, scopes: scopes), states: states).isEmpty)
    }

    func testRealTransitionsKeepCompletedHistoryAndDoNotCancelOtherScope() throws {
        let input = WorkflowPlan(maxParallel: 2, scopes: [
            .init(project: "project", goal: "goal", tasks: [
                .init(id: "a"), .init(id: "b", dependencies: ["a"], wave: 1)
            ]),
            .init(project: "project", goal: "other", tasks: [.init(id: "a")])
        ])
        var workflow = try Workflow(plan: input)
        let a = job("a")
        let b = job("b")
        let other = job("a", goal: "other")

        XCTAssertEqual(try WorkflowRules.nextJobs(in: input, states: workflow.states), [a, other])
        let runningA = try workflow.start(a)
        XCTAssertEqual(try WorkflowRules.nextJobs(in: input, states: workflow.states), [other])
        try workflow.integrate(runningA)
        XCTAssertEqual(try WorkflowRules.nextJobs(in: input, states: workflow.states), [b, other])
        _ = try workflow.start(b)
        try workflow.cancel(project: "project", goal: "goal")
        XCTAssertEqual(workflow.states, [a: .integrated, b: .cancelled, other: .queued])
        XCTAssertEqual(try WorkflowRules.nextJobs(in: input, states: workflow.states), [other])
        let runningOther = try workflow.start(other)
        try workflow.integrate(runningOther)
        XCTAssertTrue(try WorkflowRules.nextJobs(in: input, states: workflow.states).isEmpty)
    }

    func testPlansReadyJobAfterLongIntegratedChain() throws {
        let tasks = (0..<10_000).map { index in
            WorkflowTask(id: "task-\(index)", dependencies: index == 0 ? [] : ["task-\(index - 1)"])
        }
        let states = Dictionary(uniqueKeysWithValues: tasks.enumerated().map { index, task in
            (job(task.id), index == tasks.count - 1 ? TaskState.queued : .integrated)
        })
        XCTAssertEqual(try WorkflowRules.nextJobs(in: plan(tasks), states: states), [job("task-9999")])
    }

    func testReviewBlocksScopeAndCountsAgainstGlobalCapacity() throws {
        let workflow = WorkflowPlan(maxParallel: 3, scopes: [
            .init(project: "project", goal: "review", tasks: [.init(id: "manual"), .init(id: "queued", priority: 100)]),
            .init(project: "project", goal: "work", tasks: [.init(id: "running"), .init(id: "backup"), .init(id: "top", priority: 10)])
        ])
        var states: [JobID: TaskState] = [
            job("manual", goal: "review"): .needsReview,
            job("queued", goal: "review"): .queued,
            job("running", goal: "work"): .running,
            job("backup", goal: "work"): .queued,
            job("top", goal: "work"): .queued
        ]
        XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), [job("top", goal: "work")])
        states[job("manual", goal: "review")] = .integrated
        XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), [job("queued", goal: "review"), job("top", goal: "work")])
        let exhausted = WorkflowPlan(maxParallel: 1, scopes: workflow.scopes)
        XCTAssertTrue(try WorkflowRules.nextJobs(in: exhausted, states: states).isEmpty)
    }

    func testPriorityAndTiesDoNotDependOnInputOrder() throws {
        let tasks: [WorkflowTask] = [.init(id: "b"), .init(id: "c", priority: 100), .init(id: "a")]
        let a = WorkflowScope(project: "a", goal: "goal", tasks: tasks)
        let z = WorkflowScope(project: "z", goal: "goal", tasks: tasks)
        let zReordered = WorkflowScope(project: "z", goal: "goal", tasks: Array(tasks.reversed()))
        let states = Dictionary(uniqueKeysWithValues: ["a", "z"].flatMap { project in
            tasks.map { (job($0.id, project: project), TaskState.queued) }
        })
        let expected = [job("c", project: "a"), job("c", project: "z"), job("a", project: "a"), job("b", project: "a")]
        for scopes in [[a, z], [zReordered, a]] {
            let workflow = WorkflowPlan(maxParallel: 4, scopes: scopes)
            XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), expected)
        }
    }

    func testStateMapRequiresEveryJobAndRejectsAnUnrelatedScope() throws {
        let workflow = plan([.init(id: "a")])
        let samples: [[JobID: TaskState]] = [
            [:],
            [job("a", goal: "unrelated"): .queued],
            [job("a"): .queued, job("b"): .running]
        ]
        for states in samples {
            XCTAssertThrowsError(try WorkflowRules.nextJobs(in: workflow, states: states)) {
                XCTAssertEqual($0 as? WorkflowValidationError, .stateSetMismatch)
            }
        }
    }

    func testJSONRoundTripAndStrictKeys() throws {
        let decoder = JSONDecoder()
        let valid = #"{"version":1,"maxParallel":2,"scopes":[{"project":"project","goal":"goal","tasks":[{"id":"build"}]}]}"#
        let workflow = try decoder.decode(WorkflowPlan.self, from: Data(valid.utf8))
        XCTAssertEqual(workflow, plan([.init(id: "build")]))
        XCTAssertEqual(try decoder.decode(WorkflowPlan.self, from: JSONEncoder().encode(workflow)), workflow)

        let invalid = [
            valid.replacingOccurrences(of: #""version":1,"#, with: ""),
            valid.replacingOccurrences(of: #""maxParallel":2,"#, with: ""),
            valid.replacingOccurrences(of: #""version":1"#, with: #""version":"1""#),
            valid.replacingOccurrences(of: #""maxParallel":2"#, with: #""maxParallel":2,"command":"forbidden""#),
            valid.replacingOccurrences(of: #""goal":"goal""#, with: #""goal":"goal","workingDirectory":"/unused""#),
            valid.replacingOccurrences(of: #""id":"build""#, with: #""id":"build","execute":true"#),
            valid.replacingOccurrences(of: #""id":"build""#, with: #""id":"build","dependencies":null"#),
            valid.replacingOccurrences(of: #""id":"build""#, with: #""id":"build","priority":null"#),
            valid.replacingOccurrences(of: #""id":"build""#, with: #""id":"build","wave":null"#)
        ]
        for body in invalid {
            XCTAssertThrowsError(try decoder.decode(WorkflowPlan.self, from: Data(body.utf8)), body)
        }
        let extraID = #"{"project":"project","goal":"goal","task":"build","scope":"extra"}"#
        XCTAssertThrowsError(try decoder.decode(JobID.self, from: Data(extraID.utf8)))
    }
}
