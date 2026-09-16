import Foundation
import XCTest
@testable import FTPMountCore

private actor DownloadFixture: RemoteReading {
    var active = 0
    var peak = 0
    var downloaded = 0
    var batchCalls = 0
    nonisolated var preferredDownloadBatchSize: Int { 8 }
    let date = Date(timeIntervalSince1970: 1_700_000_000)

    func list(path: String) async throws -> [FTPEntry] {
        (0..<12).map { FTPEntry(name: "file\($0).txt", kind: .file, size: 4, modified: date) }
    }

    func download(remotePath: String, to localURL: URL) async throws {
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(40))
        try Data("data".utf8).write(to: localURL)
        downloaded += 1
    }

    func stats() -> (Int, Int) { (peak, downloaded) }

    func downloadBatch(_ files: [RemoteDownload]) async throws {
        batchCalls += 1
        for file in files { try await download(remotePath: file.remotePath, to: file.localURL) }
    }
}

final class ParallelDownloadTests: XCTestCase {
    func testInitialDownloadsAreBoundedAndUnchangedFilesAreNotDownloadedAgain() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent("volume")
        let reader = DownloadFixture()
        let engine = FTPSyncEngine(connection: FTPConnection(), password: "", rootURL: root,
                                   manifestURL: scratch.appendingPathComponent("manifest.json"), reader: reader)
        try await engine.initialPull { _ in }
        let (peak, downloads) = await reader.stats()
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertEqual(downloads, 12)
        let batches = await reader.batchCalls
        XCTAssertEqual(batches, 2, "12 files should use two batches, not 12 helper sessions")
        try await engine.initialPull { _ in }
        let (_, afterRemount) = await reader.stats()
        XCTAssertEqual(afterRemount, 12)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 12)
    }
}
