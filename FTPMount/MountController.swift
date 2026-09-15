import AppKit
import Foundation

@MainActor
final class MountController: ObservableObject {
    @Published private(set) var states: [UUID: MountState] = [:]
    @Published private(set) var recentActivity: [UUID: String] = [:]
    @Published private(set) var transferRecords: [UUID: [TransferRecord]] = [:]

    private struct Session {
        let connection: FTPConnection
        let mountURL: URL
        let imageURL: URL
        let engine: FTPSyncEngine
        let task: Task<Void, Never>
    }

    private struct VolumePaths {
        let image: URL
        let manifest: URL
    }

    private var sessions: [UUID: Session] = [:]
    private let runner = ProcessRunner()
    private let fileManager = FileManager.default

    init() { loadTransferHistory() }

    func state(for connection: FTPConnection) -> MountState {
        states[connection.id] ?? .unmounted
    }

    func test(_ connection: FTPConnection) async {
        let priorState = state(for: connection)
        states[connection.id] = .syncing("Testing connection…")
        do {
            try await validate(connection, password: KeychainStore.password(for: connection.id))
            states[connection.id] = sessions[connection.id] == nil ? .unmounted : .mounted(sessions[connection.id]!.mountURL)
            recentActivity[connection.id] = "Connection successful"
        } catch {
            if case .mounted = priorState {
                states[connection.id] = priorState
                recentActivity[connection.id] = "Test failed: \(error.localizedDescription)"
            } else {
                states[connection.id] = .failed(ConnectionDiagnostics.message(for: error, connection: connection))
            }
        }
    }

    func validate(_ connection: FTPConnection, password: String) async throws {
        do { try await RemoteClient(connection: connection, password: password).test() }
        catch {
            throw ValidationError(message: ConnectionDiagnostics.message(for: error, connection: connection))
        }
    }

    func mount(_ connection: FTPConnection) async {
        guard sessions[connection.id] == nil else { return }
        states[connection.id] = .syncing("Preparing local disk…")
        var attachedURL: URL?
        do {
            let paths = try preparePaths(for: connection)
            if !fileManager.fileExists(atPath: paths.image.path) {
                recentActivity[connection.id] = "Creating sparse APFS disk…"
                _ = try await runner.checked("/usr/bin/hdiutil", arguments: [
                    "create", "-size", "1t", "-type", "SPARSEBUNDLE", "-fs", "APFS",
                    "-volname", connection.safeVolumeName, paths.image.path
                ])
            }

            let mountedURL: URL
            if let existing = try await attachedMountPoint(for: paths.image) {
                mountedURL = existing
            } else {
                states[connection.id] = .syncing("Attaching disk…")
                let result = try await runner.checked("/usr/bin/hdiutil", arguments: [
                    "attach", paths.image.path, "-plist", "-noautoopen", "-noverify"
                ])
                guard let mountPoint = mountPoint(fromAttachPlist: result.stdout) else {
                    throw MountError.missingMountPoint
                }
                mountedURL = mountPoint
            }
            attachedURL = mountedURL

            // Prevent Spotlight indexing without exposing this local control file to FTP.
            fileManager.createFile(atPath: mountedURL.appendingPathComponent(".metadata_never_index").path,
                                   contents: Data())

            let engine = FTPSyncEngine(connection: connection,
                                       password: KeychainStore.password(for: connection.id),
                                       rootURL: mountedURL,
                                       manifestURL: paths.manifest) { [weak self] record in
                self?.record(record)
            }
            try await engine.initialPull { [weak self] message in
                await MainActor.run {
                    self?.states[connection.id] = .syncing(message)
                    self?.recentActivity[connection.id] = message
                }
            }

            let task = syncTask(connection: connection, engine: engine, mountedURL: mountedURL)
            sessions[connection.id] = Session(connection: connection, mountURL: mountedURL,
                                              imageURL: paths.image, engine: engine, task: task)
            states[connection.id] = .mounted(mountedURL)
            recentActivity[connection.id] = "Up to date"
            NSWorkspace.shared.open(mountedURL)
        } catch {
            if let attachedURL, sessions[connection.id] == nil {
                _ = try? await runner.checked("/usr/bin/hdiutil", arguments: ["detach", attachedURL.path])
            }
            states[connection.id] = .failed(error.localizedDescription)
        }
    }

