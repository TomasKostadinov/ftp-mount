import CryptoKit
import Foundation
import XCTest
@testable import FTPMountCore

final class DockerStressTests: XCTestCase {
    func testFTPProviderWideSelectiveBrowse() async throws { try await providerWideBrowse(.ftp) }
    func testSFTPProviderWideSelectiveBrowse() async throws { try await providerWideBrowse(.sftp) }
    func testFTPProviderDeepBrowse() async throws { try await providerDeepBrowse(.ftp) }
    func testSFTPProviderDeepBrowse() async throws { try await providerDeepBrowse(.sftp) }
    func testFTPProvider512MiBTransfer() async throws { try await providerLargeTransfer(.ftp) }
    func testSFTPProvider512MiBTransfer() async throws { try await providerLargeTransfer(.sftp) }

    private func providerWideBrowse(_ kind: RemoteProtocol) async throws {
        var settings = try connection(kind)
        settings.remotePath = kind == .sftp ? "/data/provider-scale" : "/provider-scale"
        let client = RemoteClient(connection: settings, password: "ftppass")
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let state = scratch.appendingPathComponent("metadata.json")
        let backend = try ProviderBackend(connection: settings, remote: client, stateURL: state)
        let root = try await backend.children(of: ProviderItem.rootID)
        let huge = try XCTUnwrap(root.first { $0.name == "over-5-gib.bin" })
        XCTAssertEqual(huge.size, 5_368_709_137)
        let fanout = try XCTUnwrap(root.first { $0.name == "fanout" })
        let folders = try await backend.children(of: fanout.id)
        XCTAssertEqual(Set(folders.map(\.name)), Set((0..<4_096).map { "branch\($0)" }))
        let browseSet = Set(["branch0", "branch47", "branch101", "branch4095"])
        var leaves: [ProviderItem] = []
        for folder in folders where browseSet.contains(folder.name) {
            let children = try await backend.children(of: folder.id)
            XCTAssertEqual(children.map(\.name), ["leaf.txt"])
            leaves += children
        }
        XCTAssertEqual(leaves.count, 4)
        let restarted = try ProviderBackend(connection: settings, remote: client, stateURL: state)
        let anchor = await restarted.anchor
        try await restarted.refreshWorkingSet()
        let changes = try await restarted.changes(since: anchor)
        XCTAssertTrue(changes.updated.isEmpty)
        XCTAssertTrue(changes.deleted.isEmpty)
        let visible = await restarted.workingSet()
        XCTAssertEqual(Set(visible.map(\.id)), Set((root + folders + leaves).map(\.id)))
        await client.close()
    }

    private func providerDeepBrowse(_ kind: RemoteProtocol) async throws {
        var settings = try connection(kind)
        settings.remotePath += "/deep"
        let client = RemoteClient(connection: settings, password: "ftppass")
        let backend = try ProviderBackend(connection: settings, remote: client)
        var folderID = ProviderItem.rootID
        for _ in 0..<128 {
            let children = try await backend.children(of: folderID)
            XCTAssertEqual(children.map(\.name), ["d"])
            let child = try XCTUnwrap(children.first)
            XCTAssertTrue(child.isDirectory)
            folderID = child.id
        }
        let children = try await backend.children(of: folderID)
        XCTAssertEqual(children.map(\.name), ["leaf.txt"])
        let leaf = try XCTUnwrap(children.first)
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let destination = scratch.appendingPathComponent("leaf.txt")
        _ = try await backend.fetch(leaf.id, version: leaf.contentVersion, to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "deep payload\n")
        await client.close()
    }

    private func providerLargeTransfer(_ kind: RemoteProtocol) async throws {
        let settings = try connection(kind)
        let client = RemoteClient(connection: settings, password: "ftppass")
        let backend = try ProviderBackend(connection: settings, remote: client)
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source.bin")
        let destination = scratch.appendingPathComponent("download.bin")
        try writeLargeFile(source, mebibytes: 512)
        let name = "provider-large-\(UUID().uuidString).bin"
        let created = try await backend.create(parentID: ProviderItem.rootID, name: name,
                                               directory: false, contents: source, requestID: UUID().uuidString)
        XCTAssertEqual(created.size, 536_870_912)
        let moved = try await backend.modify(created.id, baseVersion: created.contentVersion,
                                             parentID: nil, name: name + ".moved", contents: nil)
        XCTAssertEqual(moved.id, created.id)
        _ = try await backend.fetch(moved.id, version: moved.contentVersion, to: destination)
        XCTAssertEqual(try digest(source), try digest(destination))
        try await backend.delete(moved.id, baseVersion: moved.contentVersion, recursive: false)
        let remaining = try await backend.children(of: ProviderItem.rootID, refresh: true)
        XCTAssertFalse(remaining.contains { $0.id == moved.id || $0.name == moved.name })
        await client.close()
    }

    func testOnDemandProviderIndexesLargeFolderWithoutHydratingOrCrawling() async throws {
        for kind in [RemoteProtocol.ftp, .sftp] {
            let connection = try connection(kind)
            let client = RemoteClient(connection: connection, password: "ftppass")
            let backend = try ProviderBackend(connection: connection, remote: client)
            let started = ContinuousClock.now
            let root = try await backend.children(of: ProviderItem.rootID)
            XCTAssertEqual(Set(root.map(\.name)), ["flat", "wide", "deep"])
            let flat = try XCTUnwrap(root.first { $0.name == "flat" })
            let items = try await backend.children(of: flat.id)
            XCTAssertEqual(items.count, 10_000)
            XCTAssertEqual(items.first { $0.name == "file9999.txt" }?.size, 13)
            let cachedNames = await backend.workingSet().map(\.name)
            XCTAssertEqual(cachedNames.count, 10_003)
            XCTAssertFalse(cachedNames.contains("branch0"))
            let anchor = await backend.anchor
            try await backend.refreshWorkingSet()
            let changes = try await backend.changes(since: anchor)
            XCTAssertTrue(changes.updated.isEmpty)
            XCTAssertTrue(changes.deleted.isEmpty)
            print("On-demand \(kind) browse and refresh of 10,000 files: \(started.duration(to: .now))")
            await client.close()
        }
    }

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

    private func writeLargeFile(_ url: URL, mebibytes: Int = 128) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var block = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        for chunk in 0..<mebibytes {
            block[0] = UInt8(truncatingIfNeeded: chunk)
            block[1] = UInt8(truncatingIfNeeded: chunk >> 8)
            try file.write(contentsOf: block)
        }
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
