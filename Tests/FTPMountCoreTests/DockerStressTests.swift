import CryptoKit
import Foundation
import XCTest
@testable import FTPMountCore

final class DockerStressTests: XCTestCase {
    func testFTPLargeFileRoundTrip() async throws { try await largeRoundTrip(.ftp) }
    func testSFTPLargeFileRoundTrip() async throws { try await largeRoundTrip(.sftp) }
    func testFTPWideDeepAndHugeFolders() async throws { try await largeTree(.ftp) }
    func testSFTPWideDeepAndHugeFolders() async throws { try await largeTree(.sftp) }
    func testFTPCancelLargeDownloadPreservesOriginalAndRemovesPartial() async throws { try await cancelDownload(.ftp) }
    func testSFTPCancelLargeDownloadPreservesOriginalAndRemovesPartial() async throws { try await cancelDownload(.sftp) }
    func testFTPTenThousandFileSyncAndWarmRemount() async throws { try await fullFolderSync(.ftp) }
    func testSFTPTenThousandFileSyncAndWarmRemount() async throws { try await fullFolderSync(.sftp) }

    private func fullFolderSync(_ kind: RemoteProtocol) async throws {
        var connection = try connection(kind)
        connection.remotePath += "/flat"
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent("volume")
        let events = DownloadCounter()
        let engine = FTPSyncEngine(connection: connection, password: "ftppass", rootURL: root,
                                   manifestURL: scratch.appendingPathComponent("manifest.json")) {
            await events.record($0)
        }
        let start = Date()
        try await engine.initialPull { _ in }
        let cold = Date().timeIntervalSince(start)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 10_000)
        for index in 0..<10_000 {
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("file\(index).txt"), encoding: .utf8), "fixture-\(index)\n")
        }
        let coldCount = await events.count
        XCTAssertEqual(coldCount, 10_000)
        let warmStart = Date()
        try await engine.initialPull { _ in }
        let warm = Date().timeIntervalSince(warmStart)
        let warmCount = await events.count
        XCTAssertEqual(warmCount, coldCount, "Warm remount must not download unchanged files")
        await engine.close()
        print("STRESS \(kind): 10000-file sync cold=\(cold)s warm=\(warm)s; warm downloads=0")
    }

    private func connection(_ kind: RemoteProtocol) throws -> FTPConnection {
        guard ProcessInfo.processInfo.environment["RUN_STRESS_TESTS"] == "1" else {
            throw XCTSkip("Run scripts/test-stress.sh for the large Docker fixtures")
        }
        var connection = FTPConnection()
        connection.protocolKind = kind
        connection.host = "127.0.0.1"
        connection.port = kind == .sftp ? 2222 : 2121
        connection.remotePath = kind == .sftp ? "/data/stress" : "/stress"
        connection.username = "ftpuser"
        connection.security = .none
        connection.verifyHostKey = false
        connection.transferTimeout = 120
        return connection
    }

    private func largeRoundTrip(_ kind: RemoteProtocol) async throws {
        let connection = try connection(kind)
        let client = RemoteClient(connection: connection, password: "ftppass")
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source.bin")
        let downloaded = scratch.appendingPathComponent("download.bin")
        try writeLargeFile(source)
        let remote = connection.remotePath + "/large-\(UUID().uuidString).bin"
        let start = Date()
        try await client.upload(localURL: source, remotePath: remote)
        try await client.download(remotePath: remote, to: downloaded)
        XCTAssertEqual(try digest(source), try digest(downloaded))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: downloaded.path)[.size] as? UInt64,
                       UInt64(128 * 1024 * 1024))
        try await client.rename(from: remote, to: remote + ".moved")
        // Replacing a large remote file with a small one must truncate old bytes.
        try Data("replacement".utf8).write(to: source)
        try await client.upload(localURL: source, remotePath: remote + ".moved")
        try await client.download(remotePath: remote + ".moved", to: downloaded)
        XCTAssertEqual(try Data(contentsOf: downloaded), Data("replacement".utf8))
        try await client.removeFile(path: remote + ".moved")
        await client.close()
        print("STRESS \(kind): 128 MiB upload/download, SHA-256 verification, rename, overwrite, delete in \(Date().timeIntervalSince(start))s")
    }

    private func largeTree(_ kind: RemoteProtocol) async throws {
        let connection = try connection(kind)
        let client = RemoteClient(connection: connection, password: "ftppass")
        let start = Date()
        let index = try await RemoteTreeIndexer.scan(root: connection.remotePath, list: { try await client.list(path: $0) })
        XCTAssertEqual(index.keys.filter { $0.hasPrefix("flat/") }.count, 10_000)
        XCTAssertEqual(index.keys.filter { $0.hasPrefix("wide/") }.count, 3072)
        XCTAssertEqual(index.keys.filter { $0.hasPrefix("deep/") }.count, 129)
        XCTAssertNotNil(index["wide/branch1023/nested/file.txt"])
        let leaf = "deep/" + Array(repeating: "d", count: 128).joined(separator: "/") + "/leaf.txt"
        XCTAssertEqual(index[leaf]?.size, 13)
        await client.close()
        print("STRESS \(kind): 13,204 items, 2,180 folders in \(Date().timeIntervalSince(start))s")
    }

    private func cancelDownload(_ kind: RemoteProtocol) async throws {
        let connection = try connection(kind)
        let client = RemoteClient(connection: connection, password: "ftppass")
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source.bin")
        let destination = scratch.appendingPathComponent("destination.bin")
        try writeLargeFile(source)
        try Data("original".utf8).write(to: destination)
        let remote = connection.remotePath + "/cancel-\(UUID().uuidString).bin"
        try await client.upload(localURL: source, remotePath: remote)
        let task = Task { try await client.download(remotePath: remote, to: destination) }
        let partial = destination.appendingPathExtension("ftpmount-partial")
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: partial.path) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path), "Download must start before cancellation")
        task.cancel()
        do { try await task.value; XCTFail("Expected cancelled download") }
        catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        try await client.removeFile(path: remote)
        await client.close()
    }

    private func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FTPMountStress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeLargeFile(_ url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let block = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        for _ in 0..<128 { try file.write(contentsOf: block) }
    }

    private func digest(_ url: URL) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize()
    }
}

private actor DownloadCounter {
    var count = 0
    func record(_ record: TransferRecord) {
        if record.status == .successful && record.operation == .download { count += 1 }
    }
}
