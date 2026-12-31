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
  arbiter-workflow --help

Plan prints the first runnable batch as JSON without running jobs.
Explain prints that batch and a decision for each job in a fresh plan.
Explain JSON output is limited to 16 MiB.
Input must be a regular local UTF-8 JSON file (maximum 16 MiB).
Exit codes: 0 success, 2 usage, 3 invalid plan or JSON, 4 I/O.
"""

private struct DryRun: Encodable {
    let dryRun = true
    let jobs: [JobID]
}

private enum InputError: LocalizedError {
    case localFileRequired
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .localFileRequired: return "Provide a regular local file."
        case .tooLarge: return "Input exceeds 16 MiB."
        }
    }
}

private func readFile(_ path: String) throws -> Data {
    guard !path.isEmpty, path != "-", !path.contains("://") else { throw InputError.localFileRequired }
    let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    guard (info.st_mode & S_IFMT) == S_IFREG else { throw InputError.localFileRequired }
    let limit = 16 * 1024 * 1024
    guard info.st_size <= limit else { throw InputError.tooLarge }
    var result = Data()
    while let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - result.count)), !chunk.isEmpty {
        result.append(chunk)
        guard result.count <= limit else { throw InputError.tooLarge }
    }
    return result
}

private func reject(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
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

private let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] || arguments == ["-h"] {
    print(usage)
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
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var output = try encoder.encode(report)
        guard output.count < 16 * 1024 * 1024 else {
            reject("Output error. Explain JSON exceeds 16 MiB.", status: 4)
        }
        output.append(10)
        try FileHandle.standardOutput.write(contentsOf: output)
    } catch { reject("Output error. \(error.localizedDescription)", status: 4) }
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
