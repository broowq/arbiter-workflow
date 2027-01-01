import ArbiterWorkflow
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let usage = """
Usage:
  arbiter-workflow validate <file>
  arbiter-workflow plan <file>
  arbiter-workflow explain <file>
  arbiter-workflow status <plan.json> <checkpoint.json>
  arbiter-workflow --help

Plan prints the first runnable batch as JSON without running jobs.
Explain prints that batch and a decision for each job in a fresh plan.
Status reports a saved workflow with interrupted attempts awaiting review.
Explain and status print at most 16 MiB of JSON.
Input files must be regular local UTF-8 JSON (16 MiB per plan, 64 MiB per checkpoint).
Exit codes: 0 success, 2 usage, 3 invalid plan or checkpoint, 4 I/O or size limit.
"""

private struct DryRun: Encodable {
    let dryRun = true
    let jobs: [JobID]
}

private let bytesPerMiB = 1024 * 1024
private let planLimitMiB = 16
private let checkpointLimitMiB = 64
private let reportLimit = 16 * bytesPerMiB

private enum InputError: LocalizedError {
    case localFileRequired
    case tooLarge(limitMiB: Int)

    var errorDescription: String? {
        switch self {
        case .localFileRequired: return "Provide a regular local file."
        case .tooLarge(let limitMiB): return "Input exceeds \(limitMiB) MiB."
        }
    }
}

private func readFile(_ path: String, limitMiB: Int = planLimitMiB) throws -> Data {
    guard !path.isEmpty, path != "-", !path.contains("://") else { throw InputError.localFileRequired }
    let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    guard (info.st_mode & S_IFMT) == S_IFREG else { throw InputError.localFileRequired }
    let limit = limitMiB * bytesPerMiB
    guard info.st_size <= limit else { throw InputError.tooLarge(limitMiB: limitMiB) }
    var result = Data()
    while let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - result.count)), !chunk.isEmpty {
        result.append(chunk)
        guard result.count <= limit else { throw InputError.tooLarge(limitMiB: limitMiB) }
    }
    guard fstat(descriptor, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    guard info.st_size <= limit else { throw InputError.tooLarge(limitMiB: limitMiB) }
    return result
}

private func reject(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
}

private func rejectStatus(_ message: String, status: Int32) -> Never {
    try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
    exit(status)
}

private func display(_ message: String) -> String {
    let scalars = message.unicodeScalars
    var limited = String.UnicodeScalarView()
    for scalar in scalars.prefix(512) {
        limited.append(CharacterSet.controlCharacters.contains(scalar) ? "?" : scalar)
    }
    return String(limited) + (scalars.count > 512 ? "…" : "")
}

private func diagnostic(for error: DecodingError) -> String {
    let context: DecodingError.Context
    let reason: String
    switch error {
    case let .keyNotFound(key, details):
        context = details
        reason = "Missing required field '\(key.stringValue)'."
    case let .typeMismatch(_, details):
        context = details
        reason = "Incorrect JSON type."
    case let .valueNotFound(_, details):
        context = details
        reason = "A non-null value is required."
    case let .dataCorrupted(details):
        context = details
        reason = details.debugDescription.hasPrefix("Unknown field") ? details.debugDescription : "Invalid JSON value."
    @unknown default:
        return "Invalid workflow data."
    }
    let path = context.codingPath.reduce(into: "$") { result, key in
        if let index = key.intValue { result += "[\(index)]" }
        else { result += ".\(key.stringValue)" }
    }
    return "\(display(path)). \(display(reason))"
}

private func writeReport(_ report: AdmissionReport, forStatus: Bool) {
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var output = try encoder.encode(report)
        guard output.count < reportLimit else {
            if forStatus { rejectStatus("Output error. Status JSON exceeds 16 MiB.", status: 4) }
            reject("Output error. Explain JSON exceeds 16 MiB.", status: 4)
        }
        output.append(10)
        try FileHandle.standardOutput.write(contentsOf: output)
    } catch {
        if forStatus { rejectStatus("Output error.", status: 4) }
        reject("Output error. \(error.localizedDescription)", status: 4)
    }
}

private func readStatusInput(_ path: String, name: String, limitMiB: Int) -> Data {
    do {
        return try readFile(path, limitMiB: limitMiB)
    } catch InputError.tooLarge {
        rejectStatus("\(name) input exceeds \(limitMiB) MiB.", status: 4)
    } catch {
        rejectStatus("\(name) input error.", status: 4)
    }
}

