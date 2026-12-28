import Foundation

enum RemoteProtocol: String, Codable, CaseIterable, Identifiable {
    case ftp
    case sftp

    var id: String { rawValue }
    var title: String { self == .ftp ? "FTP / FTPS" : "SFTP (SSH)" }
    var defaultPort: Int { self == .ftp ? 21 : 22 }
}

enum FTPSecurity: String, Codable, CaseIterable, Identifiable {
    case none
    case explicitTLS
    case implicitTLS

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "FTP"
        case .explicitTLS: "FTP with explicit TLS"
        case .implicitTLS: "Implicit FTPS"
        }
    }
}

struct FTPConnection: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name = "My FTP"
    var host = ""
    var port = 21
    var username = "anonymous"
    var remotePath = "/"
    var security: FTPSecurity = .explicitTLS
    var verifyTLS = true
    var protocolKind: RemoteProtocol? = .ftp
    var verifyHostKey: Bool? = true
    var privateKeyPath: String? = ""
    var connectionTimeout: Int? = 15
    var transferTimeout: Int? = 600
    var readOnly = false
    var mountAtLogin = false
    var refreshInterval = 60

    var remoteProtocol: RemoteProtocol { protocolKind ?? .ftp }
    var shouldVerifyHostKey: Bool { verifyHostKey ?? true }
    var keyPath: String { privateKeyPath ?? "" }
    var effectiveConnectionTimeout: Int { max(3, connectionTimeout ?? 15) }
    var effectiveTransferTimeout: Int { max(effectiveConnectionTimeout, transferTimeout ?? 600) }

    var protocolTitle: String {
        remoteProtocol == .sftp ? "SFTP" : security.title
    }

    var normalizedRemotePath: String {
        var value = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = "/" }
        if !value.hasPrefix("/") { value = "/" + value }
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }

    var safeVolumeName: String {
        let forbidden = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "FTP Server" : cleaned
    }
}

enum MountState: Equatable {
    enum ToolbarControls: Equatable {
        case connected
        case disconnected
        case disconnectedLocation
        case cancellable
        case busy
    }

    case unmounted
    case disconnectedLocation
    case syncing(String)
    case mounted(URL)
    case failed(String)

    var isMounted: Bool {
        if case .mounted = self { return true }
        return false
    }

    func toolbarControls(canCancelMount: Bool) -> ToolbarControls {
        switch self {
        case .mounted: .connected
        case .disconnectedLocation: .disconnectedLocation
        case .syncing: canCancelMount ? .cancellable : .busy
        case .unmounted, .failed: .disconnected
        }
    }

    func secondaryDetail(activity: String?) -> String? {
        let detail: String
        switch self {
        case .mounted(let url): detail = activity ?? url.path
        case .disconnectedLocation: detail = activity ?? "This location is offline and still listed in Finder. Use Eject to remove it."
        case .syncing: return nil
        case .failed: detail = "The last operation did not complete."
        case .unmounted: detail = activity ?? "Ready to connect as a Finder location."
        }
        return detail.isEmpty || detail == label ? nil : detail
    }

    var label: String {
        switch self {
        case .unmounted: "Disconnected"
        case .disconnectedLocation: "Offline in Finder"
        case .syncing(let message): message
        case .mounted: "Connected"
        case .failed: "Needs attention"
        }
    }
}
