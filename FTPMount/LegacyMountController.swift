import AppKit
import Foundation

@MainActor
final class LegacyMountController: ObservableObject {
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
    private var mountingTasks: [UUID: Task<Void, Never>] = [:]
    private var historyRefreshTask: Task<Void, Never>?
    private let runner = ProcessRunner()
    private let fileManager = FileManager.default
    private let historyStore: TransferHistoryStore
    private let applicationSupportURL: URL
    private let openInFinder: Bool

    init(historyRootURL: URL? = nil, applicationSupportURL: URL? = nil, openInFinder: Bool = true) {
        let support = applicationSupportURL ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FTPMount", isDirectory: true)
        let historyStore = TransferHistoryStore(rootURL: historyRootURL ?? support.appendingPathComponent("Logs"))
        self.historyStore = historyStore
        self.applicationSupportURL = support
        self.openInFinder = openInFinder
        transferRecords = historyStore.allRecords()
    }

    func state(for connection: FTPConnection) -> MountState {
        states[connection.id] ?? .unmounted
    }

    func test(_ connection: FTPConnection) async {
        guard mountingTasks[connection.id] == nil else { return }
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
        guard sessions[connection.id] == nil, mountingTasks[connection.id] == nil else { return }
        if case .syncing = state(for: connection) { return }
        states[connection.id] = .syncing("Preparing local disk…")
        let task = Task { await self.performMount(connection) }
        mountingTasks[connection.id] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func canCancelMount(_ connection: FTPConnection) -> Bool {
        guard let task = mountingTasks[connection.id] else { return false }
        return !task.isCancelled
    }

    func cancelMount(_ connection: FTPConnection) {
        guard let task = mountingTasks[connection.id] else { return }
        task.cancel()
        states[connection.id] = .syncing("Cancelling mount…")
        recentActivity[connection.id] = "Cancelling mount…"
    }

    private func performMount(_ connection: FTPConnection) async {
        defer {
            mountingTasks.removeValue(forKey: connection.id)
            flushHistory()
        }
        var attachedURL: URL?
        var mountingEngine: FTPSyncEngine?
        do {
            try Task.checkCancellation()
            let paths = try preparePaths(for: connection)
            if !fileManager.fileExists(atPath: paths.image.path) {
                recentActivity[connection.id] = "Creating sparse APFS disk…"
                _ = try await diskCommand([
                    "create", "-size", "1t", "-type", "SPARSEBUNDLE", "-fs", "APFS",
                    "-volname", connection.safeVolumeName, paths.image.path
                ])
            }
            try Task.checkCancellation()

            let mountedURL: URL
            let existing = try await attachedMountPoint(for: paths.image)
            try Task.checkCancellation()
            if let existing {
                mountedURL = existing
            } else {
                states[connection.id] = .syncing("Attaching disk…")
                let result = try await diskCommand([
                    "attach", paths.image.path, "-plist", "-noautoopen", "-noverify"
                ])
                guard let mountPoint = mountPoint(fromAttachPlist: result.stdout) else {
                    throw MountError.missingMountPoint
                }
                mountedURL = mountPoint
            }
            attachedURL = mountedURL
            try Task.checkCancellation()

            // Prevent Spotlight indexing without exposing this local control file to FTP.
            fileManager.createFile(atPath: mountedURL.appendingPathComponent(".metadata_never_index").path,
                                   contents: Data())

            let engine = FTPSyncEngine(connection: connection,
                                       password: KeychainStore.password(for: connection.id),
                                       rootURL: mountedURL,
                                       manifestURL: paths.manifest) { [weak self] record in
                self?.record(record, connection: connection)
            }
            mountingEngine = engine
            try await engine.initialPull { [weak self] message in
                guard let self else { return }
                await MainActor.run {
                    guard self.canCancelMount(connection) else { return }
                    self.states[connection.id] = .syncing(message)
                    self.recentActivity[connection.id] = message
                }
            }
            try Task.checkCancellation()

            let task = syncTask(connection: connection, engine: engine, mountedURL: mountedURL)
            sessions[connection.id] = Session(connection: connection, mountURL: mountedURL,
                                              imageURL: paths.image, engine: engine, task: task)
            states[connection.id] = .mounted(mountedURL)
            recentActivity[connection.id] = "Up to date"
            if openInFinder { NSWorkspace.shared.open(mountedURL) }
        } catch {
            await mountingEngine?.close()
            if let attachedURL, sessions[connection.id] == nil {
                do {
                    _ = try await diskCommand(["detach", attachedURL.path])
                } catch {
                    states[connection.id] = .failed("Could not detach \(attachedURL.path): \(error.localizedDescription)")
                    return
                }
            }
            if Task.isCancelled || error is CancellationError {
                states[connection.id] = .unmounted
                recentActivity[connection.id] = "Mount cancelled"
            } else {
                states[connection.id] = .failed(error.localizedDescription)
            }
        }
    }

    // Let disk creation/attachment finish so cancellation can detach a known volume safely.
    // Cleanup must also run outside the cancelled network task.
    private func diskCommand(_ arguments: [String]) async throws -> ProcessResult {
        try await Task { try await runner.checked("/usr/bin/hdiutil", arguments: arguments) }.value
    }

    func unmount(_ connection: FTPConnection) async {
        defer { flushHistory() }
        if let task = mountingTasks[connection.id] {
            cancelMount(connection)
            await task.value
            return
        }
        guard let session = sessions[connection.id] else {
            states[connection.id] = .unmounted
            return
        }
        states[connection.id] = .syncing("Uploading changes…")
        session.task.cancel()
        await session.task.value
        do {
            try await session.engine.pushLocalChanges { [weak self] message in
                guard let self else { return }
                await MainActor.run { self.recentActivity[connection.id] = message }
            }
            _ = try await runner.checked("/usr/bin/hdiutil", arguments: ["detach", session.mountURL.path])
            await session.engine.close()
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
        historyStore.clear(connectionID: connection.id)
        transferRecords[connection.id] = historyStore.records(for: connection.id)
    }

    var hasActiveMounts: Bool { !sessions.isEmpty || !mountingTasks.isEmpty }

    func unmountAll() async {
        defer { flushHistory() }
        let pending = Array(mountingTasks.values)
        for task in pending { task.cancel() }
        for task in pending { await task.value }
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
        let images = applicationSupportURL.appendingPathComponent("Volumes", isDirectory: true)
        let state = applicationSupportURL.appendingPathComponent("State", isDirectory: true)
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
        let result = try await diskCommand(["info", "-plist"])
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

    private func record(_ record: TransferRecord, connection: FTPConnection) {
        let previous = historyStore.records(for: record.connectionID).first(where: { $0.id == record.id })
        historyStore.record(record, persistImmediately: false)
        if historyRefreshTask == nil {
            historyRefreshTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) }
                catch { return }
                self?.flushHistory()
            }
        }

        switch TransferNotificationDecision.event(previous: previous, current: record) {
        case .failed:
            TransferNotifier.shared.transferFailed(record, serverName: connection.name)
        case .recovered:
            TransferNotifier.shared.transferRecovered(record, serverName: connection.name)
        case nil:
            break
        }
    }

    private func flushHistory() {
        historyRefreshTask?.cancel()
        historyRefreshTask = nil
        historyStore.flush()
        transferRecords = historyStore.allRecords()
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
