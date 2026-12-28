import Foundation

enum RemoteTreeIndexer {
    static let ignoredRootNames: Set<String> = [
        ".DocumentRevisions-V100", ".Spotlight-V100", ".TemporaryItems", ".Trashes",
        ".DS_Store", ".fseventsd", ".metadata_never_index", ".VolumeIcon.icns"
    ]

    /// Refill workers as each folder finishes; a slow folder never blocks an entire level.
    static func scan(root: String, concurrency: Int = 6,
                     list: @escaping @Sendable (String) async throws -> [FTPEntry],
                     progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> [String: FTPEntry] {
        let limit = max(1, min(concurrency, 8))
        return try await withThrowingTaskGroup(of: (String, [FTPEntry]).self) { group in
            var pending = [""]
            var active = 0
            var folders = 0
            var result: [String: FTPEntry] = [:]
            var lastProgress = Date.distantPast
            while !pending.isEmpty || active > 0 {
                try Task.checkCancellation()
                while active < limit, let relative = pending.popLast() {
                    let path = relative.isEmpty ? root : (root == "/" ? "" : root) + "/" + relative
                    group.addTask { (relative, try await list(path)) }
                    active += 1
                }
                guard let (directory, entries) = try await group.next() else { break }
                active -= 1
                folders += 1
                for entry in entries {
                    guard !entry.name.isEmpty, entry.name != ".", entry.name != "..",
                          !entry.name.contains("/"), !entry.name.contains("\0") else {
                        throw FTPClientError.unsafePath
                    }
                    if directory.isEmpty && ignoredRootNames.contains(entry.name) { continue }
                    let relative = directory.isEmpty ? entry.name : directory + "/" + entry.name
                    guard result[relative] == nil else { continue }
                    result[relative] = entry
                    if entry.kind == .directory { pending.append(relative) }
                }
                if Date().timeIntervalSince(lastProgress) >= 0.1 || (active == 0 && pending.isEmpty) {
                    await progress("Indexing: \(folders) folders scanned · \(result.count) items · \(active + pending.count) folders remaining")
                    lastProgress = Date()
                }
            }
            try Task.checkCancellation()
            return result
        }
    }
}
