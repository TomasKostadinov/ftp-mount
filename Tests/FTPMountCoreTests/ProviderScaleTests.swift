import Foundation
import XCTest
@testable import FTPMountCore

private actor LargeDirectoryServer: ProviderRemote {
    enum Failure: Error { case listingUnavailable }
    let branches = 2_048
    let filesPerBranch = 32
    var replacesFolder = false
    var fails = false
    var stoppedAtListing = false
    var stall = false
    var downloaded: [String] = []

    func replaceFirstFolderWithFile() { replacesFolder = true }
    func failListing(_ value: Bool) { fails = value }
    func stallListings(_ value: Bool) { stall = value }

    func list(path: String) async throws -> [FTPEntry] {
        if fails { throw Failure.listingUnavailable }
        if stall {
            stoppedAtListing = true
            try await Task.sleep(for: .seconds(60))
        }
        if path == "/" {
            return (0..<branches).map { number in
                FTPEntry(name: "branch\(number)", kind: number == 0 && replacesFolder ? .file : .directory,
                         size: 0, modified: nil)
            }
        }
        return (0..<filesPerBranch).map {
            FTPEntry(name: "file\($0).bin", kind: .file, size: 5_000_000_000 + UInt64($0), modified: nil)
        }
    }

    func download(remotePath: String, to localURL: URL) async throws {
        downloaded.append(remotePath)
        try Data(remotePath.utf8).write(to: localURL)
    }

    func upload(localURL: URL, remotePath: String) async throws { throw ProviderError.unsupported }
    func createDirectory(path: String) async throws { throw ProviderError.unsupported }
    func removeFile(path: String) async throws { throw ProviderError.unsupported }
    func removeDirectory(path: String) async throws { throw ProviderError.unsupported }
    func rename(from: String, to: String) async throws { throw ProviderError.unsupported }
    func close() async {}
}

final class ProviderScaleTests: XCTestCase {
    func testCancellingWideRefreshLeavesThePreviousAnchorAndCanRetry() async throws {
        let server = LargeDirectoryServer()
        let backend = try ProviderBackend(connection: FTPConnection(), remote: server)
        let folders = try await backend.children(of: ProviderItem.rootID)
        for folder in folders.prefix(24) { _ = try await backend.children(of: folder.id) }
        let anchor = await backend.anchor
        await server.stallListings(true)
        let refresh = Task { try await backend.refreshWorkingSet() }
        defer { refresh.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await !server.stoppedAtListing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let reachedServer = await server.stoppedAtListing
        XCTAssertTrue(reachedServer)
        let cancelled = ContinuousClock.now
        refresh.cancel()
        do {
            try await refresh.value
            XCTFail("Expected refresh cancellation")
        } catch is CancellationError {}
        XCTAssertLessThan(cancelled.duration(to: .now), .seconds(2))
        let changes = try await backend.changes(since: anchor)
        XCTAssertEqual(changes.anchor, anchor)
        XCTAssertTrue(changes.updated.isEmpty)
        XCTAssertTrue(changes.deleted.isEmpty)
        await server.stallListings(false)
        try await backend.refreshWorkingSet()
        let retried = await backend.anchor
        XCTAssertEqual(retried, anchor)
    }

    func testWideBrowseAndRestartKeepOnlyRequestedBranchesAndTheirStableIDs() async throws {
        let server = LargeDirectoryServer()
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let connection = FTPConnection()
        let backend = try ProviderBackend(connection: connection, remote: server, stateURL: state)
        let folders = try await backend.children(of: ProviderItem.rootID)
        XCTAssertEqual(folders.count, 2_048)
        let paths = ["branch0", "branch47", "branch2047"]
        var known = [ProviderItem]()
        for path in paths {
            let folder = try XCTUnwrap(folders.first { $0.name == path })
            let files = try await backend.children(of: folder.id)
            XCTAssertEqual(Set(files.map(\.name)), Set((0..<32).map { "file\($0).bin" }))
            known += files
        }
        let restarted = try ProviderBackend(connection: connection, remote: server, stateURL: state)
        let anchor = await restarted.anchor
        try await restarted.refreshWorkingSet()
        let changes = try await restarted.changes(since: anchor)
        XCTAssertTrue(changes.updated.isEmpty)
        XCTAssertTrue(changes.deleted.isEmpty)
        let workingSet = await restarted.workingSet()
        XCTAssertEqual(Set(workingSet.map(\.id)), Set((folders + known).map(\.id)))

        let target = try XCTUnwrap(known.last)
        let path = try await restarted.remotePath(for: target.id)
        let destination = state.appendingPathExtension("download")
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try await restarted.fetch(target.id, version: target.contentVersion, to: destination)
        let downloads = await server.downloaded
        XCTAssertEqual(downloads, [path])
        XCTAssertEqual(try Data(contentsOf: destination), Data(path.utf8))
    }

    func testFailedRefreshPreservesLargeWorkingSetAcrossRestart() async throws {
        let server = LargeDirectoryServer()
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let connection = FTPConnection()
        let backend = try ProviderBackend(connection: connection, remote: server, stateURL: state)
        let folders = try await backend.children(of: ProviderItem.rootID)
        for folder in folders.prefix(24) { _ = try await backend.children(of: folder.id) }
        let before = await backend.workingSet()
        XCTAssertEqual(before.count, 2_816)
        let anchor = await backend.anchor

        await server.failListing(true)
        do {
            try await backend.refreshWorkingSet()
            XCTFail("Expected server listing failure")
        } catch LargeDirectoryServer.Failure.listingUnavailable {}

        let restarted = try ProviderBackend(connection: connection, remote: server, stateURL: state)
        let after = await restarted.workingSet()
        XCTAssertEqual(after.sorted { $0.id < $1.id }, before.sorted { $0.id < $1.id })
        let changes = try await restarted.changes(since: anchor)
        XCTAssertTrue(changes.updated.isEmpty)
        XCTAssertTrue(changes.deleted.isEmpty)
        await server.failListing(false)
        try await restarted.refreshWorkingSet()
        let recovered = await restarted.workingSet()
        XCTAssertEqual(recovered.count, before.count)
    }

    func testReplacingFolderWithFileRemovesIndexedDescendants() async throws {
        let server = LargeDirectoryServer()
        let backend = try ProviderBackend(connection: FTPConnection(), remote: server)
        let root = try await backend.children(of: ProviderItem.rootID)
        let folder = try XCTUnwrap(root.first { $0.name == "branch0" })
        let descendants = try await backend.children(of: folder.id)
        XCTAssertEqual(descendants.count, 32)
        let anchor = await backend.anchor

        await server.replaceFirstFolderWithFile()
        let refreshed = try await backend.children(of: ProviderItem.rootID, refresh: true)
        let replacement = try XCTUnwrap(refreshed.first { $0.name == "branch0" })
        XCTAssertFalse(replacement.isDirectory)
        XCTAssertNotEqual(replacement.id, folder.id)
        XCTAssertEqual(refreshed.count, 2_048)
        let changes = try await backend.changes(since: anchor)
        XCTAssertEqual(Set(changes.deleted), Set(descendants.map(\.id) + [folder.id]))
        XCTAssertEqual(changes.updated, [replacement])
    }
}
