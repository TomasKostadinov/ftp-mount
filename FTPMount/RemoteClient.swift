import Darwin
import Foundation

struct RemoteClient {
    let connection: FTPConnection
    let password: String

    private var ftp: FTPClient { FTPClient(connection: connection, password: password) }
    private var sftp: SFTPClient { SFTPClient(connection: connection, password: password) }

    func test() async throws {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.test()
        case .sftp: try await sftp.test()
        }
    }

    func list(path: String) async throws -> [FTPEntry] {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.list(path: path)
        case .sftp: try await sftp.list(path: path)
        }
    }

    func download(remotePath: String, to localURL: URL) async throws {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.download(remotePath: remotePath, to: localURL)
        case .sftp: try await sftp.download(remotePath: remotePath, to: localURL)
        }
    }

    func upload(localURL: URL, remotePath: String) async throws {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.upload(localURL: localURL, remotePath: remotePath)
        case .sftp: try await sftp.upload(localURL: localURL, remotePath: remotePath)
        }
    }

    func createDirectory(path: String) async throws {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.createDirectory(path: path)
        case .sftp: try await sftp.createDirectory(path: path)
        }
    }

    func removeFile(path: String) async throws {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.removeFile(path: path)
        case .sftp: try await sftp.removeFile(path: path)
        }
    }

    func removeDirectory(path: String) async throws {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.removeDirectory(path: path)
        case .sftp: try await sftp.removeDirectory(path: path)
        }
    }

    func rename(from: String, to: String) async throws {
        switch connection.remoteProtocol {
        case .ftp: try await ftp.rename(from: from, to: to)
        case .sftp: try await sftp.rename(from: from, to: to)
        }
    }
}

private struct SFTPClient {
    let connection: FTPConnection
    let password: String
    private let runner = ProcessRunner()

    func test() async throws { _ = try await list(path: connection.normalizedRemotePath) }

    func list(path: String) async throws -> [FTPEntry] {
        let result = try await request("ls -la \(quoted(path))\n")
        let base = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let listedPrefix = " \(base)/"
        let listing = result.stdoutString.split(whereSeparator: \Character.isNewline)
            .filter { line in
                guard let first = line.first else { return false }
                return "-dl".contains(first)
            }
            .map { line -> String in
                guard let range = line.range(of: listedPrefix, options: .backwards) else { return String(line) }
                return String(line[..<range.lowerBound]) + " " + String(line[range.upperBound...])
            }
            .joined(separator: "\n")
        return try FTPClient(connection: connection, password: password).parseLIST(listing)
    }

    func download(remotePath: String, to localURL: URL) async throws {
        let partial = localURL.appendingPathExtension("ftpmount-partial")
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await request("get \(quoted(remotePath)) \(quoted(partial.path))\n")
        if FileManager.default.fileExists(atPath: localURL.path) {
            _ = try FileManager.default.replaceItemAt(localURL, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: localURL)
        }
    }

    func upload(localURL: URL, remotePath: String) async throws {
        _ = try await request("put \(quoted(localURL.path)) \(quoted(remotePath))\n")
    }

    func createDirectory(path: String) async throws { _ = try await request("mkdir \(quoted(path))\n") }
    func removeFile(path: String) async throws { _ = try await request("rm \(quoted(path))\n") }
    func removeDirectory(path: String) async throws { _ = try await request("rmdir \(quoted(path))\n") }
    func rename(from: String, to: String) async throws {
        _ = try await request("rename \(quoted(from)) \(quoted(to))\n")
    }

