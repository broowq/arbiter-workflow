import Foundation

/// A task identity within a project and workflow goal.
public struct JobID: Codable, Hashable, Comparable, Sendable {
    public let project: String
    public let goal: String
    public let task: String

    public init(project: String, goal: String, task: String) {
        self.project = project
        self.goal = goal
        self.task = task
    }

    public init(from decoder: Decoder) throws {
        let fields = try StrictFields(decoder, allowed: ["project", "goal", "task"])
        self.init(
            project: try fields.required("project"),
            goal: try fields.required("goal"),
            task: try fields.required("task")
        )
    }

    public static func < (lhs: JobID, rhs: JobID) -> Bool {
        (lhs.project, lhs.goal, lhs.task) < (rhs.project, rhs.goal, rhs.task)
    }
}

public enum TaskState: String, Codable, Equatable, Sendable {
    case queued
    case running
    case needsReview
    case integrated
    case cancelled
}

public struct WorkflowTask: Codable, Equatable, Sendable {
    public let id: String
    public let dependencies: [String]
    public let priority: Int
    public let wave: Int

    public init(id: String, dependencies: [String] = [], priority: Int = 0, wave: Int = 0) {
        self.id = id
        self.dependencies = dependencies
        self.priority = priority
        self.wave = wave
    }

    public init(from decoder: Decoder) throws {
        let fields = try StrictFields(decoder, allowed: ["id", "dependencies", "priority", "wave"])
        self.init(
            id: try fields.required("id"),
            dependencies: try fields.value("dependencies", default: []),
            priority: try fields.value("priority", default: 0),
            wave: try fields.value("wave", default: 0)
        )
    }
}

public struct WorkflowScope: Codable, Equatable, Sendable {
    public let project: String
    public let goal: String
    public let tasks: [WorkflowTask]

    public init(project: String, goal: String, tasks: [WorkflowTask]) {
        self.project = project
        self.goal = goal
        self.tasks = tasks
    }

    public init(from decoder: Decoder) throws {
        let fields = try StrictFields(decoder, allowed: ["project", "goal", "tasks"])
        self.init(
            project: try fields.required("project"),
            goal: try fields.required("goal"),
            tasks: try fields.required("tasks")
        )
    }

    func job(_ task: String) -> JobID {
        JobID(project: project, goal: goal, task: task)
    }
}

public struct WorkflowPlan: Codable, Equatable, Sendable {
    public let version: Int
    public let maxParallel: Int
    public let scopes: [WorkflowScope]

    public init(version: Int = 1, maxParallel: Int, scopes: [WorkflowScope]) {
        self.version = version
        self.maxParallel = maxParallel
        self.scopes = scopes
    }

    public init(from decoder: Decoder) throws {
        let fields = try StrictFields(decoder, allowed: ["version", "maxParallel", "scopes"])
        self.init(
            version: try fields.required("version"),
            maxParallel: try fields.required("maxParallel"),
            scopes: try fields.required("scopes")
        )
    }
}

private struct Field: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private struct StrictFields {
    let container: KeyedDecodingContainer<Field>

    init(_ decoder: Decoder, allowed: Set<String>) throws {
        container = try decoder.container(keyedBy: Field.self)
        if let key = container.allKeys.map(\.stringValue).sorted().first(where: { !allowed.contains($0) }) {
            throw DecodingError.dataCorrupted(.init(
                codingPath: container.codingPath,
                debugDescription: "Unknown field '\(key)'."
            ))
        }
    }

    func required<Value: Decodable>(_ name: String) throws -> Value {
        try container.decode(Value.self, forKey: Field(stringValue: name))
    }

    func value<Value: Decodable>(_ name: String, default fallback: Value) throws -> Value {
        if container.contains(Field(stringValue: name)) {
            return try required(name)
        }
        return fallback
    }
}

