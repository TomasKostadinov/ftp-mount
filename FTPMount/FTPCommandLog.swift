import Foundation

struct FTPCommandRecord: Identifiable, Sendable {
    let id = UUID()
    let connectionID: UUID
    let timestamp = Date()
    let command: String
    var response = ""

    func matches(_ filter: String) -> Bool {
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

    func records(for connectionID: UUID, filter: String = "") -> [FTPCommandRecord] {
        lock.withLock { (entries[connectionID] ?? []).reversed().filter { $0.matches(filter) } }
    }

    func clear(connectionID: UUID) {
        lock.withLock { entries[connectionID] = nil }
    }

    fileprivate func append(_ record: FTPCommandRecord) {
        lock.withLock { entries[record.connectionID, default: []].append(record) }
    }

    fileprivate func reply(_ line: String, to id: UUID, connectionID: UUID) {
        lock.withLock {
            guard let index = entries[connectionID]?.lastIndex(where: { $0.id == id }) else { return }
            if entries[connectionID]![index].response.isEmpty {
                entries[connectionID]![index].response = line
            } else {
                entries[connectionID]![index].response += "\n" + line
            }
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
