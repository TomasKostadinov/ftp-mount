import Foundation

struct FTPCommandRecord: Identifiable, Codable, Equatable, Sendable {
    enum Outcome: String, Codable, CaseIterable, Sendable {
        case pending = "Pending"
        case intermediate = "Continue"
        case succeeded = "Succeeded"
        case failed = "Failed"
        case noReply = "No reply"
    }

    var id = UUID()
    let connectionID: UUID
    var timestamp = Date()
    let command: String
    var response = ""
    var receivedData: String?
    var result: Outcome?

    var verb: String {
        command.split(whereSeparator: \.isWhitespace).first?.uppercased() ?? ""
    }

    var replyCode: String? {
        response.split(separator: "\n").reversed().lazy.compactMap { line -> String? in
            let code = line.prefix(3)
            guard code.utf8.count == 3, code.utf8.allSatisfy({ (48...57).contains($0) }),
                  let first = code.first, ("1"..."5").contains(first),
                  line.dropFirst(3).first.map({ $0 == " " }) ?? true else { return nil }
            return String(code)
        }.first
    }

    var outcome: Outcome {
        if let result { return result }
        switch replyCode?.first {
        case "1": return .pending
        case "2": return .succeeded
        case "3": return .intermediate
        case "4", "5": return .failed
        default: return .noReply
        }
    }

    func matches(_ filter: String, verb: String? = nil, outcome: Outcome? = nil) -> Bool {
        if let verb, self.verb != verb { return false }
        if let outcome, self.outcome != outcome { return false }
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || command.localizedCaseInsensitiveContains(query)
            || response.localizedCaseInsensitiveContains(query)
            || receivedData?.localizedCaseInsensitiveContains(query) == true
    }
}

private func redactedCommandText(_ text: String, password: String) -> String {
    password.isEmpty ? text : text.replacingOccurrences(of: password, with: "[REDACTED]")
}

private func commandPreview(_ data: Data, password: String) -> String {
    let limit = 32 * 1024
    // Include enough lookahead to redact a password crossing the preview boundary.
    let prefix = String(decoding: data.prefix(limit + password.utf8.count), as: UTF8.self)
    let redacted = redactedCommandText(prefix, password: password)
    let bytes = redacted.utf8
    guard data.count > limit || bytes.count > limit else { return redacted }
    return String(decoding: bytes.prefix(limit), as: UTF8.self) + "\n[Received output truncated]"
}

/// Session history shared by FTP and SFTP clients, including concurrent requests.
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

    fileprivate func reply(_ line: String, to id: UUID, connectionID: UUID,
                           result: FTPCommandRecord.Outcome? = nil) {
        lock.withLock {
            guard let index = entries[connectionID]?.lastIndex(where: { $0.id == id }) else { return }
            if entries[connectionID]![index].response.isEmpty {
                entries[connectionID]![index].response = line
            } else {
                entries[connectionID]![index].response += "\n" + line
            }
            if let result { entries[connectionID]![index].result = result }
            persist(entries[connectionID]![index])
        }
    }

    fileprivate func receiveListing(_ data: String, for id: UUID, connectionID: UUID) {
        lock.withLock {
            guard let index = entries[connectionID]?.lastIndex(where: { $0.id == id }) else { return }
            entries[connectionID]![index].receivedData = data
            persist(entries[connectionID]![index])
        }
    }
}

/// One parser per curl process keeps overlapping requests' replies separate.
final class FTPCommandTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var currentCommand: UUID?
    private var listingCommand: UUID?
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
                    let command = ["PASS", "ACCT", "ADAT"].contains(verb) ? "\(verb) [REDACTED]"
                        : redactedCommandText(raw, password: password)
                    let record = FTPCommandRecord(connectionID: connectionID, command: command)
                    currentCommand = record.id
                    if ["MLSD", "LIST", "NLST"].contains(verb) { listingCommand = record.id }
                    store.append(record)
                } else if line.hasPrefix("< "), let currentCommand {
                    store.reply(redactedCommandText(String(line.dropFirst(2)), password: password),
                                to: currentCommand, connectionID: connectionID)
                }
            }
        }
    }

    func recordListing(_ data: Data) {
        lock.withLock {
            guard let listingCommand else { return }
            store.receiveListing(commandPreview(data, password: password), for: listingCommand, connectionID: connectionID)
        }
    }

    func recordFailure(_ message: String) {
        lock.withLock {
            let detail = commandPreview(Data(message.utf8), password: password)
            if let currentCommand {
                store.reply(detail, to: currentCommand, connectionID: connectionID, result: .failed)
            } else {
                store.append(FTPCommandRecord(connectionID: connectionID, command: "Connect",
                                              response: detail, result: .failed))
            }
        }
    }
}

struct SFTPCommandTranscript {
    let connectionID: UUID
    let password: String
    var store = FTPCommandLogStore.shared

    func record(batch: String, result: ProcessResult, diagnostics: String) {
        let commands = batch.split(separator: "\n")
        var records: [FTPCommandRecord] = []
        var output = Data()
        for line in result.stdout.split(separator: 10, omittingEmptySubsequences: false) {
            if records.count < commands.count,
               line.elementsEqual(("sftp> " + commands[records.count]).utf8) {
                if !records.isEmpty {
                    records[records.count - 1].response = commandPreview(output, password: password)
                    output.removeAll(keepingCapacity: true)
                }
                records.append(FTPCommandRecord(connectionID: connectionID,
                    command: redactedCommandText(String(commands[records.count]), password: password), result: .succeeded))
            } else if !records.isEmpty, output.count <= 32 * 1024 + password.utf8.count {
                // Keep one extra byte so the preview can indicate truncation.
                output.append(contentsOf: line.prefix(max(0, 32 * 1024 + password.utf8.count + 1 - output.count)))
                if output.count <= 32 * 1024 + password.utf8.count { output.append(10) }
            }
        }
        guard !records.isEmpty else {
            if result.status != 0 || result.timedOut || !diagnostics.isEmpty {
                store.append(FTPCommandRecord(connectionID: connectionID, command: "Connect",
                    response: commandPreview(Data(diagnostics.utf8), password: password), result: .failed))
            }
            return
        }
        let last = records.count - 1
        records[last].response = commandPreview(output, password: password)
        if result.status != 0 || result.timedOut || !diagnostics.isEmpty {
            records[last].result = .failed
            let message = result.timedOut ? "SFTP request timed out." : diagnostics
            if !message.isEmpty {
                records[last].response += "\n" + commandPreview(Data(message.utf8), password: password)
            }
        }
        for record in records {
            store.append(record)
        }
    }

    func recordConnectionFailure(_ error: Error) {
        store.append(FTPCommandRecord(connectionID: connectionID, command: "Connect",
            response: commandPreview(Data(error.localizedDescription.utf8), password: password), result: .failed))
    }
}
