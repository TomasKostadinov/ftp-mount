import Foundation

struct ProcessResult {
    let status: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

private final class ProcessOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data()
    private var errors = Data()
    private var timedOut = false

    func setOutput(_ data: Data) { lock.withLock { output = data } }
    func setErrors(_ data: Data) { lock.withLock { errors = data } }
    func markTimedOut() { lock.withLock { timedOut = true } }
    func values() -> (Data, Data, Bool) { lock.withLock { (output, errors, timedOut) } }
}

enum ProcessRunnerError: LocalizedError {
    case failedToLaunch(Error)
    case timedOut(seconds: Int)
    case nonZeroExit(executable: String, status: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .failedToLaunch(let error): "Could not start helper: \(error.localizedDescription)"
        case .timedOut(let seconds): "The operation timed out after \(seconds) seconds."
        case .nonZeroExit(let executable, let status, let message):
            "\((executable as NSString).lastPathComponent) exited with status \(status): \(message)"
        }
    }
}

struct ProcessRunner {
    func run(_ executable: String, arguments: [String], stdin: Data? = nil,
             environment: [String: String]? = nil, timeoutSeconds: Int? = nil) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            let output = Pipe()
            let errors = Pipe()
            let input = Pipe()
            let readers = DispatchGroup()
            let resultQueue = DispatchQueue(label: "com.ftpmount.process-result")
            let captured = ProcessOutputBox()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let environment { process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new } }
            process.standardOutput = output
            process.standardError = errors
            if stdin != nil { process.standardInput = input }

            process.terminationHandler = { process in
                readers.notify(queue: resultQueue) {
                    let (outputData, errorData, timedOut) = captured.values()
                    continuation.resume(returning: ProcessResult(status: process.terminationStatus,
                                                                  stdout: outputData, stderr: errorData,
                                                                  timedOut: timedOut))
                }
            }

            do {
                readers.enter()
                DispatchQueue.global(qos: .utility).async {
                    captured.setOutput(output.fileHandleForReading.readDataToEndOfFile())
                    readers.leave()
                }
                readers.enter()
                DispatchQueue.global(qos: .utility).async {
                    captured.setErrors(errors.fileHandleForReading.readDataToEndOfFile())
                    readers.leave()
                }
                try process.run()
                if let timeoutSeconds {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(timeoutSeconds)) {
                        if process.isRunning {
                            captured.markTimedOut()
                            process.terminate()
                        }
                    }
                }
                if let stdin {
                    input.fileHandleForWriting.write(stdin)
                    try? input.fileHandleForWriting.close()
                }
            } catch {
                try? output.fileHandleForWriting.close()
                try? errors.fileHandleForWriting.close()
                continuation.resume(throwing: ProcessRunnerError.failedToLaunch(error))
            }
        }
    }

    func checked(_ executable: String, arguments: [String], stdin: Data? = nil,
                 environment: [String: String]? = nil, timeoutSeconds: Int? = nil) async throws -> ProcessResult {
        let result = try await run(executable, arguments: arguments, stdin: stdin,
                                   environment: environment, timeoutSeconds: timeoutSeconds)
        if result.timedOut { throw ProcessRunnerError.timedOut(seconds: timeoutSeconds ?? 0) }
        guard result.status == 0 else {
            let message = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ProcessRunnerError.nonZeroExit(executable: executable, status: result.status,
                                                 message: message.isEmpty ? "Unknown error" : message)
        }
        return result
    }
}
