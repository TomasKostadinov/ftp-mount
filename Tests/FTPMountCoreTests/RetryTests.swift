import Foundation
import XCTest
@testable import FTPMountCore

private actor EventSink {
    var records: [UUID: TransferRecord] = [:]
    func record(_ value: TransferRecord) { records[value.id] = value }
    func values() -> [TransferRecord] { Array(records.values) }
}

final class RetryTests: XCTestCase {
    func testCancelledTransferIsLoggedWithoutRetryOrFailureNotification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("cancel".utf8).write(to: root.appendingPathComponent("upload.txt"))
        var connection = FTPConnection()
        connection.host = "127.0.0.1"
        connection.port = 1
        let sink = EventSink()
        let engine = FTPSyncEngine(connection: connection, password: "", rootURL: root,
                                   manifestURL: root.appendingPathComponent("manifest.json")) { record in
            await sink.record(record)
            if record.status == .running { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let task = Task { try await engine.pushLocalChanges { _ in } }
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let records = await sink.values()
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.status.rawValue, "cancelled")
        XCTAssertEqual(record.attempt, 1)
        XCTAssertNotNil(record.finishedAt)
        XCTAssertNil(TransferNotificationDecision.event(previous: nil, current: record))
    }

    func testTransientUploadGetsExactlyThreeRetriesAndACompleteLog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("retry".utf8).write(to: root.appendingPathComponent("upload.txt"))

        var connection = FTPConnection()
        connection.host = "127.0.0.1"
        connection.port = 1
        connection.security = .none
        connection.connectionTimeout = 3
        connection.transferTimeout = 5
        let sink = EventSink()
        let engine = FTPSyncEngine(connection: connection, password: "", rootURL: root,
                                   manifestURL: root.appendingPathComponent("manifest.json")) {
            await sink.record($0)
        }

        do {
            try await engine.pushLocalChanges { _ in }
            XCTFail("Expected upload failure")
        } catch {
            let values = await sink.values()
            let record = try XCTUnwrap(values.first)
            XCTAssertEqual(record.status, .failed)
            XCTAssertEqual(record.attempt, 4, "\(record.messages)")
            XCTAssertEqual(record.messages.filter { $0.contains("failed:") }.count, 4, "\(record.messages)")
        }
    }
}
