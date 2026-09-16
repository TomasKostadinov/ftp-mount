import Foundation

private struct SyncRecord: Codable, Equatable, Sendable {
    var isDirectory: Bool
    var size: UInt64
    var modifiedAt: Date?
}

private struct SyncManifest: Codable {
    var entries: [String: SyncRecord] = [:]
}

actor FTPSyncEngine {
    typealias Progress = @Sendable (String) async -> Void
    typealias EventHandler = (TransferRecord) async -> Void

    private let connection: FTPConnection
    private let client: RemoteClient
    private let reader: any RemoteReading
    private let rootURL: URL
    private let manifestURL: URL
    private let eventHandler: EventHandler
    private let fileManager = FileManager.default
    private var manifest = SyncManifest()

    init(connection: FTPConnection, password: String, rootURL: URL, manifestURL: URL? = nil,
         reader: (any RemoteReading)? = nil,
         eventHandler: @escaping EventHandler = { _ in }) {
        self.connection = connection
        let client = RemoteClient(connection: connection, password: password)
        self.client = client
        self.reader = reader ?? client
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

    func close() async { await client.close() }

    /// Makes the cache match the server before Finder sees the mount.
    func initialPull(progress: @escaping Progress) async throws {
        try Task.checkCancellation()
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        if !manifest.entries.isEmpty {
            await progress("Uploading pending changes…")
            try await pushLocalChanges(progress: progress)
        }
        await progress("Reading server…")
        let remote = try await remoteSnapshot(progress: progress)

        try await downloadChanges(remote, progress: progress)

        // Remove only items known by the previous manifest. Untracked local work is preserved.
        let vanished = Set(manifest.entries.keys).subtracting(remote.keys)
            .sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        for path in vanished {
            try Task.checkCancellation()
            let local = localURL(for: path)
            if fileManager.fileExists(atPath: local.path) { try fileManager.removeItem(at: local) }
        }
        // Track local mtimes after the download. This makes same-size local edits detectable.
        manifest.entries = try localSnapshot()
        try saveManifest()
    }

    /// Uploads local Finder changes, then pulls remote changes made by other clients.
    func reconcile(progress: @escaping Progress) async throws {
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
        try Task.checkCancellation()
        if let failure = failures.first { throw failure }
    }

    private func pullRemoteChanges(progress: @escaping Progress) async throws {
        let remote = try await remoteSnapshot(progress: progress)
        try await downloadChanges(remote, progress: progress)
        let vanished = Set(manifest.entries.keys).subtracting(remote.keys)
            .sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        for path in vanished {
            let local = localURL(for: path)
            if fileManager.fileExists(atPath: local.path) { try fileManager.removeItem(at: local) }
        }
        manifest.entries = try localSnapshot()
        try saveManifest()
    }

    private func remoteSnapshot(progress: @escaping Progress) async throws -> [String: SyncRecord] {
        let entries = try await RemoteTreeIndexer.scan(root: connection.normalizedRemotePath, list: { path in
            try await self.listDirectory(path)
        }, progress: progress)
        return entries.mapValues { SyncRecord(isDirectory: $0.kind == .directory, size: $0.size, modifiedAt: $0.modified) }
    }

    private func listDirectory(_ path: String) async throws -> [FTPEntry] {
        try await retryOperation { try await self.reader.list(path: path) }
    }

    private func downloadChanges(_ remote: [String: SyncRecord], progress: @escaping Progress) async throws {
        for (path, record) in remote where record.isDirectory {
            try Task.checkCancellation()
            try fileManager.createDirectory(at: localURL(for: path), withIntermediateDirectories: true)
        }
        let downloads = remote.filter { !$0.value.isDirectory && needsDownload(path: $0.key, remote: $0.value) }
        let total = downloads.count
        completedDownloads = 0
        lastDownloadProgress = .distantPast
        await progress("Downloading \(total) files…")
        let paths = Array(downloads.keys)
        let batchSize = max(1, min(reader.preferredDownloadBatchSize, 32))
        let batches = stride(from: 0, to: paths.count, by: batchSize).map {
            Array(paths[$0..<min($0 + batchSize, paths.count)])
        }
        try await BoundedWork.forEach(batches, concurrency: 4) { paths in
            try await self.downloadFiles(paths, records: downloads)
            await self.reportDownloadProgress(completed: paths.count, total: total, progress: progress)
        }
    }

    private var completedDownloads = 0
    private var lastDownloadProgress = Date.distantPast

    private func reportDownloadProgress(completed: Int, total: Int, progress: Progress) async {
        completedDownloads += completed
        if completedDownloads == total || Date().timeIntervalSince(lastDownloadProgress) >= 0.1 {
            await progress("Downloading: \(completedDownloads) of \(total) files")
            lastDownloadProgress = Date()
        }
    }

    private func downloadFiles(_ paths: [String], records: [String: SyncRecord]) async throws {
        let files = paths.map { RemoteDownload(remotePath: remotePath(for: $0), localURL: localURL(for: $0)) }
        let transfers = paths.map { TransferRecord(connectionID: connection.id, operation: .download, path: $0) }
        try await performTransfers(transfers) { try await self.reader.downloadBatch(files) }
        for path in paths {
            if let modifiedAt = records[path]?.modifiedAt {
                try? fileManager.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: localURL(for: path).path)
            }
        }
    }

    private func localSnapshot() throws -> [String: SyncRecord] {
        var result: [String: SyncRecord] = [:]
        // `enumerator(at:)` can canonicalize `/var` to `/private/var`, which breaks string-based
        // relative paths. The atPath variant returns relative names directly.
        guard let enumerator = fileManager.enumerator(atPath: rootURL.path) else { return result }
        for case let path as String in enumerator {
            let url = rootURL.appendingPathComponent(path)
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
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

    private func performTransfer(_ operation: TransferOperation, path: String, destination: String? = nil,
                                 work: () async throws -> Void) async throws {
        try await performTransfers([TransferRecord(connectionID: connection.id, operation: operation,
                                                    path: path, destination: destination)], work: work)
    }

    private func performTransfers(_ initial: [TransferRecord], work: () async throws -> Void) async throws {
        try Task.checkCancellation()
        var records = initial
        records = await updateRecords(records) { _ in }
        do {
            for attempt in 1...4 {
                if attempt > 1 {
                    records = await updateRecords(records) {
                        $0.attempt = attempt
                        $0.status = .retrying
                        $0.messages.append("Retry \(attempt - 1) of 3 started after delay")
                    }
                }
                do {
                    try Task.checkCancellation()
                    try await work()
                    records = await updateRecords(records) {
                        $0.status = .successful
                        $0.finishedAt = Date()
                        $0.errorMessage = nil
                        $0.messages.append("Completed successfully on attempt \(attempt)")
                    }
                    return
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    let helpful = ConnectionDiagnostics.message(for: error, connection: connection)
                    let retry = attempt < 4 && ConnectionDiagnostics.shouldRetry(error)
                    records = await updateRecords(records) {
                        $0.errorMessage = helpful
                        $0.messages.append("Attempt \(attempt) failed: \(helpful)")
                        $0.status = retry ? .retrying : .failed
                        if !retry { $0.finishedAt = Date() }
                    }
                    if retry {
                        try await Task.sleep(for: .seconds(attempt == 1 ? 1 : 2))
                        continue
                    }
                    throw error
                }
            }
        } catch is CancellationError {
            records = await updateRecords(records) {
                $0.status = .cancelled
                $0.finishedAt = Date()
                $0.errorMessage = nil
                $0.messages.append("Cancelled by user")
            }
            throw CancellationError()
        }
    }

    private func updateRecords(_ records: [TransferRecord], _ change: (inout TransferRecord) -> Void) async -> [TransferRecord] {
        var result = records
        for index in result.indices {
            change(&result[index])
            await eventHandler(result[index])
        }
        return result
    }

    private func retryOperation<T>(_ work: () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 1...3 {
            try Task.checkCancellation()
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

    private static let ignoredVolumeNames = RemoteTreeIndexer.ignoredRootNames
}

private extension Date {
    var roundedToSecond: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded()) }
}