public enum WorkflowValidationError: LocalizedError, Equatable, Sendable {
    case unsupportedVersion(Int)
    case invalidParallelLimit(Int)
    case emptyPlan
    case emptyScope(project: String, goal: String)
    case tooManyTasks
    case invalidIdentifier(field: String)
    case duplicateScope(project: String, goal: String)
    case duplicateTask(JobID)
    case invalidPriority(JobID, Int)
    case invalidWave(JobID, Int)
    case duplicateDependency(JobID, String)
    case unknownDependency(JobID, String)
    case laterWaveDependency(JobID, String)
    case cycle(project: String, goal: String)
    case stateSetMismatch

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): return "Unsupported workflow version \(version). Expected version 1."
        case .invalidParallelLimit(let limit): return "Parallel limit \(limit) must be between 1 and 64."
        case .emptyPlan: return "The workflow must include at least one scope."
        case .emptyScope(let project, let goal): return "Scope '\(project)/\(goal)' must include at least one task."
        case .tooManyTasks: return "The workflow may include at most 10,000 tasks."
        case .invalidIdentifier(let field): return "The \(field) identifier must have 1–128 ASCII letters, digits, periods, underscores, or hyphens."
        case .duplicateScope(let project, let goal): return "Duplicate scope '\(project)/\(goal)'."
        case .duplicateTask(let id): return "Duplicate task '\(label(id))'."
        case .invalidPriority(let id, let value): return "Priority \(value) for '\(label(id))' must be between 0 and 100."
        case .invalidWave(let id, let value): return "Wave \(value) for '\(label(id))' must be between 0 and 10,000."
        case .duplicateDependency(let id, let dependency): return "Task '\(label(id))' repeats dependency '\(dependency)'."
        case .unknownDependency(let id, let dependency): return "Task '\(label(id))' references unknown dependency '\(dependency)' in its scope."
        case .laterWaveDependency(let id, let dependency): return "Task '\(label(id))' depends on later-wave task '\(dependency)'."
        case .cycle(let project, let goal): return "Scope '\(project)/\(goal)' contains a dependency cycle."
        case .stateSetMismatch: return "Task states must cover exactly the jobs declared in the workflow."
        }
    }

    private func label(_ id: JobID) -> String {
        "\(id.project)/\(id.goal)/\(id.task)"
    }
}

/// An inconsistency in the states of an otherwise valid workflow plan.
public enum WorkflowStateMapError: LocalizedError, Equatable, Sendable {
    case mixedCancellation(project: String, goal: String)
    case runningDuringReview(project: String, goal: String)
    case unsatisfiedDependency(job: JobID, dependency: String)
    case unfinishedEarlierWave(job: JobID, wave: Int)
    case parallelLimitExceeded(occupied: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case let .mixedCancellation(project, goal):
            return "Scope '\(project)/\(goal)' mixes cancelled jobs with queued, running, or unresolved jobs."
        case let .runningDuringReview(project, goal):
            return "Scope '\(project)/\(goal)' contains both running jobs and jobs awaiting review."
        case let .unsatisfiedDependency(job, dependency):
            return "Job '\(label(job))' advanced before prerequisite '\(dependency)' was integrated."
        case let .unfinishedEarlierWave(job, wave):
            return "Job '\(label(job))' advanced before all jobs in wave \(wave) were integrated."
        case let .parallelLimitExceeded(occupied, limit):
            return "\(occupied) running or unresolved jobs exceed the parallel limit of \(limit)."
        }
    }

    private func label(_ id: JobID) -> String {
        "\(id.project)/\(id.goal)/\(id.task)"
    }
}

public enum WorkflowRules {
    public static func validate(_ plan: WorkflowPlan) throws {
        guard plan.version == 1 else { throw WorkflowValidationError.unsupportedVersion(plan.version) }
        guard (1...64).contains(plan.maxParallel) else {
            throw WorkflowValidationError.invalidParallelLimit(plan.maxParallel)
        }
        guard !plan.scopes.isEmpty else { throw WorkflowValidationError.emptyPlan }

        var scopeKeys: Set<ScopeKey> = []
        var remaining = 10_000
        for scope in plan.scopes {
            try validateIdentifier(scope.project, field: "project")
            try validateIdentifier(scope.goal, field: "goal")
            guard scopeKeys.insert(ScopeKey(project: scope.project, goal: scope.goal)).inserted else {
                throw WorkflowValidationError.duplicateScope(project: scope.project, goal: scope.goal)
            }
            guard !scope.tasks.isEmpty else {
                throw WorkflowValidationError.emptyScope(project: scope.project, goal: scope.goal)
            }
            guard scope.tasks.count <= remaining else { throw WorkflowValidationError.tooManyTasks }
            remaining -= scope.tasks.count
            try validateScope(scope)
        }
    }

    /// Lists the queued jobs that can be admitted together under the current global limit.
    /// Throws a WorkflowStateMapError when the given job states contradict workflow history.
    public static func nextJobs(in plan: WorkflowPlan, states: [JobID: TaskState]) throws -> [JobID] {
        try validate(plan)
        let expected = Set(plan.scopes.flatMap { scope in scope.tasks.map { scope.job($0.id) } })
        guard expected == Set(states.keys) else { throw WorkflowValidationError.stateSetMismatch }

        let occupied = try validateHistory(in: plan, states: states)
        let capacity = plan.maxParallel - occupied
        guard capacity > 0 else { return [] }

        var candidates: [(id: JobID, priority: Int)] = []
        for scope in plan.scopes {
            guard !scope.tasks.contains(where: { states[scope.job($0.id)] == .needsReview }) else { continue }
            let unfinished = scope.tasks.filter {
                let state = states[scope.job($0.id)]
                return state != .integrated && state != .cancelled
            }
            guard let currentWave = unfinished.map(\.wave).min() else { continue }
            for task in unfinished where task.wave == currentWave {
                let id = scope.job(task.id)
                if states[id] == .queued && task.dependencies.allSatisfy({ states[scope.job($0)] == .integrated }) {
                    candidates.append((id, task.priority))
                }
            }
        }
        candidates.sort { lhs, rhs in
            lhs.priority == rhs.priority ? lhs.id < rhs.id : lhs.priority > rhs.priority
        }
        return candidates.prefix(capacity).map(\.id)
    }

