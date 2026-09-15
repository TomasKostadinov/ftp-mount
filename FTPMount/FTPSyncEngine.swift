import Foundation

private struct SyncRecord: Codable, Equatable {
    var isDirectory: Bool
    var size: UInt64
    var modifiedAt: Date?
}

private struct SyncManifest: Codable {
    var entries: [String: SyncRecord] = [:]
}

actor FTPSyncEngine {
    typealias Progress = (String) async -> Void
    typealias EventHandler = (TransferRecord) async -> Void

    private let connection: FTPConnection
    private let client: RemoteClient
    private let rootURL: URL
    private let manifestURL: URL
    private let eventHandler: EventHandler
    private let fileManager = FileManager.default
    private var manifest = SyncManifest()

    init(connection: FTPConnection, password: String, rootURL: URL, manifestURL: URL? = nil,
         eventHandler: @escaping EventHandler = { _ in }) {
        self.connection = connection
        self.client = RemoteClient(connection: connection, password: password)
        self.rootURL = rootURL
        self.manifestURL = manifestURL ?? rootURL.deletingLastPathComponent().appendingPathComponent("manifest.json")
        self.eventHandler = eventHandler
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: self.manifestURL),
           let decoded = try? decoder.decode(SyncManifest.self, from: data) {
            self.manifest = decoded
        }
    }

    func test() async throws {
        try await client.test()
    }

    /// Makes the cache match the server before Finder sees the mount.
    func initialPull(progress: Progress) async throws {
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        if !manifest.entries.isEmpty {
            await progress("Uploading pending changes…")
            try await pushLocalChanges(progress: progress)
        }
        await progress("Reading server…")
        let remote = try await remoteSnapshot(progress: progress)

        for path in remote.keys.sorted(by: directoryFirst(remote: remote)) {
            guard let record = remote[path] else { continue }
            let local = localURL(for: path)
            if record.isDirectory {
                try fileManager.createDirectory(at: local, withIntermediateDirectories: true)
            } else if needsDownload(path: path, remote: record) {
                await progress("Downloading \(path)…")
                try await performTransfer(.download, path: path) {
                    try await self.client.download(remotePath: self.remotePath(for: path), to: local)
                }
                if let modifiedAt = record.modifiedAt {
                    try? fileManager.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: local.path)
                }
            }
        }

        // Remove only items known by the previous manifest. Untracked local work is preserved.
        let vanished = Set(manifest.entries.keys).subtracting(remote.keys)
            .sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        for path in vanished {
            let local = localURL(for: path)
            if fileManager.fileExists(atPath: local.path) { try fileManager.removeItem(at: local) }
        }
        // Track local mtimes after the download. This makes same-size local edits detectable.
        manifest.entries = try localSnapshot()
        try saveManifest()
    }

    /// Uploads local Finder changes, then pulls remote changes made by other clients.
    func reconcile(progress: Progress) async throws {
        try await pushLocalChanges(progress: progress)
        try await pullRemoteChanges(progress: progress)
    }

    func pushLocalChanges(progress: Progress) async throws {
        guard !connection.readOnly else { return }
        let local = try localSnapshot()
        let previous = manifest.entries
        var updated = previous
        var failures: [Error] = []

        let createdDirectories = local.keys.filter {
            local[$0]?.isDirectory == true && previous[$0] == nil
        }.sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }
        for path in createdDirectories {
            await progress("Creating \(path)…")
            do {
                try await performTransfer(.createDirectory, path: path) {
                    try await self.client.createDirectory(path: self.remotePath(for: path))
                }
                updated[path] = local[path]
            } catch { failures.append(error) }
        }

        let newFiles = local.keys.filter { path in
            local[path]?.isDirectory == false && previous[path] == nil
        }.sorted()
        let removedFileCandidates = previous.keys.filter { path in
            local[path] == nil && previous[path]?.isDirectory == false
        }.sorted()
        var movedFrom = Set<String>()
        var movedTo = Set<String>()
        for destination in newFiles {
            guard let destinationRecord = local[destination] else { continue }
            let candidates = removedFileCandidates.filter {
                !movedFrom.contains($0) && recordsEquivalent(previous[$0], destinationRecord)
            }
            guard candidates.count == 1, let source = candidates.first else { continue }
            await progress("Moving \(source) to \(destination)…")
            do {
                try await performTransfer(.move, path: source, destination: destination) {
                    try await self.client.rename(from: self.remotePath(for: source),
                                                 to: self.remotePath(for: destination))
                }
                updated.removeValue(forKey: source)
                updated[destination] = destinationRecord
                movedFrom.insert(source)
                movedTo.insert(destination)
            } catch { failures.append(error) }
        }

        let changedFiles = local.keys.filter { path in
            guard let current = local[path], !current.isDirectory else { return false }
            return !movedTo.contains(path) && !recordsEquivalent(previous[path], current)
        }.sorted()
        for path in changedFiles {
            await progress("Uploading \(path)…")
            do {
                try await performTransfer(.upload, path: path) {
                    try await self.client.upload(localURL: self.localURL(for: path),
                                                 remotePath: self.remotePath(for: path))
                }
                updated[path] = local[path]
            } catch { failures.append(error) }
        }

        let removedFiles = previous.keys.filter { path in
            local[path] == nil && previous[path]?.isDirectory == false && !movedFrom.contains(path)
        }.sorted()
        for path in removedFiles {
            await progress("Deleting \(path)…")
            do {
                try await performTransfer(.delete, path: path) {
                    try await self.client.removeFile(path: self.remotePath(for: path))
                }
                updated.removeValue(forKey: path)
            } catch { failures.append(error) }
        }

        let removedDirectories = previous.keys.filter { path in
            local[path] == nil && previous[path]?.isDirectory == true
        }.sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        for path in removedDirectories {
            await progress("Removing \(path)…")
            do {
                try await performTransfer(.delete, path: path) {
                    try await self.client.removeDirectory(path: self.remotePath(for: path))
                }
                updated.removeValue(forKey: path)
            } catch { failures.append(error) }
        }

        manifest.entries = updated
        try saveManifest()
        if let failure = failures.first { throw failure }
    }

    private func pullRemoteChanges(progress: Progress) async throws {
        let remote = try await remoteSnapshot(progress: progress)
        for path in remote.keys.sorted(by: directoryFirst(remote: remote)) {
            guard let record = remote[path] else { continue }
            let local = localURL(for: path)
            if record.isDirectory {
                try fileManager.createDirectory(at: local, withIntermediateDirectories: true)
            } else if !recordsEquivalent(manifest.entries[path], record) || !fileManager.fileExists(atPath: local.path) {
                await progress("Refreshing \(path)…")
                try await performTransfer(.download, path: path) {
                    try await self.client.download(remotePath: self.remotePath(for: path), to: local)
                }
            }
        }
        let vanished = Set(manifest.entries.keys).subtracting(remote.keys)
            .sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        for path in vanished {
            let local = localURL(for: path)
            if fileManager.fileExists(atPath: local.path) { try fileManager.removeItem(at: local) }
        }
        manifest.entries = try localSnapshot()
        try saveManifest()
    }

    private func remoteSnapshot(progress: Progress) async throws -> [String: SyncRecord] {
        var result: [String: SyncRecord] = [:]
        var pending: [String] = [""]
        while let relativeDirectory = pending.popLast() {
            let display = relativeDirectory.isEmpty ? "/" : relativeDirectory
            await progress("Listing \(display)…")
            let entries = try await retryOperation {
                try await self.client.list(path: self.remotePath(for: relativeDirectory))
            }
            for entry in entries {
                if relativeDirectory.isEmpty && Self.ignoredVolumeNames.contains(entry.name) { continue }
                let relative = relativeDirectory.isEmpty ? entry.name : relativeDirectory + "/" + entry.name
                guard safeRelativePath(relative) != nil else { throw FTPClientError.unsafePath }
                let isDirectory = entry.kind == .directory
                result[relative] = SyncRecord(isDirectory: isDirectory, size: entry.size, modifiedAt: entry.modified)
                if isDirectory { pending.append(relative) }
            }
        }
        return result
    }

    private func localSnapshot() throws -> [String: SyncRecord] {
        var result: [String: SyncRecord] = [:]
        guard let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else { return result }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            let path = String(url.path.dropFirst(rootURL.path.count + 1))
            guard safeRelativePath(path) != nil else { continue }
            guard !Self.ignoredVolumeNames.contains(path.split(separator: "/").first.map(String.init) ?? "") else {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            result[path] = SyncRecord(isDirectory: values.isDirectory == true,
                                      size: UInt64(values.fileSize ?? 0),
                                      modifiedAt: values.contentModificationDate?.roundedToSecond)
        }
        return result
    }

    private func needsDownload(path: String, remote: SyncRecord) -> Bool {
        guard fileManager.fileExists(atPath: localURL(for: path).path) else { return true }
        return !recordsEquivalent(manifest.entries[path], remote)
    }

    private func recordsEquivalent(_ lhs: SyncRecord?, _ rhs: SyncRecord) -> Bool {
        guard let lhs, lhs.isDirectory == rhs.isDirectory else { return false }
        if lhs.isDirectory { return true }
        guard lhs.size == rhs.size else { return false }
        guard let leftDate = lhs.modifiedAt, let rightDate = rhs.modifiedAt else { return true }
        return abs(leftDate.timeIntervalSince(rightDate)) < 0.001
    }

    private func localURL(for relativePath: String) -> URL {
        guard let safe = safeRelativePath(relativePath) else { return rootURL }
        return safe.reduce(rootURL) { $0.appendingPathComponent($1, isDirectory: false) }
    }

    private func safeRelativePath(_ path: String) -> [String]? {
        let pieces = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !pieces.contains(".."), !pieces.contains("."), pieces.allSatisfy({ !$0.contains("\0") }) else { return nil }
        return pieces
    }

    private func remotePath(for relativePath: String) -> String {
        let base = connection.normalizedRemotePath
        guard !relativePath.isEmpty else { return base }
        return (base == "/" ? "" : base) + "/" + relativePath
    }

    private func directoryFirst(remote: [String: SyncRecord]) -> (String, String) -> Bool {
        { lhs, rhs in
            let leftDirectory = remote[lhs]?.isDirectory == true
            let rightDirectory = remote[rhs]?.isDirectory == true
            if leftDirectory != rightDirectory { return leftDirectory }
            let leftDepth = lhs.split(separator: "/").count
            let rightDepth = rhs.split(separator: "/").count
            return leftDepth == rightDepth ? lhs < rhs : leftDepth < rightDepth
        }
    }

    private func performTransfer(_ operation: TransferOperation, path: String, destination: String? = nil,
                                 work: () async throws -> Void) async throws {
        var record = TransferRecord(connectionID: connection.id, operation: operation,
                                    path: path, destination: destination)
        await eventHandler(record)
        for attempt in 1...record.maximumAttempts {
            record.attempt = attempt
            if attempt > 1 {
                record.status = .retrying
                record.messages.append("Retry \(attempt - 1) of \(record.maximumAttempts - 1) started after delay")
                await eventHandler(record)
            }
            do {
                try await work()
                record.status = .successful
                record.finishedAt = Date()
                record.errorMessage = nil
                record.messages.append("Completed successfully on attempt \(attempt)")
                await eventHandler(record)
                return
            } catch {
                let helpful = ConnectionDiagnostics.message(for: error, connection: connection)
                record.errorMessage = helpful
                record.messages.append("Attempt \(attempt) failed: \(helpful)")
                if attempt < record.maximumAttempts && ConnectionDiagnostics.shouldRetry(error) {
                    record.status = .retrying
                    await eventHandler(record)
                    try await Task.sleep(for: .seconds(attempt == 1 ? 1 : 2))
                    continue
                }
                record.status = .failed
                record.finishedAt = Date()
                await eventHandler(record)
                throw error
            }
        }
    }

    private func retryOperation<T>(_ work: () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 1...3 {
            do { return try await work() }
            catch {
                lastError = error
                guard attempt < 3, ConnectionDiagnostics.shouldRetry(error) else { throw error }
                try await Task.sleep(for: .seconds(attempt == 1 ? 1 : 2))
            }
        }
        throw lastError ?? FTPClientError.invalidHost
    }

    private func saveManifest() throws {
        try fileManager.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    private static let ignoredVolumeNames: Set<String> = [
        ".DocumentRevisions-V100", ".Spotlight-V100", ".TemporaryItems", ".Trashes",
        ".DS_Store", ".fseventsd", ".metadata_never_index", ".VolumeIcon.icns"
    ]
}

private extension Date {
    var roundedToSecond: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded()) }
}
