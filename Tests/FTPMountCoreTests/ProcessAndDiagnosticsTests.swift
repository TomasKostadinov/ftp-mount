import Foundation
import Darwin
import XCTest
@testable import FTPMountCore

final class ProcessAndDiagnosticsTests: XCTestCase {
    func testSSHSocketUsesTheProcessTemporaryDirectoryAndAShortControlPath() throws {
        let transport = SFTPTransport()
        defer { try? FileManager.default.removeItem(at: transport.directory) }
        try transport.prepare()

        XCTAssertEqual(
            transport.directory.deletingLastPathComponent().resolvingSymlinksInPath().path,
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(transport.controlPath, "ssh")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: transport.directory.path)[.posixPermissions] as? Int, 0o700)
    }

    func testCompletedHelpersReleaseFileDescriptorsBeforeLongTimeout() async throws {
        func openDescriptors() -> Int { (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
        _ = try await ProcessRunner().checked("/usr/bin/true", arguments: [], timeoutSeconds: 600)
        let before = openDescriptors()
        for _ in 0..<100 {
            _ = try await ProcessRunner().checked("/usr/bin/true", arguments: [], timeoutSeconds: 600)
        }
        XCTAssertLessThanOrEqual(openDescriptors(), before + 16,
                                 "Completed processes must not retain pipes until their 10-minute timeout")
    }

    func testCancellationStopsRunningHelperBeforeTimeout() async throws {
        let started = Date()
        let task = Task {
            try await ProcessRunner().checked("/bin/sleep", arguments: ["4"], timeoutSeconds: 30)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation, not helper completion")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        }
    }

    func testAlreadyCancelledTaskDoesNotLaunchHelper() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessRunner().checked("/usr/bin/touch", arguments: [file.path])
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation before launch")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCapturesLargeOutputAndNonzeroExit() async throws {
        let output = try await ProcessRunner().checked("/usr/bin/jot", arguments: ["-b", "line", "100000"])
        XCTAssertGreaterThan(output.stdout.count, 100_000)

        do {
            _ = try await ProcessRunner().checked("/bin/sh", arguments: ["-c", "echo denied >&2; exit 67"])
            XCTFail("Expected nonzero exit")
        } catch ProcessRunnerError.nonZeroExit(_, let status, let message) {
            XCTAssertEqual(status, 67)
            XCTAssertEqual(message, "denied")
        }
    }

    func testTimeoutAndHelpfulDiagnostics() async throws {
        do {
            _ = try await ProcessRunner().checked("/bin/sleep", arguments: ["5"], timeoutSeconds: 1)
            XCTFail("Expected timeout")
        } catch ProcessRunnerError.timedOut(let seconds) {
            XCTAssertEqual(seconds, 1)
        }

        var connection = FTPConnection()
        connection.host = "missing.test"
        connection.port = 22
        let auth = ProcessRunnerError.nonZeroExit(executable: "/usr/bin/sftp", status: 255,
                                                  message: "Permission denied (publickey,password)")
        XCTAssertTrue(ConnectionDiagnostics.message(for: auth, connection: connection).contains("Authentication failed"))
        XCTAssertFalse(ConnectionDiagnostics.shouldRetry(auth))
        XCTAssertTrue(ConnectionDiagnostics.shouldRetry(ProcessRunnerError.timedOut(seconds: 5)))
    }
}