    func unmount(_ connection: FTPConnection) async {
        guard let session = sessions[connection.id] else {
            states[connection.id] = .unmounted
            return
        }
        states[connection.id] = .syncing("Uploading changes…")
        session.task.cancel()
        do {
            try await session.engine.pushLocalChanges { [weak self] message in
                await MainActor.run { self?.recentActivity[connection.id] = message }
            }
            _ = try await runner.checked("/usr/bin/hdiutil", arguments: ["detach", session.mountURL.path])
            sessions.removeValue(forKey: connection.id)
            states[connection.id] = .unmounted
            recentActivity[connection.id] = "Unmounted safely"
        } catch {
            let replacementTask = syncTask(connection: connection, engine: session.engine, mountedURL: session.mountURL)
            sessions[connection.id] = Session(connection: session.connection, mountURL: session.mountURL,
                                               imageURL: session.imageURL, engine: session.engine,
                                               task: replacementTask)
            states[connection.id] = .mounted(session.mountURL)
            recentActivity[connection.id] = "Unmount failed: \(error.localizedDescription)"
        }
    }

    func reveal(_ connection: FTPConnection) {
        guard case .mounted(let url) = state(for: connection) else { return }
        NSWorkspace.shared.open(url)
    }

    func transfers(for connection: FTPConnection) -> [TransferRecord] {
        transferRecords[connection.id] ?? []
    }

    func clearTransferHistory(for connection: FTPConnection) {
        transferRecords[connection.id] = []
        persistTransferHistory(for: connection.id)
    }

    var hasActiveMounts: Bool { !sessions.isEmpty }

    func unmountAll() async {
        for session in Array(sessions.values) { await unmount(session.connection) }
    }

    private func syncTask(connection: FTPConnection, engine: FTPSyncEngine, mountedURL: URL) -> Task<Void, Never> {
        Task { [weak self] in
            var nextRemoteRefresh = Date().addingTimeInterval(TimeInterval(max(5, connection.refreshInterval)))
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                    try await engine.pushLocalChanges { message in
                        await MainActor.run { self?.recentActivity[connection.id] = message }
                    }
                    if Date() >= nextRemoteRefresh {
                        try await engine.reconcile { message in
                            await MainActor.run { self?.recentActivity[connection.id] = message }
                        }
                        nextRemoteRefresh = Date().addingTimeInterval(TimeInterval(max(5, connection.refreshInterval)))
                    }
                    await MainActor.run { self?.recentActivity[connection.id] = "Up to date" }
                } catch is CancellationError {
                    return
                } catch {
                    await MainActor.run {
                        self?.states[connection.id] = .mounted(mountedURL)
                        self?.recentActivity[connection.id] = "Sync failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func preparePaths(for connection: FTPConnection) throws -> VolumePaths {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FTPMount", isDirectory: true)
        let images = support.appendingPathComponent("Volumes", isDirectory: true)
        let state = support.appendingPathComponent("State", isDirectory: true)
        try fileManager.createDirectory(at: images, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: state, withIntermediateDirectories: true)
        return VolumePaths(image: images.appendingPathComponent(connection.id.uuidString).appendingPathExtension("sparsebundle"),
                           manifest: state.appendingPathComponent(connection.id.uuidString).appendingPathExtension("json"))
    }

    private func mountPoint(fromAttachPlist data: Data) -> URL? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let point = entities.compactMap({ $0["mount-point"] as? String }).first else { return nil }
        return URL(fileURLWithPath: point, isDirectory: true)
    }

    private func attachedMountPoint(for imageURL: URL) async throws -> URL? {
        let result = try await runner.checked("/usr/bin/hdiutil", arguments: ["info", "-plist"])
        guard let plist = try PropertyListSerialization.propertyList(from: result.stdout, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return nil }
        let target = imageURL.resolvingSymlinksInPath().path
        for image in images {
            guard let path = image["image-path"] as? String,
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path == target,
                  let entities = image["system-entities"] as? [[String: Any]] else { continue }
            if let point = entities.compactMap({ $0["mount-point"] as? String }).first {
                return URL(fileURLWithPath: point, isDirectory: true)
            }
        }
        return nil
    }

    private func record(_ record: TransferRecord) {
        var records = transferRecords[record.connectionID] ?? []
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.insert(record, at: 0)
        }
        transferRecords[record.connectionID] = Array(records.prefix(500))
        persistTransferHistory(for: record.connectionID)
    }

    private func historiesURL() -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FTPMount/Logs", isDirectory: true)
    }

    private func persistTransferHistory(for id: UUID) {
        let folder = historiesURL()
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(transferRecords[id] ?? []) else { return }
        try? data.write(to: folder.appendingPathComponent(id.uuidString).appendingPathExtension("json"), options: .atomic)
    }

    private func loadTransferHistory() {
        let folder = historiesURL()
        guard let files = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: file),
                  let records = try? decoder.decode([TransferRecord].self, from: data) else { continue }
            transferRecords[id] = records
        }
    }
}

private enum MountError: LocalizedError {
    case missingMountPoint

    var errorDescription: String? { "macOS attached the disk but did not report its mount location." }
}

private struct ValidationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
