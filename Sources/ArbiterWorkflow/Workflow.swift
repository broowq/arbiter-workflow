import Foundation

/// A workflow owned by one writer. The caller performs work and saves checkpoints explicitly.
public struct Workflow: Sendable {
    public struct Attempt: Equatable, Sendable {
        public let jobID: JobID
        public let token: UUID

        fileprivate init(jobID: JobID, token: UUID) {
            self.jobID = jobID
            self.token = token
        }
    }

    public enum Resolution: Sendable {
        case integrated
        case retry
    }

    public let plan: WorkflowPlan
    public private(set) var states: [JobID: TaskState]
    private var tokens: [JobID: UUID] = [:]

    public init(plan: WorkflowPlan) throws {
        try WorkflowRules.validate(plan)
        self.plan = plan
        self.states = [:]
        for scope in plan.scopes {
            for task in scope.tasks {
                states[JobID(project: scope.project, goal: scope.goal, task: task.id)] = .queued
            }
        }
    }

    public func nextJobs() throws -> [JobID] {
        try WorkflowRules.nextJobs(in: plan, states: states)
    }

    /// Returns the recorded attempt, including receipts for completed jobs.
    public func attempt(for id: JobID) -> Attempt? {
        tokens[id].map { Attempt(jobID: id, token: $0) }
    }

    /// Starts a job from the current deterministic admission batch.
    @discardableResult
    public mutating func start(_ id: JobID) throws -> Attempt {
        guard states[id] != nil else { throw WorkflowStateError.unknownJob(id) }
        guard try nextJobs().contains(id) else { throw WorkflowStateError.notReady(id) }
        let attempt = Attempt(jobID: id, token: UUID())
        states[id] = .running
        tokens[id] = attempt.token
        return attempt
    }

    /// Records a successful integration. A replay of that success returns false.
    @discardableResult
    public mutating func integrate(_ attempt: Attempt) throws -> Bool {
        let id = attempt.jobID
        guard tokens[id] == attempt.token else { throw WorkflowStateError.staleAttempt(id) }
        if states[id] == .integrated { return false }
        guard states[id] == .running else { throw WorkflowStateError.staleAttempt(id) }
        states[id] = .integrated
        return true
    }

    /// Cancels queued and running jobs owned by this scope and invalidates their attempts.
    public mutating func cancel(project: String, goal: String) throws {
        guard let scope = plan.scopes.first(where: { $0.project == project && $0.goal == goal }) else {
            throw WorkflowStateError.unknownScope(project: project, goal: goal)
        }
        let ids = scope.tasks.map { JobID(project: project, goal: goal, task: $0.id) }
        if let interrupted = ids.sorted().first(where: { states[$0] == .needsReview }) {
            throw WorkflowStateError.unresolvedJob(interrupted)
        }
        for id in ids {
            guard states[id] == .queued || states[id] == .running else { continue }
            states[id] = .cancelled
            tokens.removeValue(forKey: id)
        }
    }

    /// Records the caller's reconciliation decision for an interrupted job.
    public mutating func resolve(_ id: JobID, as resolution: Resolution) throws {
        guard states[id] != nil else { throw WorkflowStateError.unknownJob(id) }
        guard states[id] == .needsReview else { throw WorkflowStateError.reviewRequired(id) }
        switch resolution {
        case .integrated:
            states[id] = .integrated
        case .retry:
            tokens.removeValue(forKey: id)
            states[id] = .queued
        }
    }

