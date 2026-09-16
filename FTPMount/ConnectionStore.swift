import Foundation

@MainActor
final class ConnectionStore: ObservableObject {
    @Published private(set) var connections: [FTPConnection] = []

    private let fileURL: URL

    init(fileManager: FileManager = .default) {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FTPMount", isDirectory: true)
        try? fileManager.createDirectory(at: support, withIntermediateDirectories: true)
        fileURL = support.appendingPathComponent("connections.json")
        load()
    }

    init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        try? fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        load()
    }

    func connection(id: UUID?) -> FTPConnection? {
        guard let id else { return connections.first }
        return connections.first { $0.id == id }
    }

    func save(_ connection: FTPConnection, password: String?) throws {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        connections.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        try persist()
        if let password { try KeychainStore.setPassword(password, for: connection.id) }
    }

    func delete(_ connection: FTPConnection) throws {
        connections.removeAll { $0.id == connection.id }
        try persist()
        KeychainStore.removePassword(for: connection.id)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([FTPConnection].self, from: data) else { return }
        connections = decoded
    }

    private func persist() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(connections).write(to: fileURL, options: .atomic)
    }
}
