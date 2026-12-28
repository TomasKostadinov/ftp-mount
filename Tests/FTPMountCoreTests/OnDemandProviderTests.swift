import Foundation
import XCTest
@testable import FTPMountCore

actor MemoryProviderRemote: ProviderRemote {
    var directories: [String: [FTPEntry]] = [
        "/data": [FTPEntry(name: "folder", kind: .directory, size: 0, modified: nil),
                  FTPEntry(name: "file.txt", kind: .file, size: 4, modified: Date(timeIntervalSince1970: 100))],
        "/data/folder": [FTPEntry(name: "nested.txt", kind: .file, size: 4, modified: nil)]
    ]
    var lists: [String] = []
    var downloads: [String] = []
    var writes: [String] = []
    var listingDelay: Duration?
    var activeListings = 0
    var peakListings = 0
    func list(path: String) async throws -> [FTPEntry] {
        lists.append(path)
        activeListings += 1
        peakListings = max(peakListings, activeListings)
        defer { activeListings -= 1 }
        if let listingDelay { try await Task.sleep(for: listingDelay) }
        return directories[path] ?? []
    }

    func prepareWideTree(count: Int) {
        directories["/data"] = (0..<count).map { FTPEntry(name: "folder\($0)", kind: .directory, size: 0, modified: nil) }
    }

    func beginRefreshMeasurement() {
        peakListings = 0
        lists = []
        listingDelay = .milliseconds(50)
    }
    func download(remotePath: String, to localURL: URL) async throws {
        downloads.append(remotePath)
        try Data("test".utf8).write(to: localURL)
    }
    func upload(localURL: URL, remotePath: String) async throws {
        writes.append("upload " + remotePath)
        let parent = (remotePath as NSString).deletingLastPathComponent
        let size = (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
        directories[parent, default: []].append(FTPEntry(name: (remotePath as NSString).lastPathComponent,
                                                          kind: .file, size: UInt64(size), modified: nil))
    }
    func createDirectory(path: String) async throws { writes.append("mkdir " + path) }
    func removeFile(path: String) async throws { writes.append("delete " + path) }
    func removeDirectory(path: String) async throws { writes.append("rmdir " + path) }
    func rename(from: String, to: String) async throws {
        writes.append("rename " + from + " " + to)
        let sourceParent = (from as NSString).deletingLastPathComponent
        let targetParent = (to as NSString).deletingLastPathComponent
        if let index = directories[sourceParent]?.firstIndex(where: { $0.name == (from as NSString).lastPathComponent }),
           let old = directories[sourceParent]?.remove(at: index) {
            directories[targetParent, default: []].append(FTPEntry(name: (to as NSString).lastPathComponent, kind: old.kind, size: old.size, modified: old.modified))
        }
        if let children = directories.removeValue(forKey: from) { directories[to] = children }
    }
    func close() async {}
    func changeFile() { directories["/data"]![1] = FTPEntry(name: "file.txt", kind: .file, size: 4, modified: Date(timeIntervalSince1970: 200)) }
}

final class OnDemandProviderTests: XCTestCase {
    func testWorkingSetRefreshOverlapsPreviouslyBrowsedFolders() async throws {
        let remote = MemoryProviderRemote()
        await remote.prepareWideTree(count: 12)
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let initial = try makeBackend(remote, state: state)
        let folders = try await initial.children(of: ProviderItem.rootID)
        for folder in folders.prefix(10) { _ = try await initial.children(of: folder.id) }
        let restarted = try makeBackend(remote, state: state)
        await remote.beginRefreshMeasurement()
        let start = ContinuousClock.now
        try await restarted.refreshWorkingSet()
        print("Working-set refresh (11 folders with 50 ms listing latency): \(start.duration(to: .now))")
        let peak = await remote.peakListings
        let paths = await remote.lists
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, 6)
        XCTAssertEqual(Set(paths), Set(["/data"] + folders.prefix(10).map { "/data/" + $0.name }))
    }

    func testRefreshingUnchangedLargeFolderKeepsPersistedIndexAndIdentifiers() async throws {
        let remote = MemoryProviderRemote()
        await remote.prepareWideTree(count: 10_000)
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let backend = try makeBackend(remote, state: state)
        let original = try await backend.children(of: ProviderItem.rootID)
        let before = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: state.path)

        try await backend.refreshWorkingSet()
        let current = try await backend.children(of: ProviderItem.rootID)
        XCTAssertEqual(original.count, 10_000)
        XCTAssertEqual(current, original)
        XCTAssertEqual(try state.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, before)
    }

    func testParallelRefreshKeepsChildrenOfMovedFolderAndReportsDeletions() async throws {
        let remote = MemoryProviderRemote()
        let backend = try makeBackend(remote)
        let root = try await backend.children(of: ProviderItem.rootID)
        let folder = try XCTUnwrap(root.first { $0.isDirectory })
        let nested = try await backend.children(of: folder.id)
        let leaf = try XCTUnwrap(nested.first)
        await remote.beginRefreshMeasurement()
        async let refresh: Void = backend.refreshWorkingSet()
        let moved = try await backend.modify(folder.id, baseVersion: folder.contentVersion,
                                              parentID: nil, name: "renamed", contents: nil)
        try await refresh
        let renamedChildren = try await backend.children(of: moved.id)
        XCTAssertEqual(renamedChildren, [leaf])
        let anchor = await backend.anchor
        try await backend.delete(folder.id, baseVersion: moved.contentVersion, recursive: true)
        let changes = try await backend.changes(since: anchor)
        XCTAssertEqual(Set(changes.deleted), [folder.id, leaf.id])
    }

    func makeBackend(_ remote: MemoryProviderRemote, readOnly: Bool = false, state: URL? = nil) throws -> ProviderBackend {
        var connection = FTPConnection()
        connection.remotePath = "/data"
        connection.readOnly = readOnly
        return try ProviderBackend(connection: connection, remote: remote, stateURL: state)
    }

    func testBrowsingOnlyListsRequestedFolderAndNeverDownloads() async throws {
        let remote = MemoryProviderRemote()
        let backend = try makeBackend(remote)
        let items = try await backend.children(of: ProviderItem.rootID)
        _ = try await backend.children(of: ProviderItem.rootID)
        let lists = await remote.lists
        let downloads = await remote.downloads
        XCTAssertEqual(lists, ["/data"], "Browsing must reuse fresh metadata and never crawl subfolders")
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertEqual(items.count, 2)
        let folder = try XCTUnwrap(items.first { $0.name == "folder" })
        _ = try await backend.children(of: folder.id)
        let nestedLists = await remote.lists
        XCTAssertEqual(nestedLists, ["/data", "/data/folder"])
    }

    func testFetchDownloadsExactlyOneRequestedFile() async throws {
        let remote = MemoryProviderRemote()
        let backend = try makeBackend(remote)
        let items = try await backend.children(of: ProviderItem.rootID)
        let file = try XCTUnwrap(items.first { !$0.isDirectory })
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try await backend.fetch(file.id, version: file.contentVersion, to: destination)
        let downloads = await remote.downloads
        XCTAssertEqual(downloads, ["/data/file.txt"])
        XCTAssertEqual(try Data(contentsOf: destination), Data("test".utf8))
    }

    func testCreatingEmptyFileUploadsZeroBytesAndReturnsTheNewItem() async throws {
        let remote = MemoryProviderRemote()
        let backend = try makeBackend(remote)

        let created = try await backend.create(parentID: ProviderItem.rootID, name: "empty.txt",
                                                directory: false, contents: nil, requestID: "empty-file")

        XCTAssertEqual(created.name, "empty.txt")
        XCTAssertFalse(created.isDirectory)
        XCTAssertEqual(created.size, 0)
        let writes = await remote.writes
        XCTAssertEqual(writes.count, 2)
        XCTAssertTrue(writes[0].hasPrefix("upload /data/.ftpmount-upload-"))
        XCTAssertTrue(writes[1].hasPrefix("rename /data/.ftpmount-upload-"))
        XCTAssertTrue(writes[1].hasSuffix(" /data/empty.txt"))
    }

    func testStableIdentifiersSurviveRestartAndDirectoryMove() async throws {
        let remote = MemoryProviderRemote()
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let backend = try makeBackend(remote, state: state)
        let items = try await backend.children(of: ProviderItem.rootID)
        let folder = try XCTUnwrap(items.first { $0.isDirectory })
        let children = try await backend.children(of: folder.id)
        let child = try XCTUnwrap(children.first)
        let moved = try await backend.modify(folder.id, baseVersion: folder.contentVersion,
                                             parentID: ProviderItem.rootID, name: "renamed", contents: nil)
        XCTAssertEqual(moved.id, folder.id)
        let restarted = try makeBackend(remote, state: state)
        let path = try await restarted.remotePath(for: child.id)
        XCTAssertEqual(path, "/data/renamed/nested.txt")
    }

    func testConflictDoesNotOverwriteRemoteFileAndChangesHaveAnchors() async throws {
        let remote = MemoryProviderRemote()
        let backend = try makeBackend(remote)
        let items = try await backend.children(of: ProviderItem.rootID)
        let file = try XCTUnwrap(items.first { !$0.isDirectory })
        let anchor = await backend.anchor
        await remote.changeFile()
        _ = try await backend.children(of: ProviderItem.rootID, refresh: true)
        let changes = try await backend.changes(since: anchor)
        XCTAssertTrue(changes.updated.contains { $0.id == file.id })
        do {
            _ = try await backend.modify(file.id, baseVersion: file.contentVersion,
                                          parentID: nil, name: nil, contents: URL(fileURLWithPath: "/unused"))
            XCTFail("Must reject stale writes")
        } catch ProviderError.conflict {}
        let writes = await remote.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testReadOnlyAndUnsafeNamesCannotWrite() async throws {
        let remote = MemoryProviderRemote()
        let backend = try makeBackend(remote, readOnly: true)
        do {
            _ = try await backend.create(parentID: ProviderItem.rootID, name: "new", directory: true, contents: nil, requestID: "request")
            XCTFail("Read-only provider must reject writes")
        } catch ProviderError.readOnly {}
        let writable = try makeBackend(remote)
        for name in ["..", "../escape", "bad\ncommand", "bad\rcommand", "bad\0name"] {
            do {
                _ = try await writable.create(parentID: ProviderItem.rootID, name: name, directory: true, contents: nil, requestID: name)
                XCTFail("Unsafe name accepted")
            } catch ProviderError.invalidName {}
        }
        let writes = await remote.writes
        XCTAssertTrue(writes.isEmpty)
    }
}