    private func request(_ batch: String) async throws -> ProcessResult {
        guard !connection.host.isEmpty,
              !connection.host.contains(where: { $0.isWhitespace || "/?#@".contains($0) }) else {
            throw FTPClientError.invalidHost
        }
        var arguments = [
            "-q", "-b", "-", "-P", String(connection.port),
            "-o", "BatchMode=no",
            "-o", "ConnectTimeout=\(connection.effectiveConnectionTimeout)",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2"
        ]
        if connection.shouldVerifyHostKey {
            arguments += ["-o", "StrictHostKeyChecking=accept-new"]
        } else {
            arguments += ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null"]
        }
        if !connection.keyPath.isEmpty { arguments += ["-i", connection.keyPath] }
        arguments += ["-o", "User=\(connection.username)", "--", connection.host]

        var environment: [String: String] = [:]
        var passwordFile: URL?
        if !password.isEmpty {
            let files = FileManager.default
            let helper = try askpassHelper()
            let secret = files.temporaryDirectory.appendingPathComponent("ftpmount-password-\(UUID().uuidString)")
            try Data(password.utf8).write(to: secret, options: [.atomic, .completeFileProtection])
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secret.path)
            passwordFile = secret
            environment = [
                "SSH_ASKPASS": helper.path,
                "SSH_ASKPASS_REQUIRE": "force",
                "DISPLAY": "ftpmount",
                "FTPMOUNT_PASSWORD_FILE": secret.path
            ]
        }
        defer { if let passwordFile { try? FileManager.default.removeItem(at: passwordFile) } }
        return try await runner.checked("/usr/bin/sftp", arguments: arguments, stdin: Data(batch.utf8),
                                        environment: environment,
                                        timeoutSeconds: connection.effectiveTransferTimeout)
    }

    private func askpassHelper() throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FTPMount/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let helper = support.appendingPathComponent("askpass")
        if !FileManager.default.fileExists(atPath: helper.path) {
            try Data("#!/bin/sh\nexec /bin/cat \"$FTPMOUNT_PASSWORD_FILE\"\n".utf8).write(to: helper, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        }
        return helper
    }

    private func quoted(_ value: String) -> String {
        let safe = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        return "\"\(safe)\""
    }
}

enum ConnectionDiagnostics {
    static func message(for error: Error, connection: FTPConnection) -> String {
        if case ProcessRunnerError.timedOut(let seconds) = error {
            return "Connection timed out after \(seconds) seconds. Check the host, port, firewall, and timeout setting."
        }
        if case ProcessRunnerError.nonZeroExit(_, let status, let rawMessage) = error {
            let message = rawMessage.lowercased()
            if status == 6 || message.contains("could not resolve hostname") || message.contains("could not resolve host") {
                return "The hostname could not be resolved. Check “\(connection.host)” and your DNS or network connection."
            }
            if status == 7 || message.contains("connection refused") || message.contains("operation timed out") {
                return "Could not connect to \(connection.host):\(connection.port). Check the port, firewall, VPN, and whether the server is online."
            }
            if status == 60 || message.contains("certificate") {
                return "TLS certificate verification failed. Check the server certificate, or disable verification only if you trust this server."
            }
            if status == 67 || message.contains("permission denied") || message.contains("authentication failed") {
                return "Authentication failed. Check the username, password, private key, and server login method."
            }
            if message.contains("host key verification failed") || message.contains("remote host identification has changed") {
                return "SSH host-key verification failed. The server identity may have changed; verify it before updating known_hosts."
            }
            if message.contains("no such file") || message.contains("couldn't stat remote file") {
                return "The remote folder does not exist or is not accessible: \(connection.normalizedRemotePath)"
            }
            return "The server rejected the connection (code \(status)). \(rawMessage)"
        }
        return error.localizedDescription
    }

    static func shouldRetry(_ error: Error) -> Bool {
        if case ProcessRunnerError.timedOut = error { return true }
        if case ProcessRunnerError.nonZeroExit(_, let status, let rawMessage) = error {
            let permanent = ["permission denied", "authentication failed", "login incorrect", "no such file",
                             "not found", "certificate", "host key verification failed"]
            if permanent.contains(where: { rawMessage.localizedCaseInsensitiveContains($0) }) { return false }
            return [5, 6, 7, 18, 28, 52, 55, 56, 255].contains(status)
        }
        return true
    }
}