    /// Atomically replaces a checkpoint at a trusted local file URL.
    public func save(to url: URL) throws {
        try Self.requireLocalFile(url, allowMissing: true)
        let jobs = states.map { CheckpointJob(id: $0.key, state: $0.value, token: tokens[$0.key]) }
            .sorted { $0.id < $1.id }
        let checkpoint = Checkpoint(version: 1, plan: Self.ordered(plan), jobs: jobs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(checkpoint).write(to: url, options: .atomic)
    }

    /// Validates a checkpoint and requires review of all interrupted attempts.
    public static func restore(from url: URL, matching plan: WorkflowPlan) throws -> Workflow {
        try requireLocalFile(url, allowMissing: false)
        var workflow = try Workflow(plan: plan)
        let checkpoint = try StrictJSON.decode(Checkpoint.self, from: Data(contentsOf: url))
        guard checkpoint.version == 1 else {
            throw WorkflowStateError.unsupportedCheckpoint(checkpoint.version)
        }
        guard ordered(checkpoint.plan) == ordered(plan) else {
            throw WorkflowStateError.planMismatch
        }
        var records: [JobID: CheckpointJob] = [:]
        var uniqueTokens = Set<UUID>()
        for job in checkpoint.jobs {
            guard workflow.states[job.id] != nil,
                  records.updateValue(job, forKey: job.id) == nil else {
                throw WorkflowStateError.invalidCheckpoint("Unexpected or duplicate job \(label(job.id)).")
            }
            if [.running, .needsReview, .integrated].contains(job.state) {
                guard let token = job.token, uniqueTokens.insert(token).inserted else {
                    throw WorkflowStateError.invalidCheckpoint("Missing or duplicate attempt token.")
                }
            } else if job.token != nil {
                throw WorkflowStateError.invalidCheckpoint("Unexpected attempt token.")
            }
        }
        guard records.count == workflow.states.count else {
            throw WorkflowStateError.invalidCheckpoint("Checkpoint is missing job records.")
        }
        try checkHistory(records, against: plan)
        for job in records.values {
            workflow.states[job.id] = job.state == .running ? .needsReview : job.state
            workflow.tokens[job.id] = job.token
        }
        return workflow
    }

    private static func checkHistory(_ records: [JobID: CheckpointJob], against plan: WorkflowPlan) throws {
        var occupied = 0
        for scope in plan.scopes {
            func state(of task: String) -> TaskState {
                records[JobID(project: scope.project, goal: scope.goal, task: task)]!.state
            }
            var earliestUnintegratedWave: Int?
            var hasUnfinished = false
            var hasCancellation = false
            var running = 0
            var reviewing = 0
            for task in scope.tasks {
                let current = state(of: task.id)
                if current != .integrated {
                    earliestUnintegratedWave = min(earliestUnintegratedWave ?? task.wave, task.wave)
                    if current == .cancelled { hasCancellation = true }
                    else { hasUnfinished = true }
                }
                if current == .running { running += 1 }
                if current == .needsReview { reviewing += 1 }
            }
            if hasCancellation && hasUnfinished {
                throw WorkflowStateError.invalidCheckpoint("A cancelled scope contains unfinished jobs.")
            }
            guard running == 0 || reviewing == 0 else {
                throw WorkflowStateError.invalidCheckpoint("A scope with unresolved jobs cannot admit work.")
            }
            occupied += running + reviewing
            for task in scope.tasks {
                let current = state(of: task.id)
                guard current != .queued && current != .cancelled else { continue }
                guard task.dependencies.allSatisfy({ state(of: $0) == .integrated }),
                      earliestUnintegratedWave.map({ task.wave <= $0 }) ?? true else {
                    throw WorkflowStateError.invalidCheckpoint("A job advanced before its dependencies or wave.")
                }
            }
        }
        guard occupied <= plan.maxParallel else {
            throw WorkflowStateError.invalidCheckpoint("Parallelism limit exceeded.")
        }
    }

    private static func ordered(_ plan: WorkflowPlan) -> WorkflowPlan {
        let scopes = plan.scopes.sorted { ($0.project, $0.goal) < ($1.project, $1.goal) }.map { scope in
            let tasks = scope.tasks.sorted { $0.id < $1.id }.map { task in
                WorkflowTask(id: task.id, dependencies: task.dependencies.sorted(), priority: task.priority, wave: task.wave)
            }
            return WorkflowScope(project: scope.project, goal: scope.goal, tasks: tasks)
        }
        return WorkflowPlan(version: plan.version, maxParallel: plan.maxParallel, scopes: scopes)
    }

    private static func requireLocalFile(_ url: URL, allowMissing: Bool) throws {
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost" else {
            throw WorkflowStateError.localFileRequired
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where allowMissing &&
            (error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile) {
            return
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw WorkflowStateError.localFileRequired
        }
    }
}

public enum WorkflowStateError: LocalizedError, Equatable, Sendable {
    case unknownScope(project: String, goal: String)
    case unknownJob(JobID)
    case notReady(JobID)
    case staleAttempt(JobID)
    case reviewRequired(JobID)
    case unresolvedJob(JobID)
    case localFileRequired
    case unsupportedCheckpoint(Int)
    case planMismatch
    case invalidCheckpoint(String)

    public var errorDescription: String? {
        switch self {
        case let .unknownScope(project, goal): return "Unknown scope \(project)/\(goal)."
        case .unknownJob(let id): return "Unknown job \(label(id))."
        case .notReady(let id): return "Job \(label(id)) is outside the current admission batch."
        case .staleAttempt(let id): return "Stale or unknown attempt for job \(label(id))."
        case .reviewRequired(let id): return "Job \(label(id)) must be awaiting review to resolve it."
        case .unresolvedJob(let id): return "Resolve interrupted job \(label(id)) before cancelling its scope."
        case .localFileRequired: return "A regular local file is required."
        case .unsupportedCheckpoint(let version): return "Unsupported checkpoint version \(version)."
        case .planMismatch: return "Checkpoint plan differs from the requested plan."
        case .invalidCheckpoint(let reason): return "Invalid checkpoint. \(reason)"
        }
    }
}

private func label(_ id: JobID) -> String {
    "\(id.project)/\(id.goal)/\(id.task)"
}

private struct Checkpoint: Codable {
    let version: Int
    let plan: WorkflowPlan
    let jobs: [CheckpointJob]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case version, plan, jobs
    }

    init(version: Int, plan: WorkflowPlan, jobs: [CheckpointJob]) {
        self.version = version
        self.plan = plan
        self.jobs = jobs
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownCheckpointFields(decoder, allowed: CodingKeys.allCases)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        plan = try values.decode(WorkflowPlan.self, forKey: .plan)
        jobs = try values.decode([CheckpointJob].self, forKey: .jobs)
    }
}

private struct CheckpointJob: Codable {
    let id: JobID
    let state: TaskState
    let token: UUID?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, state, token
    }

    init(id: JobID, state: TaskState, token: UUID?) {
        self.id = id
        self.state = state
        self.token = token
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownCheckpointFields(decoder, allowed: CodingKeys.allCases)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(JobID.self, forKey: .id)
        state = try values.decode(TaskState.self, forKey: .state)
        token = try values.decodeIfPresent(UUID.self, forKey: .token)
    }
}

private struct CheckpointField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private func rejectUnknownCheckpointFields<K: CodingKey>(_ decoder: Decoder, allowed: [K]) throws {
    let fields = try decoder.container(keyedBy: CheckpointField.self)
    let names = Set(allowed.map(\.stringValue))
    if let unknown = fields.allKeys.map(\.stringValue).sorted().first(where: { !names.contains($0) }) {
        throw WorkflowStateError.invalidCheckpoint("Unknown field \(unknown.debugDescription).")
    }
}
