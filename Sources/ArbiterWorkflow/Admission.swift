/// The first batch and an ordered explanation of its admission decisions.
public struct AdmissionReport: Equatable, Sendable, Encodable {
    public let dryRun = true
    public let maxParallel: Int
    public let occupied: Int
    public let availableSlots: Int
    public let jobs: [JobID]
    public let decisions: [JobDecision]
}

/// The first applicable reason for one job, with details specific to that reason.
public struct JobDecision: Equatable, Sendable, Encodable {
    public let id: JobID
    public let state: TaskState
    public let priority: Int
    public let wave: Int
    public let reason: AdmissionReason
    public let rank: Int?
    public let blockingWave: Int?
    public let unmetCount: Int?
    public let waitingOn: [String]?
}

public enum AdmissionReason: String, Encodable, Equatable, Sendable {
    case selected
    case waitingForDependencies
    case waitingForWave
    case capacity
    case priorityCutoff
    case scopeReview
    case needsReview
    case cancelled
    case integrated
    case running
}

extension Workflow {
    /// Explains the next batch from the workflow's current states.
    public func explain() throws -> AdmissionReport {
        try WorkflowRules.explain(in: plan, states: states)
    }
}

extension WorkflowRules {
    /// Explains each job in descending priority and ascending identity order.
    /// Queued jobs check scope review, wave, dependencies, and available slots in that order.
    public static func explain(in plan: WorkflowPlan, states: [JobID: TaskState]) throws -> AdmissionReport {
        try evaluateAdmission(in: plan, states: states, includeDecisions: true)
    }

    static func evaluateAdmission(
        in plan: WorkflowPlan, states: [JobID: TaskState], includeDecisions: Bool
    ) throws -> AdmissionReport {
        try validate(plan)
        let expected = Set(plan.scopes.flatMap { scope in scope.tasks.map { scope.job($0.id) } })
        guard expected == Set(states.keys) else { throw WorkflowValidationError.stateSetMismatch }

        let occupied = try validateHistory(in: plan, states: states)
        let availableSlots = plan.maxParallel - occupied
        var jobs: [JobID] = []
        var decisions: [JobDecision] = []
        if includeDecisions || availableSlots > 0 {
            var candidates: [AdmissionJob] = []
            for scope in plan.scopes {
                let jobs = try scope.tasks.map { task in
                    let id = scope.job(task.id)
                    guard let state = states[id] else { throw WorkflowValidationError.stateSetMismatch }
                    return AdmissionJob(id: id, task: task, state: state)
                }
                let needsReview = jobs.contains { $0.state == .needsReview }
                let currentWave = jobs.lazy
                    .filter { $0.state != .integrated && $0.state != .cancelled }
                    .map { $0.task.wave }.min()

                for job in jobs {
                    let block = job.block(
                        in: scope, states: states, needsReview: needsReview,
                        currentWave: currentWave, includeDetails: includeDecisions
                    )
                    if let block {
                        if includeDecisions { decisions.append(job.decision(for: block)) }
                    } else {
                        candidates.append(job)
                    }
                }
            }

            candidates.sort {
                precedes($0.task.priority, $0.id, $1.task.priority, $1.id)
            }
            jobs = candidates.prefix(availableSlots).map(\.id)
            if includeDecisions {
                for (offset, candidate) in candidates.enumerated() {
                    let rank = offset + 1
                    let reason: AdmissionReason
                    if rank <= availableSlots {
                        reason = .selected
                    } else {
                        reason = availableSlots == 0 ? .capacity : .priorityCutoff
                    }
                    decisions.append(candidate.decision(for: reason, rank: rank))
                }
                decisions.sort {
                    precedes($0.priority, $0.id, $1.priority, $1.id)
                }
            }
        }
        return AdmissionReport(
            maxParallel: plan.maxParallel, occupied: occupied, availableSlots: availableSlots,
            jobs: jobs, decisions: decisions
        )
    }

    private static func precedes(_ leftPriority: Int, _ leftID: JobID, _ rightPriority: Int, _ rightID: JobID) -> Bool {
        leftPriority == rightPriority ? leftID < rightID : leftPriority > rightPriority
    }
}

private struct AdmissionJob {
    let id: JobID
    let task: WorkflowTask
    let state: TaskState

    enum Block {
        case reason(AdmissionReason)
        case wave(Int)
        case dependencies(count: Int, sample: [String])
    }

    func block(
        in scope: WorkflowScope, states: [JobID: TaskState], needsReview: Bool,
        currentWave: Int?, includeDetails: Bool
    ) -> Block? {
        switch state {
        case .running: return .reason(.running)
        case .needsReview: return .reason(.needsReview)
        case .integrated: return .reason(.integrated)
        case .cancelled: return .reason(.cancelled)
        case .queued: break
        }
        if needsReview { return .reason(.scopeReview) }
        if let currentWave, currentWave < task.wave { return .wave(currentWave) }

        var count = 0
        var sample: [String] = []
        for dependency in task.dependencies where states[scope.job(dependency)] != .integrated {
            if !includeDetails { return .reason(.waitingForDependencies) }
            count += 1
            if let index = sample.firstIndex(where: { dependency < $0 }) {
                sample.insert(dependency, at: index)
                if sample.count > 3 { sample.removeLast() }
            } else if sample.count < 3 {
                sample.append(dependency)
            }
        }
        return count == 0 ? nil : .dependencies(count: count, sample: sample)
    }

    func decision(for block: Block) -> JobDecision {
        switch block {
        case let .reason(reason):
            return decision(for: reason)
        case let .wave(wave):
            return decision(for: .waitingForWave, blockingWave: wave)
        case let .dependencies(count, sample):
            return decision(for: .waitingForDependencies, unmetCount: count, waitingOn: sample)
        }
    }

    func decision(
        for reason: AdmissionReason, rank: Int? = nil, blockingWave: Int? = nil,
        unmetCount: Int? = nil, waitingOn: [String]? = nil
    ) -> JobDecision {
        JobDecision(
            id: id, state: state, priority: task.priority, wave: task.wave, reason: reason,
            rank: rank, blockingWave: blockingWave, unmetCount: unmetCount, waitingOn: waitingOn
        )
    }
}
