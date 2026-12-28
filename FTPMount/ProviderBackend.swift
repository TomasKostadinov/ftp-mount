import Foundation

protocol ProviderRemote: RemoteReading {
    func upload(localURL: URL, remotePath: String) async throws
    func createDirectory(path: String) async throws
    func removeFile(path: String) async throws
    func removeDirectory(path: String) async throws
    func rename(from: String, to: String) async throws
    func close() async
}

extension RemoteClient: ProviderRemote {}

enum ProviderError: Error {
    case noSuchItem, invalidName, readOnly, conflict, collision, notEmpty, invalidAnchor, unsupported
}

struct ProviderItem: Codable, Equatable, Sendable {
    static let rootID = "root"
    let id: String
    var parentID: String
    var name: String
    var isDirectory: Bool
    var size: UInt64
    var modified: Date?
    var revision: Int
    var contentVersion: Data {
        Data("\(isDirectory):\(size):\(modified?.timeIntervalSince1970 ?? 0)".utf8)
    }
    var metadataVersion: Data { Data("\(parentID)/\(name):\(revision)".utf8) }
}

struct ProviderChanges: Sendable {
    let updated: [ProviderItem]
    let deleted: [String]
    let anchor: Int
}

/// Stores metadata only. File contents are owned and cached by macOS File Provider.
actor ProviderBackend {
    private struct Index: Codable {
        var items: [String: ProviderItem] = [:]
        var listedFolders: Set<String> = []
        var deleted: [String: Int] = [:]
        var receipts: [String: String] = [:]
        var revision = 0
    }
    private let connection: FTPConnection
    private let remote: any ProviderRemote
    private let stateURL: URL?
    private let event: @Sendable (TransferRecord) -> Void
    private var index: Index
    private var childIDs: [String: Set<String>] = [:]
    private var dirty = false
    private var refreshed: [String: Date] = [:]
    private var mutationGeneration = 0
    // Actor methods can reenter across network awaits. Serialize metadata transactions explicitly.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(connection: FTPConnection, remote: any ProviderRemote, stateURL: URL? = nil,
         event: @escaping @Sendable (TransferRecord) -> Void = { _ in }) throws {
        self.connection = connection
        self.remote = remote
        self.stateURL = stateURL
        self.event = event
        if let stateURL, FileManager.default.fileExists(atPath: stateURL.path) {
            index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: stateURL))
        } else {
            index = Index()
            index.items[ProviderItem.rootID] = ProviderItem(id: ProviderItem.rootID, parentID: ProviderItem.rootID,
                name: connection.safeVolumeName, isDirectory: true, size: 0, revision: 0)
        }
        for item in index.items.values where item.id != ProviderItem.rootID {
            childIDs[item.parentID, default: []].insert(item.id)
        }
    }

    var anchor: Int { index.revision }
    func item(_ id: String) throws -> ProviderItem {
        guard let item = index.items[id] else { throw ProviderError.noSuchItem }
        return item
    }

    func remotePath(for id: String) throws -> String {
        if id == ProviderItem.rootID { return connection.normalizedRemotePath }
        let value = try item(id)
        return try joined(remotePath(for: value.parentID), value.name)
    }

    func children(of id: String, refresh: Bool = false) async throws -> [ProviderItem] {
        while true {
            let request = try await listingRequest(id, refresh: refresh)
            guard let request else { return cachedChildren(id) }
            let entries = try await remote.list(path: request.path)
            if let result = try await finishListing(id, request: request, entries: entries) { return result }
        }
    }

    private struct ListingRequest {
        let path: String
        let generation: Int
        let started: Date
    }

    private func listingRequest(_ id: String, refresh: Bool) async throws -> ListingRequest? {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard try item(id).isDirectory else { throw ProviderError.noSuchItem }
        if !refresh, let date = refreshed[id], Date().timeIntervalSince(date) < Double(max(5, connection.refreshInterval)) {
            return nil
        }
        return ListingRequest(path: try remotePath(for: id), generation: mutationGeneration, started: Date())
    }

    private func finishListing(_ id: String, request: ListingRequest, entries: [FTPEntry]) async throws -> [ProviderItem]? {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard request.generation == mutationGeneration, (try? remotePath(for: id)) == request.path else { return nil }
        if let latest = refreshed[id], latest >= request.started { return cachedChildren(id) }
        return try applyListing(entries, to: id, started: request.started)
    }

    /// Called by mutations while they own the transaction, so checks and writes stay ordered.
    private func listForMutation(_ id: String) async throws -> [ProviderItem] {
        guard try item(id).isDirectory else { throw ProviderError.noSuchItem }
        let started = Date()
        let entries = try await remote.list(path: remotePath(for: id))
        try Task.checkCancellation()
        return try applyListing(entries, to: id, started: started)
    }

    private func applyListing(_ entries: [FTPEntry], to id: String, started: Date) throws -> [ProviderItem] {
        let existing = Dictionary(uniqueKeysWithValues: childrenUnsorted(id).map { ($0.name, $0) })
        var seen = Set<String>()
        for entry in entries {
            // Symlink traversal can escape the configured remote root; never expose it as a writable file.
            guard entry.kind != .link, (try? validateName(entry.name)) != nil else { continue }
            guard seen.insert(entry.name).inserted else { continue }
            let isDirectory = entry.kind == .directory
            var old = existing[entry.name]
            if let previous = old, previous.isDirectory != isDirectory {
                removeFromIndex(previous.id)
                old = nil
            }
            var value = ProviderItem(id: old?.id ?? UUID().uuidString, parentID: id, name: entry.name,
                                     isDirectory: isDirectory, size: entry.size,
                                     modified: entry.modified, revision: old?.revision ?? 0)
            if old != value {
                index.revision += 1
                value.revision = index.revision
                store(value)
            }
        }
        for old in existing.values where !seen.contains(old.name) { removeFromIndex(old.id) }
        if index.listedFolders.insert(id).inserted { dirty = true }
        try persist()
        refreshed[id] = started
        return cachedChildren(id)
    }

    private func cachedChildren(_ id: String) -> [ProviderItem] {
        childrenUnsorted(id)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func childrenUnsorted(_ id: String) -> [ProviderItem] {
        (childIDs[id] ?? []).compactMap { index.items[$0] }
    }

    private func store(_ item: ProviderItem) {
        if let old = index.items[item.id], old.parentID != item.parentID {
            childIDs[old.parentID]?.remove(item.id)
        }
        childIDs[item.parentID, default: []].insert(item.id)
        index.items[item.id] = item
        dirty = true
    }

    func workingSet() -> [ProviderItem] { Array(index.items.values).filter { $0.id != ProviderItem.rootID } }

    /// Poll only directories already browsed, never descend into unseen folders.
    func refreshWorkingSet() async throws {
        let folders = Array(index.listedFolders)
        try await BoundedWork.forEach(folders, concurrency: 6) { id in
            do { _ = try await self.children(of: id, refresh: true) }
            catch ProviderError.noSuchItem { /* The parent listing removed this folder. */ }
        }
    }

    func changes(since anchor: Int) throws -> ProviderChanges {
        guard anchor >= 0, anchor <= index.revision else { throw ProviderError.invalidAnchor }
        return ProviderChanges(updated: index.items.values.filter { $0.revision > anchor },
                               deleted: index.deleted.filter { $0.value > anchor }.map(\.key), anchor: index.revision)
    }

    func fetch(_ id: String, version: Data?, to destination: URL) async throws -> ProviderItem {
        let value = try item(id)
        guard !value.isDirectory else { throw ProviderError.unsupported }
        if let version, version != value.contentVersion { throw ProviderError.conflict }
        let path = try remotePath(for: id)
        try await transfer(.download, path: path) { try await self.remote.download(remotePath: path, to: destination) }
        return value
    }

    func create(parentID: String, name: String, directory: Bool, contents: URL?, requestID: String,
                mayAlreadyExist: Bool = false) async throws -> ProviderItem {
        await acquire()
        defer { release() }
        try writable()
        mutationGeneration += 1
        try validateName(name)
        if let id = index.receipts[requestID], let value = index.items[id] { return value }
        let siblings = try await listForMutation(parentID)
        if let existing = siblings.first(where: { $0.name == name }) {
            if mayAlreadyExist && (directory || contents == nil) && existing.isDirectory == directory { return existing }
            throw ProviderError.collision
        }
        let path = try joined(remotePath(for: parentID), name)
        var createdSize = 0
        if directory {
            try await transfer(.createDirectory, path: path) { try await self.remote.createDirectory(path: path) }
        } else {
            let source = contents ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("ftpmount-empty-" + UUID().uuidString)
            if contents == nil { try Data().write(to: source, options: .atomic) }
            defer { if contents == nil { try? FileManager.default.removeItem(at: source) } }
            createdSize = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            try await atomicUpload(source, path: path)
        }
        index.revision += 1
        let value = ProviderItem(id: UUID().uuidString, parentID: parentID, name: name, isDirectory: directory,
                                 size: UInt64(createdSize), modified: Date(), revision: index.revision)
        store(value)
        index.receipts[requestID] = value.id
        refreshed[parentID] = nil
        try persist()
        _ = try await listForMutation(parentID)
        return try item(value.id)
    }

    func modify(_ id: String, baseVersion: Data, parentID: String?, name: String?, contents: URL?) async throws -> ProviderItem {
        await acquire()
        defer { release() }
        try writable()
        mutationGeneration += 1
        var value = try item(id)
        guard id != ProviderItem.rootID else { throw ProviderError.readOnly }
        _ = try await listForMutation(value.parentID)
        value = try item(id)
        guard value.isDirectory || value.contentVersion == baseVersion else { throw ProviderError.conflict }
        let destinationParent = parentID ?? value.parentID
        let destinationName = name ?? value.name
        try validateName(destinationName)
        var ancestor = destinationParent
        while ancestor != ProviderItem.rootID {
            guard ancestor != id else { throw ProviderError.invalidName }
            ancestor = try item(ancestor).parentID
        }
        let originalPath = try remotePath(for: id)
        let destinationPath = try joined(remotePath(for: destinationParent), destinationName)
        if originalPath != destinationPath {
            let siblings = try await listForMutation(destinationParent)
            guard !siblings.contains(where: { $0.name == destinationName && $0.id != id }) else { throw ProviderError.collision }
            try await transfer(.move, path: originalPath) {
                try await self.remote.rename(from: originalPath, to: destinationPath)
            }
            value.parentID = destinationParent
            value.name = destinationName
            index.revision += 1
            value.revision = index.revision
            store(value)
            // Persist the successful rename even if the following upload fails.
            try persist()
        }
        if let contents {
            guard !value.isDirectory else { throw ProviderError.unsupported }
            try await atomicUpload(contents, path: destinationPath)
            value.size = UInt64(try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            value.modified = Date()
        }
        index.revision += 1
        value.revision = index.revision
        store(value)
        refreshed[value.parentID] = nil
        try persist()
        _ = try await listForMutation(value.parentID)
        return try item(id)
    }

    func delete(_ id: String, baseVersion: Data, recursive: Bool) async throws {
        await acquire()
        defer { release() }
        try writable()
        mutationGeneration += 1
        guard id != ProviderItem.rootID else { throw ProviderError.readOnly }
        guard let before = index.items[id] else { return }
        _ = try await listForMutation(before.parentID)
        guard let value = index.items[id] else { return }
        guard value.isDirectory || value.contentVersion == baseVersion else { throw ProviderError.conflict }
        let path = try remotePath(for: id)
        try await deleteRemote(path, directory: value.isDirectory, recursive: recursive)
        removeFromIndex(id)
        refreshed[value.parentID] = nil
        try persist()
    }

    private func deleteRemote(_ path: String, directory: Bool, recursive: Bool) async throws {
        if directory {
            let children = try await remote.list(path: path)
            if !recursive && !children.isEmpty { throw ProviderError.notEmpty }
            for child in children {
                try validateName(child.name)
                try await deleteRemote(joined(path, child.name), directory: child.kind == .directory, recursive: true)
            }
            try await transfer(.delete, path: path) { try await self.remote.removeDirectory(path: path) }
        } else {
            try await transfer(.delete, path: path) { try await self.remote.removeFile(path: path) }
        }
    }

    private func atomicUpload(_ contents: URL, path: String) async throws {
        let temporary = (path as NSString).deletingLastPathComponent + "/.ftpmount-upload-" + UUID().uuidString
        do {
            try await transfer(.upload, path: path) {
                try await self.remote.upload(localURL: contents, remotePath: temporary)
                try await self.remote.rename(from: temporary, to: path)
            }
        } catch {
            // A failed transfer must never replace the previous remote contents.
            try? await remote.removeFile(path: temporary)
            throw error
        }
    }

    private func transfer(_ operation: TransferOperation, path: String,
                          work: () async throws -> Void) async throws {
        var record = TransferRecord(connectionID: connection.id, operation: operation, path: path)
        event(record)
        do {
            try Task.checkCancellation()
            try await work()
            record.status = .successful
            record.finishedAt = Date()
            record.messages.append("Completed")
            event(record)
        } catch {
            record.status = error is CancellationError ? .cancelled : .failed
            record.finishedAt = Date()
            record.errorMessage = error.localizedDescription
            record.messages.append(error.localizedDescription)
            event(record)
            throw error
        }
    }

    private func removeFromIndex(_ id: String) {
        var pending = [id]
        while let current = pending.popLast() {
            pending.append(contentsOf: childIDs.removeValue(forKey: current) ?? [])
            if let item = index.items.removeValue(forKey: current) { childIDs[item.parentID]?.remove(current) }
            index.revision += 1
            index.deleted[current] = index.revision
            index.listedFolders.remove(current)
            refreshed[current] = nil
        }
        dirty = true
    }

    private func writable() throws { try Task.checkCancellation(); if connection.readOnly { throw ProviderError.readOnly } }
    private func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw ProviderError.invalidName }
    }
    private func joined(_ parent: String, _ name: String) throws -> String {
        try validateName(name)
        return (parent == "/" ? "" : parent) + "/" + name
    }
    private func persist() throws {
        guard dirty, let stateURL else { return }
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: stateURL, options: .atomic)
        dirty = false
    }
    private func acquire() async {
        if busy { await withCheckedContinuation { waiters.append($0) } }
        else { busy = true }
    }
    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
    func close() async { await remote.close() }
}
