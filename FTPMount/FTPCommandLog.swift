import Foundation

struct FTPCommandRecord: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    let connectionID: UUID
    var timestamp = Date()
    let command: String
    var response = ""

    var verb: String {
        command.split(whereSeparator: \.isWhitespace).first?.uppercased() ?? ""
    }

    var replyCode: String? {
        response.split(separator: "\n").reversed().lazy.compactMap { line -> String? in
            let code = line.prefix(3)
            guard code.utf8.count == 3, code.utf8.allSatisfy({ (48...57).contains($0) }),
                  line.dropFirst(3).first.map({ $0 == " " }) ?? true else { return nil }
            return String(code)
        }.first
    }

    func matches(_ filter: String, verb: String? = nil) -> Bool {
        if let verb, self.verb != verb { return false }
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || command.localizedCaseInsensitiveContains(query)
            || response.localizedCaseInsensitiveContains(query)
    }
}

/// Session history shared by FTP clients, including concurrent directory and transfer requests.
final class FTPCommandLogStore: @unchecked Sendable {
    static let shared = FTPCommandLogStore()
    private let lock = NSLock()
    private var entries: [UUID: [FTPCommandRecord]] = [:]
    private var persistenceRoot: URL?
    private var lastScan: [UUID: Date] = [:]
    private var fileDates: [URL: Date] = [:]

    func configurePersistence(root: URL) {
        lock.withLock { persistenceRoot = root }
    }

    private func folder(_ id: UUID) -> URL? {
        persistenceRoot?.appendingPathComponent(id.uuidString).appendingPathComponent("Commands")
    }

    private func persist(_ record: FTPCommandRecord) {
        guard let folder = folder(record.connectionID) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(record).write(to: folder.appendingPathComponent(record.id.uuidString + ".json"), options: .atomic)
    }

    private func refresh(_ id: UUID) {
        guard let folder = folder(id), Date().timeIntervalSince(lastScan[id] ?? .distantPast) >= 1 else { return }
        lastScan[id] = Date()
        let cutoff = (try? Data(contentsOf: folder.appendingPathComponent("cleared")))
            .flatMap { try? JSONDecoder().decode(Date.self, from: $0) } ?? .distantPast
        var merged = Dictionary(uniqueKeysWithValues: (entries[id] ?? []).filter { $0.timestamp > cutoff }.map { ($0.id, $0) })
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "json" {
            let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if fileDates[file] == date { continue }
            fileDates[file] = date
            if let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(FTPCommandRecord.self, from: data), record.timestamp > cutoff {
                merged[record.id] = record
            }
        }
        entries[id] = merged.values.sorted { $0.timestamp < $1.timestamp }
    }

    func records(for connectionID: UUID, filter: String = "", verb: String? = nil) -> [FTPCommandRecord] {
        lock.withLock {
            refresh(connectionID)
            return (entries[connectionID] ?? []).reversed().filter { $0.matches(filter, verb: verb) }
        }
    }

    func clear(connectionID: UUID) {
        lock.withLock {
            entries[connectionID] = nil
            lastScan[connectionID] = nil
            if let folder = folder(connectionID) {
                try? FileManager.default.removeItem(at: folder)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? JSONEncoder().encode(Date()).write(to: folder.appendingPathComponent("cleared"), options: .atomic)
            }
        }
    }

    fileprivate func append(_ record: FTPCommandRecord) {
        lock.withLock { entries[record.connectionID, default: []].append(record); persist(record) }
    }

    fileprivate func reply(_ line: String, to id: UUID, connectionID: UUID) {
        lock.withLock {
            guard let index = entries[connectionID]?.lastIndex(where: { $0.id == id }) else { return }
            if entries[connectionID]![index].response.isEmpty {
                entries[connectionID]![index].response = line
            } else {
                entries[connectionID]![index].response += "\n" + line
            }
            persist(entries[connectionID]![index])
        }
    }
}

/// One parser per curl process keeps overlapping requests' replies separate.
final class FTPCommandTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var currentCommand: UUID?
    private let connectionID: UUID
    private let password: String
    private let store: FTPCommandLogStore

    init(connectionID: UUID, password: String, store: FTPCommandLogStore = .shared) {
        self.connectionID = connectionID
        self.password = password
        self.store = store
    }

    func receive(_ data: Data) {
        lock.withLock {
            pending.append(data)
            while let newline = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<newline], as: UTF8.self)
                    .trimmingCharacters(in: .newlines)
                pending.removeSubrange(...newline)
                if line.hasPrefix("> ") {
                    let raw = String(line.dropFirst(2))
                    let verb = raw.split(separator: " ").first?.uppercased() ?? ""
                    let command = ["PASS", "ACCT", "ADAT"].contains(verb) ? "\(verb) [REDACTED]" : redact(raw)
                    let record = FTPCommandRecord(connectionID: connectionID, command: command)
                    currentCommand = record.id
                    store.append(record)
                } else if line.hasPrefix("< "), let currentCommand {
                    store.reply(redact(String(line.dropFirst(2))), to: currentCommand, connectionID: connectionID)
                }
            }
        }
    }

    private func redact(_ text: String) -> String {
        password.isEmpty ? text : text.replacingOccurrences(of: password, with: "[REDACTED]")
    }
}