private func identifiersContainAttemptToken(_ workflow: Workflow) -> Bool {
    let tokens = Set(workflow.states.keys.compactMap {
        workflow.attempt(for: $0)?.token.uuidString.lowercased()
    })
    guard !tokens.isEmpty else { return false }

    func containsToken(_ identifier: String) -> Bool {
        let bytes = Array(identifier.lowercased().utf8)
        let uuidLength = 36
        guard bytes.count >= uuidLength else { return false }
        let hyphen: UInt8 = 45
        for start in 0...(bytes.count - uuidLength) {
            guard bytes[start + 8] == hyphen, bytes[start + 13] == hyphen,
                  bytes[start + 18] == hyphen, bytes[start + 23] == hyphen else { continue }
            let candidate = String(decoding: bytes[start..<(start + uuidLength)], as: UTF8.self)
            if tokens.contains(candidate) { return true }
        }
        return false
    }

    // Dependencies name tasks within the same scope and are covered by the task IDs.
    return workflow.plan.scopes.contains { scope in
        containsToken(scope.project) || containsToken(scope.goal)
            || scope.tasks.contains { containsToken($0.id) }
    }
}

private func showStatus(planPath: String, checkpointPath: String) {
    let input = readStatusInput(planPath, name: "Plan", limitMiB: planLimitMiB)
    let plan: WorkflowPlan
    do {
        plan = try StrictJSON.decode(WorkflowPlan.self, from: input)
        try WorkflowRules.validate(plan)
    } catch {
        rejectStatus("Invalid workflow plan.", status: 3)
    }

    let checkpoint = readStatusInput(checkpointPath, name: "Checkpoint", limitMiB: checkpointLimitMiB)
    let workflow: Workflow
    do {
        workflow = try Workflow.restore(checkpointData: checkpoint, matching: plan)
    } catch WorkflowStateError.planMismatch {
        rejectStatus("Checkpoint plan differs from the requested plan.", status: 3)
    } catch {
        rejectStatus("Invalid checkpoint.", status: 3)
    }

    // Report identifiers are public output, so reject a token embedded in any identifier.
    guard !identifiersContainAttemptToken(workflow) else { rejectStatus("Invalid status input.", status: 3) }
    let report: AdmissionReport
    do { report = try workflow.explain() }
    catch { rejectStatus("Invalid status input.", status: 3) }
    writeReport(report, forStatus: true)
}

private let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] || arguments == ["-h"] {
    print(usage)
    exit(0)
}

if arguments.first == "status" {
    // Let write errors follow the status exit-code contract when a pipe closes.
    _ = signal(SIGPIPE, SIG_IGN)
    guard arguments.count == 3 else { rejectStatus(usage, status: 2) }
    showStatus(planPath: arguments[1], checkpointPath: arguments[2])
    exit(0)
}

guard arguments.count == 2, ["validate", "plan", "explain"].contains(arguments[0]) else {
    reject(usage, status: 2)
}

private let input: Data
do { input = try readFile(arguments[1]) }
catch { reject("Input error. \(error.localizedDescription)", status: 4) }

private let plan: WorkflowPlan
private let workflow: Workflow
do {
    plan = try StrictJSON.decode(WorkflowPlan.self, from: input)
    workflow = try Workflow(plan: plan)
} catch let error as DecodingError {
    reject("Invalid workflow. \(diagnostic(for: error))", status: 3)
} catch {
    reject("Invalid workflow. \(display(error.localizedDescription))", status: 3)
}

if arguments[0] == "validate" {
    let jobs = plan.scopes.reduce(0) { $0 + $1.tasks.count }
    print("Valid workflow: \(plan.scopes.count) scopes, \(jobs) jobs, parallel limit \(plan.maxParallel).")
} else if arguments[0] == "explain" {
    let report: AdmissionReport
    do { report = try workflow.explain() }
    catch { reject("Invalid workflow. \(display(error.localizedDescription))", status: 3) }
    writeReport(report, forStatus: false)
} else {
    let output: DryRun
    do { output = try DryRun(jobs: workflow.nextJobs()) }
    catch { reject("Invalid workflow. \(display(error.localizedDescription))", status: 3) }
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(contentsOf: encoder.encode(output) + Data([10]))
    } catch { reject("Output error. \(error.localizedDescription)", status: 4) }
}
