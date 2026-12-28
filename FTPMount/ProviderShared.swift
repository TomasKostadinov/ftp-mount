import Foundation
import Security

/// App/extension contract. Passwords never enter the shared configuration JSON.
enum ProviderShared {
    static let groupID = "group.com.ftpmount.shared"
    static let credentialService = "com.ftpmount.provider.credentials"

    static func root() throws -> URL {
        try root(containerURL: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)) {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
        }
    }

    static func root(containerURL: URL?, createDirectory: (URL) throws -> Void) throws -> URL {
        guard let containerURL else { throw unavailableContainer() }
        let directory = containerURL.appendingPathComponent("Provider", isDirectory: true)
        do {
            try createDirectory(directory)
        } catch {
            throw unavailableContainer(underlying: error)
        }
        return directory
    }

    private static func unavailableContainer(underlying: Error? = nil) -> Error {
        var info: [String: Any] = [NSLocalizedDescriptionKey:
            "File Provider storage is unavailable. The app and extension must be development-signed with an Apple team and the \(groupID) App Group enabled. Configure Configuration/Signing.xcconfig, then rebuild and install the app."]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: "FTPMount.FileProvider", code: 1, userInfo: info)
    }

    static func directory(_ id: UUID) throws -> URL {
        let url = try root().appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func configuration(_ id: UUID) throws -> FTPConnection {
        try JSONDecoder().decode(FTPConnection.self, from: Data(contentsOf: directory(id).appendingPathComponent("connection.json")))
    }

    static func clearMountCache(in directory: URL) throws {
        do {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("metadata.json"))
        } catch CocoaError.fileNoSuchFile {}
    }

    static func prepare(_ connection: FTPConnection, password: String) throws {
        let directory = try directory(connection.id)
        if let prior = try? configuration(connection.id) {
            guard prior.host == connection.host, prior.port == connection.port,
                  prior.username == connection.username, prior.remoteProtocol == connection.remoteProtocol,
                  prior.normalizedRemotePath == connection.normalizedRemotePath else {
                throw NSError(domain: "FTPMount.FileProvider", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "This Finder location belongs to a different server or remote folder. Add a new connection to keep cached files and pending edits separate."])
            }
        }
        var exported = connection
        if !connection.keyPath.isEmpty {
            let key = directory.appendingPathComponent("ssh-key")
            try Data(contentsOf: URL(fileURLWithPath: connection.keyPath)).write(to: key, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
            exported.privateKeyPath = key.path
        }
        try savePassword(password, id: connection.id)
        try JSONEncoder().encode(exported).write(to: directory.appendingPathComponent("connection.json"), options: .atomic)
    }

    private static func keychainQuery(_ id: UUID) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: credentialService,
                                  kSecAttrAccount as String: id.uuidString,
                                  kSecUseDataProtectionKeychain as String: true]
        if let group = Bundle.main.object(forInfoDictionaryKey: "ProviderKeychainAccessGroup") as? String, !group.isEmpty {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    static func password(_ id: UUID) throws -> String {
        var query = keychainQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = value as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func savePassword(_ password: String, id: UUID) throws {
        let query = keychainQuery(id)
        let values = [kSecValueData as String: Data(password.utf8)]
        let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(updated)) }
        var added = query
        added[kSecValueData as String] = Data(password.utf8)
        added[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(added as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func removeConfiguration(_ id: UUID) throws {
        let directory = try directory(id)
        // Keep the metadata and event journal; the system may have preserved unsynced documents.
        for name in ["connection.json", "ssh-key"] {
            let file = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        SecItemDelete(keychainQuery(id) as CFDictionary)
    }

    static func record(_ record: TransferRecord) {
        guard let root = try? directory(record.connectionID).appendingPathComponent("Transfers", isDirectory: true) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(record).write(to: root.appendingPathComponent(record.id.uuidString + ".json"), options: .atomic)
    }

    static func transfers(_ id: UUID) -> [TransferRecord] {
        guard let directory = try? directory(id).appendingPathComponent("Transfers"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(TransferRecord.self, from: $0) }
        }.sorted { $0.startedAt > $1.startedAt }
    }

    static func clearTransfers(_ id: UUID) {
        guard let directory = try? directory(id).appendingPathComponent("Transfers") else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}
