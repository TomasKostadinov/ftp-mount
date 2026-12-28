import Foundation
import FileProvider

/// Isolated behind a protocol so mount tests don't need Finder or a signing identity.
@MainActor
protocol ProviderDomainManaging {
    func connect(_ connection: FTPConnection) async throws -> URL
    func eject(_ connection: FTPConnection) async throws -> URL?
    func remove(_ connection: FTPConnection) async throws
    func existing() async throws -> [(UUID, MountState)]
}

@MainActor
struct ProviderDomainManager: ProviderDomainManaging {
    private func domain(_ connection: FTPConnection) -> NSFileProviderDomain {
        NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(connection.id.uuidString), displayName: connection.safeVolumeName)
    }

    func connect(_ connection: FTPConnection) async throws -> URL {
        try Task.checkCancellation()
        let domain = domain(connection)
        let registered = try await NSFileProviderManager.domains().contains {
            $0.identifier == domain.identifier
        }
        if !registered {
            try ProviderShared.clearMountCache(in: ProviderShared.directory(connection.id))
            try await NSFileProviderManager.add(domain)
        }
        guard let manager = NSFileProviderManager(for: domain) else { throw ProviderError.noSuchItem }
        try await manager.reconnect()
        try Task.checkCancellation()
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }

    func eject(_ connection: FTPConnection) async throws -> URL? {
        let identifier = NSFileProviderDomainIdentifier(connection.id.uuidString)
        guard let registered = try await NSFileProviderManager.domains().first(where: {
            $0.identifier == identifier
        }) else { return nil }
        // Drop the downloaded cache without asking File Provider to flush remote
        // writes. Only unsynced local edits are eligible for recovery.
        let unsynced = try await NSFileProviderManager.remove(registered, mode: .preserveDirtyUserData)
        // A fresh mount requires a successful reset even if cleanup here fails.
        try? ProviderShared.clearMountCache(in: ProviderShared.directory(connection.id))
        return unsynced
    }

    func remove(_ connection: FTPConnection) async throws {
        let domain = domain(connection)
        if let manager = NSFileProviderManager(for: domain) { try await manager.waitForChanges(below: .rootContainer) }
        _ = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
    }

    func existing() async throws -> [(UUID, MountState)] {
        var result: [(UUID, MountState)] = []
        for domain in try await NSFileProviderManager.domains() {
            guard let id = UUID(uuidString: domain.identifier.rawValue) else { continue }
            if domain.isDisconnected {
                result.append((id, .disconnectedLocation))
            } else if let manager = NSFileProviderManager(for: domain),
                      let url = try? await manager.getUserVisibleURL(for: .rootContainer) {
                result.append((id, .mounted(url)))
            }
        }
        return result
    }
}