    /// Checks the history of a validated plan with complete job coverage.
    /// Returns the number of slots reserved by running and unresolved jobs.
    static func validateHistory(in plan: WorkflowPlan, states: [JobID: TaskState]) throws -> Int {
        var occupied = 0
        for scope in plan.scopes {
            var earliestUnintegratedWave: Int?
            var hasCancellation = false
            var hasUnfinished = false
            var running = 0
            var reviewing = 0
            for task in scope.tasks {
                guard let state = states[scope.job(task.id)] else {
                    throw WorkflowValidationError.stateSetMismatch
                }
                if state != .integrated {
                    earliestUnintegratedWave = min(earliestUnintegratedWave ?? task.wave, task.wave)
                    if state == .cancelled {
                        hasCancellation = true
                    } else {
                        hasUnfinished = true
                    }
                }
                if state == .running { running += 1 }
                if state == .needsReview { reviewing += 1 }
            }
            if hasCancellation && hasUnfinished {
                throw WorkflowStateMapError.mixedCancellation(project: scope.project, goal: scope.goal)
            }
            if running > 0 && reviewing > 0 {
                throw WorkflowStateMapError.runningDuringReview(project: scope.project, goal: scope.goal)
            }
            occupied += running + reviewing

            for task in scope.tasks {
                let job = scope.job(task.id)
                let state = states[job]
                guard state == .integrated || state == .running || state == .needsReview else { continue }
                if let dependency = task.dependencies.first(where: { states[scope.job($0)] != .integrated }) {
                    throw WorkflowStateMapError.unsatisfiedDependency(job: job, dependency: dependency)
                }
                if let wave = earliestUnintegratedWave, wave < task.wave {
                    throw WorkflowStateMapError.unfinishedEarlierWave(job: job, wave: wave)
                }
            }
        }
        guard occupied <= plan.maxParallel else {
            throw WorkflowStateMapError.parallelLimitExceeded(occupied: occupied, limit: plan.maxParallel)
        }
        return occupied
    }

    private struct ScopeKey: Hashable {
        let project: String
        let goal: String
    }

    private static func validateIdentifier(_ id: String, field: String) throws {
        let bytes = id.utf8
        guard (1...128).contains(bytes.count), bytes.allSatisfy({ byte in
            switch byte {
            case 45, 46, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }) else { throw WorkflowValidationError.invalidIdentifier(field: field) }
    }

    private static func validateScope(_ scope: WorkflowScope) throws {
        var waveByTask: [String: Int] = [:]
        for task in scope.tasks {
            try validateIdentifier(task.id, field: "task")
            let id = scope.job(task.id)
            guard waveByTask[task.id] == nil else { throw WorkflowValidationError.duplicateTask(id) }
            guard (0...100).contains(task.priority) else {
                throw WorkflowValidationError.invalidPriority(id, task.priority)
            }
            guard (0...10_000).contains(task.wave) else {
                throw WorkflowValidationError.invalidWave(id, task.wave)
            }
            waveByTask[task.id] = task.wave
        }

        var pending: [String: Int] = [:]
        var dependents: [String: [String]] = [:]
        var ready: [String] = []
        for task in scope.tasks {
            let id = scope.job(task.id)
            var seen: Set<String> = []
            for dependency in task.dependencies {
                try validateIdentifier(dependency, field: "dependency")
                guard seen.insert(dependency).inserted else {
                    throw WorkflowValidationError.duplicateDependency(id, dependency)
                }
                guard let wave = waveByTask[dependency] else {
                    throw WorkflowValidationError.unknownDependency(id, dependency)
                }
                guard wave <= task.wave else {
                    throw WorkflowValidationError.laterWaveDependency(id, dependency)
                }
                dependents[dependency, default: []].append(task.id)
            }
            pending[task.id] = seen.count
            if seen.isEmpty { ready.append(task.id) }
        }

        var visited = 0
        while let id = ready.popLast() {
            visited += 1
            for dependent in dependents[id, default: []] {
                pending[dependent, default: 0] -= 1
                if pending[dependent] == 0 { ready.append(dependent) }
            }
        }
        guard visited == scope.tasks.count else {
            throw WorkflowValidationError.cycle(project: scope.project, goal: scope.goal)
        }
    }
}
