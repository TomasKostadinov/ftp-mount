import Foundation

final class TransferHistoryStore {
    private let rootURL: URL
    private let limit: Int
    private let fileManager: FileManager
    private var histories: [UUID: [TransferRecord]] = [:]
    private var dirty = Set<UUID>()

    init(rootURL: URL = TransferHistoryStore.defaultRootURL(), limit: Int = 500,
         fileManager: FileManager = .default) {
        self.rootURL = rootURL
        self.limit = max(1, limit)
        self.fileManager = fileManager
        load()
    }

    func records(for connectionID: UUID) -> [TransferRecord] {
        histories[connectionID] ?? []
    }

    func allRecords() -> [UUID: [TransferRecord]] { histories }

    func record(_ record: TransferRecord, persistImmediately: Bool = true) {
        var records = histories[record.connectionID] ?? []
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.insert(record, at: 0)
        }
        histories[record.connectionID] = Array(records.prefix(limit))
        dirty.insert(record.connectionID)
        if persistImmediately { flush() }
    }

    func flush() {
        for connectionID in dirty { persist(connectionID: connectionID) }
        dirty.removeAll()
    }

    func clear(connectionID: UUID) {
        histories[connectionID] = []
        dirty.remove(connectionID)
        persist(connectionID: connectionID)
    }

    static func defaultRootURL(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FTPMount/Logs", isDirectory: true)
    }

    private func persist(connectionID: UUID) {
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(histories[connectionID] ?? []) else { return }
        try? data.write(to: fileURL(for: connectionID), options: .atomic)
    }

    private func load() {
        guard let files = try? fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: file),
                  let records = try? decoder.decode([TransferRecord].self, from: data) else { continue }
            histories[id] = Array(records.prefix(limit))
        }
    }

    private func fileURL(for connectionID: UUID) -> URL {
        rootURL.appendingPathComponent(connectionID.uuidString).appendingPathExtension("json")
    }
}
