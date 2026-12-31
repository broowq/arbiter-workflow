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
        XCTAssertTrue(try WorkflowRules.nextJobs(in: workflow, states: states).isEmpty)
        states[job("first")] = .integrated
        XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), [job("dependent")])
        states[job("dependent")] = .cancelled
        XCTAssertEqual(try WorkflowRules.nextJobs(in: workflow, states: states), [job("next")])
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
