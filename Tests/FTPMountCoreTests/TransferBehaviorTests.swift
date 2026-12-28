import Foundation
import XCTest
@testable import FTPMountCore

final class TransferBehaviorTests: XCTestCase {
    func testUnifiedTransferHistorySummarizesActiveAndCompletedOperations() {
        let connectionID = UUID()
        let records = [TransferStatus.running, .retrying, .successful, .failed, .cancelled].map { status in
            var record = TransferRecord(connectionID: connectionID, operation: .upload, path: status.rawValue)
            record.status = status
            return record
        }

        let summary = TransferHistorySummary(records)
        XCTAssertEqual(summary.active, 2)
        XCTAssertEqual(summary.successful, 1)
        XCTAssertEqual(summary.failed, 1)
        XCTAssertEqual(summary.cancelled, 1)
    }

    func testTenThousandTransferUpdatesCoalesceBeforePersistence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TransferHistoryStore(rootURL: root)
        let connectionID = UUID()
        for index in 0..<10_000 {
            let record = TransferRecord(connectionID: connectionID, operation: .download, path: "file\(index)")
            store.record(record, persistImmediately: false)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "A transfer burst must not rewrite history per file")
        XCTAssertEqual(store.records(for: connectionID).count, 500)
        store.flush()
        let reloaded = TransferHistoryStore(rootURL: root)
        XCTAssertEqual(reloaded.records(for: connectionID).count, 500)
        XCTAssertEqual(reloaded.records(for: connectionID).first?.path, "file9999")
        store.clear(connectionID: connectionID)
        store.flush()
        XCTAssertTrue(TransferHistoryStore(rootURL: root).records(for: connectionID).isEmpty)
    }

    func testTransferRecordRepresentsThreeRetries() {
        let record = TransferRecord(connectionID: UUID(), operation: .upload, path: "report.pdf")
        XCTAssertEqual(record.maximumAttempts, 4)
        XCTAssertEqual(record.maximumAttempts - 1, 3)
    }

    func testNotificationTransitionsAreDeduplicated() {
        var running = TransferRecord(connectionID: UUID(), operation: .move, path: "a", destination: "b")
        var retrying = running
        retrying.status = .retrying
        retrying.attempt = 2
        var recovered = retrying
        recovered.status = .successful
        var failed = retrying
        failed.status = .failed
        failed.attempt = 4

        XCTAssertNil(TransferNotificationDecision.event(previous: nil, current: running))
        XCTAssertNil(TransferNotificationDecision.event(previous: running, current: retrying))
        XCTAssertEqual(TransferNotificationDecision.event(previous: retrying, current: recovered), .recovered)
        XCTAssertEqual(TransferNotificationDecision.event(previous: retrying, current: failed), .failed)
        XCTAssertNil(TransferNotificationDecision.event(previous: failed, current: failed))
    }

    func testHistoryPersistsUpdatesAndCapsRecords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TransferHistoryStore(rootURL: root, limit: 2)
        let connectionID = UUID()
        var first = TransferRecord(connectionID: connectionID, operation: .upload, path: "one")
        store.record(first)
        first.status = .successful
        store.record(first)
        store.record(TransferRecord(connectionID: connectionID, operation: .delete, path: "two"))
        store.record(TransferRecord(connectionID: connectionID, operation: .move, path: "three"))

        let reloaded = TransferHistoryStore(rootURL: root, limit: 2)
        XCTAssertEqual(reloaded.records(for: connectionID).count, 2)
        XCTAssertEqual(reloaded.records(for: connectionID).first?.path, "three")
    }
}
