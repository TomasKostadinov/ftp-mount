import AppKit
import Foundation

@MainActor
final class MountController: ObservableObject {
    @Published private(set) var states: [UUID: MountState] = [:]
    @Published private(set) var recentActivity: [UUID: String] = [:]
    @Published private(set) var transferRecords: [UUID: [TransferRecord]] = [:]
    private let manager: any ProviderDomainManaging
    private let prepare: (FTPConnection) throws -> Void
    private let openInFinder: Bool
    private var mountingTasks: [UUID: Task<Void, Never>] = [:]
    private var connections: [UUID: FTPConnection] = [:]
    private var logTask: Task<Void, Never>?
    private let historyStore: TransferHistoryStore

    init(manager: (any ProviderDomainManaging)? = nil, openInFinder: Bool = true,
         prepare: @escaping (FTPConnection) throws -> Void = {
             try ProviderShared.prepare($0, password: KeychainStore.password(for: $0.id))
         }, historyRootURL: URL? = nil) {
        self.manager = manager ?? ProviderDomainManager(); self.openInFinder = openInFinder; self.prepare = prepare
        historyStore = TransferHistoryStore(rootURL: historyRootURL ?? TransferHistoryStore.defaultRootURL())
        transferRecords = historyStore.allRecords()
    }

    func restore(_ saved: [FTPConnection]) async {
        if let root = try? ProviderShared.root() { FTPCommandLogStore.shared.configurePersistence(root: root) }
        for connection in saved { connections[connection.id] = connection }
        do {
            for (id, url) in try await manager.existing() { states[id] = .mounted(url) }
        } catch { /* No domains yet, or extension not installed. Connect reports the actionable error. */ }
        startLogRefresh()
    }

    func state(for connection: FTPConnection) -> MountState { states[connection.id] ?? .unmounted }
    func canCancelMount(_ connection: FTPConnection) -> Bool { mountingTasks[connection.id].map { !$0.isCancelled } ?? false }
    var hasActiveMounts: Bool { !mountingTasks.isEmpty }

    func mount(_ connection: FTPConnection) async {
        guard mountingTasks[connection.id] == nil, !state(for: connection).isMounted else { return }
        if case .syncing = state(for: connection) { return }
        connections[connection.id] = connection
        states[connection.id] = .syncing("Connecting Finder…")
        let task = Task {
            defer { mountingTasks[connection.id] = nil }
            do {
                try Task.checkCancellation()
                try prepare(connection)
                if let root = try? ProviderShared.root() { FTPCommandLogStore.shared.configurePersistence(root: root) }
                let url = try await manager.connect(connection)
                states[connection.id] = .mounted(url)
                recentActivity[connection.id] = "On-demand files · Downloads when opened"
                startLogRefresh()
                if openInFinder { NSWorkspace.shared.open(url) }
            } catch {
                if error is CancellationError || Task.isCancelled {
                    states[connection.id] = .unmounted
                    recentActivity[connection.id] = "Connection cancelled"
                } else { states[connection.id] = .failed(error.localizedDescription) }
            }
        }
        mountingTasks[connection.id] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelMount(_ connection: FTPConnection) { mountingTasks[connection.id]?.cancel() }

    func unmount(_ connection: FTPConnection) async {
        if let task = mountingTasks[connection.id] { task.cancel(); await task.value }
        let prior = state(for: connection)
        states[connection.id] = .syncing("Finishing pending uploads…")
        do {
            try await manager.disconnect(connection)
            states[connection.id] = .unmounted
            recentActivity[connection.id] = "Disconnected · Cached files and pending work preserved"
        } catch {
            states[connection.id] = prior
            recentActivity[connection.id] = "Could not disconnect: \(error.localizedDescription)"
        }
    }

    func remove(_ connection: FTPConnection) async throws {
        if let task = mountingTasks[connection.id] { task.cancel(); await task.value }
        try await manager.remove(connection)
        try ProviderShared.removeConfiguration(connection.id)
        states[connection.id] = .unmounted
        connections[connection.id] = nil
    }

    // File Provider runs independently of the UI; quitting must not disconnect Finder locations.
    func unmountAll() async {
        let pending = Array(mountingTasks.values)
        for task in pending { task.cancel() }
        for task in pending { await task.value }
    }

    func validate(_ connection: FTPConnection, password: String) async throws {
        let client = RemoteClient(connection: connection, password: password)
        do { try await client.test(); await client.close() }
        catch { await client.close(); throw error }
    }
    func test(_ connection: FTPConnection) async {
        guard mountingTasks[connection.id] == nil else { return }
        let prior = state(for: connection)
        states[connection.id] = .syncing("Testing connection…")
        do {
            try await validate(connection, password: KeychainStore.password(for: connection.id))
            states[connection.id] = prior
            recentActivity[connection.id] = "Connection successful"
        } catch {
            states[connection.id] = prior.isMounted ? prior : .failed(ConnectionDiagnostics.message(for: error, connection: connection))
            recentActivity[connection.id] = error.localizedDescription
        }
    }
    func reveal(_ connection: FTPConnection) {
        if case .mounted(let url) = state(for: connection) { NSWorkspace.shared.open(url) }
    }
    func transfers(for connection: FTPConnection) -> [TransferRecord] { transferRecords[connection.id] ?? [] }
    func clearTransferHistory(for connection: FTPConnection) {
        ProviderShared.clearTransfers(connection.id)
        historyStore.clear(connectionID: connection.id)
        transferRecords[connection.id] = []
    }
    private func startLogRefresh() {
        guard logTask == nil else { return }
        logTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                for id in self.connections.keys {
                    let provider = ProviderShared.transfers(id)
                    let providerIDs = Set(provider.map(\.id))
                    self.transferRecords[id] = (provider + self.historyStore.records(for: id).filter { !providerIDs.contains($0.id) })
                        .sorted { $0.startedAt > $1.startedAt }
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}
