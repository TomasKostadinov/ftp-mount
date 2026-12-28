import Foundation
import FileProvider

/// Isolated behind a protocol so mount tests don't need Finder or a signing identity.
@MainActor
protocol ProviderDomainManaging {
    func connect(_ connection: FTPConnection) async throws -> URL
    func disconnect(_ connection: FTPConnection) async throws
    func remove(_ connection: FTPConnection) async throws
    func existing() async throws -> [(UUID, URL)]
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
        if !registered { try await NSFileProviderManager.add(domain) }
        guard let manager = NSFileProviderManager(for: domain) else { throw ProviderError.noSuchItem }
        try await manager.reconnect()
        try Task.checkCancellation()
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }

    func disconnect(_ connection: FTPConnection) async throws {
        guard let manager = NSFileProviderManager(for: domain(connection)) else { return }
        // Preserve all local edits if an upload fails. Never remove a domain just to disconnect it.
        try await manager.waitForChanges(below: .rootContainer)
        try await manager.disconnect(reason: "Disconnected in FTP Mount", options: [])
    }

    func remove(_ connection: FTPConnection) async throws {
        let domain = domain(connection)
        if let manager = NSFileProviderManager(for: domain) { try await manager.waitForChanges(below: .rootContainer) }
        _ = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
    }

    func existing() async throws -> [(UUID, URL)] {
        var result: [(UUID, URL)] = []
        for domain in try await NSFileProviderManager.domains() where !domain.isDisconnected {
            guard let id = UUID(uuidString: domain.identifier.rawValue), let manager = NSFileProviderManager(for: domain) else { continue }
            if let url = try? await manager.getUserVisibleURL(for: .rootContainer) { result.append((id, url)) }
        }
        return result
    }
}
