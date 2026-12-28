import Foundation
import XCTest
@testable import FTPMountCore

final class FTPCommandLogTests: XCTestCase {
    func testInterruptedFTPListingReportsFailureAfterPreliminaryReply() throws {
        let store = FTPCommandLogStore()
        let connection = UUID()
        let transcript = FTPCommandTranscript(connectionID: connection, password: "secret", store: store)
        transcript.receive(Data("> MLSD\n< 150 Opening\n".utf8))
        transcript.recordFailure("Connection lost: secret")

        let record = try XCTUnwrap(store.records(for: connection).first)
        XCTAssertEqual(record.outcome, .failed)
        XCTAssertEqual(record.replyCode, "150")
        XCTAssertTrue(record.response.contains("Connection lost: [REDACTED]"))
    }

    func testFTPResultsDistinguishIntermediateSuccessAndFailure() {
        let store = FTPCommandLogStore()
        let connection = UUID()
        let transcript = FTPCommandTranscript(connectionID: connection, password: "", store: store)
        transcript.receive(Data("> USER demo\n< 331 Password required\n> MLSD\n< 150 Opening\n< 226 Finished\n> LIST\n< 550 Denied\n".utf8))
        XCTAssertEqual(store.records(for: connection).map(\.outcome), [.failed, .succeeded, .intermediate])
    }

    func testListingPayloadIsSearchableRedactedAndBounded() throws {
        let store = FTPCommandLogStore()
        let connection = UUID()
        let transcript = FTPCommandTranscript(connectionID: connection, password: "secret", store: store)
        transcript.receive(Data("> MLSD\n< 150 Opening\n< 226 Finished\n".utf8))
        let payload = Data(("report-secret.txt\n" + String(repeating: "a", count: 100_000)).utf8)
        transcript.recordListing(payload)

        let record = try XCTUnwrap(store.records(for: connection, filter: "REPORT-").first)
        let receivedData = try XCTUnwrap(record.receivedData)
        XCTAssertFalse(receivedData.contains("secret"))
        XCTAssertTrue(receivedData.contains("report-[REDACTED].txt"))
        XCTAssertTrue(receivedData.contains("truncated"))
        XCTAssertLessThan(receivedData.utf8.count, payload.count)
        XCTAssertEqual(record.replyCode, "226")
    }

    func testCommandFilterCombinesExactVerbAndReplySearch() {
        let store = FTPCommandLogStore()
        let connection = UUID()
        let transcript = FTPCommandTranscript(connectionID: connection, password: "", store: store)
        transcript.receive(Data("""
            > LIST retr-folder
            < 226 Transfer complete
            > RETR report.txt
            < 150 Opening
            < 226 Transfer complete
            > RETR missing.txt
            < 550 File not found

            """.utf8))

        let results = store.records(for: connection, filter: "  COMPLETE ", verb: "RETR")
        XCTAssertEqual(results.map(\.command), ["RETR report.txt"])
        XCTAssertEqual(results.first?.response, "150 Opening\n226 Transfer complete")
        XCTAssertEqual(results.first?.replyCode, "226")
        XCTAssertEqual(store.records(for: connection, verb: "RETR").map(\.replyCode), ["550", "226"])
    }

    func testExtensionCommandJournalIsReadableByAppAndClearDoesNotResurrectReplies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = FTPCommandLogStore()
        let reader = FTPCommandLogStore()
        writer.configurePersistence(root: root)
        reader.configurePersistence(root: root)
        let connection = UUID()
        let transcript = FTPCommandTranscript(connectionID: connection, password: "secret", store: writer)
        transcript.receive(Data("> PASS secret\r\n< 230 OK\r\n".utf8))
        XCTAssertEqual(reader.records(for: connection).first?.command, "PASS [REDACTED]")
        XCTAssertEqual(reader.records(for: connection).first?.response, "230 OK")
        reader.clear(connectionID: connection)
        transcript.receive(Data("< 221 Bye\r\n".utf8))
        XCTAssertTrue(reader.records(for: connection).isEmpty)
    }

    func testPairsChunkedCommandsWithMultilineAndTransferReplies() {
        let store = FTPCommandLogStore()
        let connection = UUID()
        let transcript = FTPCommandTranscript(connectionID: connection, password: "secret", store: store)
        transcript.receive(Data("< 220 Welcome\r\n> US".utf8))
        transcript.receive(Data("ER demo\r\n< 331 Password required\r\n> PASS secret\r\n< 230 Welcome secret\r\n> RETR file.txt\r\n< 150 Opening\r\n* diagnostic\r\n< 226-Transfer complete\r\n< details\r\n< 226 Done\r\n".utf8))
        let records = store.records(for: connection).reversed().map { $0 }
        XCTAssertEqual(records.map(\.command), ["USER demo", "PASS [REDACTED]", "RETR file.txt"])
        XCTAssertEqual(records[0].response, "331 Password required")
        XCTAssertEqual(records[1].response, "230 Welcome [REDACTED]")
        XCTAssertEqual(records[2].response, "150 Opening\n226-Transfer complete\ndetails\n226 Done")
        XCTAssertEqual(store.records(for: connection, filter: "DONE").count, 1)
        XCTAssertEqual(store.records(for: connection, filter: "retr").count, 1)
        XCTAssertTrue(store.records(for: UUID()).isEmpty)
    }

    func testConcurrentSessionsDoNotMixRepliesAndClearIsScoped() {
        let store = FTPCommandLogStore()
        let connection = UUID()
        let first = FTPCommandTranscript(connectionID: connection, password: "", store: store)
        let second = FTPCommandTranscript(connectionID: connection, password: "", store: store)
        first.receive(Data("> MLSD\r\n".utf8))
        second.receive(Data("> LIST\r\n< 550 Denied\r\n".utf8))
        first.receive(Data("< 226 Complete\r\n".utf8))
        XCTAssertEqual(store.records(for: connection).map(\.response), ["550 Denied", "226 Complete"])
        store.clear(connectionID: UUID())
        XCTAssertEqual(store.records(for: connection).count, 2)
        store.clear(connectionID: connection)
        first.receive(Data("< 221 Bye\r\n".utf8))
        XCTAssertTrue(store.records(for: connection).isEmpty)
    }

    func testRunnerStreamsStderrEvenForFailedProcess() async throws {
        let store = FTPCommandLogStore()
        let connection = UUID()
        let transcript = FTPCommandTranscript(connectionID: connection, password: "", store: store)
        let result = try await ProcessRunner().run("/bin/sh", arguments: ["-c", "printf '> DELE file\\r\\n< 550 Denied\\r\\n' >&2; exit 1"], onStderr: { transcript.receive($0) })
        XCTAssertEqual(result.status, 1)
        XCTAssertEqual(store.records(for: connection).first?.response, "550 Denied")
    }
}
