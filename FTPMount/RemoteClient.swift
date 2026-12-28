import Darwin
import Foundation

struct RemoteDownload: Sendable {
    let remotePath: String
    let localURL: URL
}

protocol RemoteReading: Sendable {
    var preferredDownloadBatchSize: Int { get }
    func list(path: String) async throws -> [FTPEntry]
    func download(remotePath: String, to localURL: URL) async throws
    func downloadBatch(_ files: [RemoteDownload]) async throws
}

extension RemoteReading {
    var preferredDownloadBatchSize: Int { 1 }
    func downloadBatch(_ files: [RemoteDownload]) async throws {
        for file in files { try await download(remotePath: file.remotePath, to: file.localURL) }
    }
}

struct RemoteClient: RemoteReading {
    let connection: FTPConnection
    let password: String
    private let transport = SFTPTransport()

    private var ftp: FTPClient { FTPClient(connection: connection, password: password) }
    private var sftp: SFTPClient { SFTPClient(connection: connection, password: password, transport: transport) }
    var preferredDownloadBatchSize: Int { connection.remoteProtocol == .sftp ? 32 : 1 }

    func downloadBatch(_ files: [RemoteDownload]) async throws {
        if connection.remoteProtocol == .sftp { try await sftp.downloadBatch(files) }
        else {
            for file in files { try await ftp.download(remotePath: file.remotePath, to: file.localURL) }
        }
    }

    func close() async {
        if connection.remoteProtocol == .sftp { await transport.close() }
    }

    func sftpTransportIdentifier() async throws -> String {
        let result = try await ProcessRunner().checked("/usr/bin/ssh", arguments: [
            "-S", transport.controlPath, "-O", "check", "--", "localhost"
        ], workingDirectory: transport.directory, timeoutSeconds: 2)
        return result.stderrString
    }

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

final class SFTPTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var connecting: Task<Void, Error>?
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ftpmount-\(UUID().uuidString)", isDirectory: true)
    // OpenSSH adds a suffix when binding the socket. Use a relative path so the
    // sandbox's temporary directory does not count toward the socket path limit.
    let controlPath = "ssh"
    private var socket: URL { directory.appendingPathComponent(controlPath) }
    var isConnected: Bool { FileManager.default.fileExists(atPath: socket.path) }

    func prepare() throws {
        try lock.withLock {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                         attributes: [.posixPermissions: 0o700])
            }
        }
    }

    func connect(arguments: [String], environment: [String: String], timeout: Int) async throws {
        let task: Task<Void, Error>? = lock.withLock {
            if FileManager.default.fileExists(atPath: socket.path) { return nil }
            if let connecting { return connecting }
            let task = Task {
                _ = try await ProcessRunner().checked("/usr/bin/ssh", arguments: arguments,
                                                      environment: environment, workingDirectory: directory,
                                                      timeoutSeconds: timeout)
            }
            connecting = task
            return task
        }
        guard let task else { return }
        defer { lock.withLock { connecting = nil } }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func close() async {
        // Cleanup is deliberately independent of a cancelled mount task.
        if isConnected {
            _ = try? await Task {
                try await ProcessRunner().run("/usr/bin/ssh",
                    arguments: ["-S", controlPath, "-O", "exit", "--", "localhost"],
                    workingDirectory: directory, timeoutSeconds: 2)
            }.value
        }
        try? FileManager.default.removeItem(at: directory)
    }

    deinit {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let directory = directory
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-S", controlPath, "-O", "exit", "--", "localhost"]
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in try? FileManager.default.removeItem(at: directory) }
        do { try process.run() }
        catch { try? FileManager.default.removeItem(at: directory) }
    }
}

private struct SFTPClient {
    let connection: FTPConnection
    let password: String
    let transport: SFTPTransport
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
        try await downloadBatch([RemoteDownload(remotePath: remotePath, localURL: localURL)])
    }

    func downloadBatch(_ files: [RemoteDownload]) async throws {
        let partials = files.map { $0.localURL.appendingPathExtension("ftpmount-partial") }
        defer { for partial in partials { try? FileManager.default.removeItem(at: partial) } }
        var commands = ""
        for (file, partial) in zip(files, partials) {
            try FileManager.default.createDirectory(at: file.localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            commands += "get \(quoted(file.remotePath)) \(quoted(partial.path))\n"
        }
        _ = try await request(commands)
        try Task.checkCancellation()
        for (file, partial) in zip(files, partials) {
            if FileManager.default.fileExists(atPath: file.localURL.path) {
                _ = try FileManager.default.replaceItemAt(file.localURL, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: file.localURL)
            }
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
        try transport.prepare()
        let transcript = SFTPCommandTranscript(connectionID: connection.id, password: password)
        // The multiplexed SSH master handles authentication before sftp runs its commands.
        // Batch mode echoes each command and stops at the first failed operation.
        var arguments = ["-q", "-b", "-"]
        arguments += [
            "-P", String(connection.port),
            "-o", "BatchMode=no",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(transport.controlPath)",
            "-o", "ControlPersist=60",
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
        if !password.isEmpty && !transport.isConnected {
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
        // sftp forces ControlMaster=no internally. Start the reusable SSH master explicitly.
        var masterArguments = ["-N", "-f", "-o", "ClearAllForwardings=yes",
                               "-o", "ForwardAgent=no", "-o", "ForwardX11=no"]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-b" { index += 2; continue }
            if argument != "-q" {
                masterArguments.append(argument == "-P" ? "-p" :
                    (argument == "ControlMaster=auto" ? "ControlMaster=yes" : argument))
            }
            index += 1
        }
        do {
            try await transport.connect(arguments: masterArguments, environment: environment,
                                        timeout: connection.effectiveConnectionTimeout)
        } catch {
            if !(error is CancellationError) { transcript.recordConnectionFailure(error) }
            throw error
        }
        let result = try await runner.run("/usr/bin/sftp", arguments: arguments, stdin: Data(batch.utf8),
                                              environment: environment, workingDirectory: transport.directory,
                                              timeoutSeconds: connection.effectiveTransferTimeout)
        let commandErrors = result.stderrString.split(whereSeparator: \Character.isNewline)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("Warning:") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        transcript.record(batch: batch, result: result, diagnostics: commandErrors)
        if result.timedOut {
            throw ProcessRunnerError.timedOut(seconds: connection.effectiveTransferTimeout)
        }
        if result.status != 0 || !commandErrors.isEmpty {
            throw ProcessRunnerError.nonZeroExit(executable: "/usr/bin/sftp", status: result.status == 0 ? 1 : result.status,
                                                 message: commandErrors.isEmpty ? "SFTP request failed" : commandErrors)
        }
        return result
    }

    private func askpassHelper() throws -> URL {
        let bundle = Bundle.main.bundleURL
        let contents = bundle.pathExtension == "appex"
            ? bundle.deletingLastPathComponent().deletingLastPathComponent()
            : bundle.appendingPathComponent("Contents", isDirectory: true)
        let embedded = contents.appendingPathComponent("Helpers/FTPMountAskPass")
        if bundle.pathExtension == "appex" || bundle.pathExtension == "app" {
            guard FileManager.default.isExecutableFile(atPath: embedded.path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [
                    NSLocalizedDescriptionKey: "The SFTP password helper is missing. Reinstall FTP Mount.",
                    NSFilePathErrorKey: embedded.path
                ])
            }
            return embedded
        }

        // Standalone test and legacy sync binaries have no containing app bundle.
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
        if error is CancellationError { return false }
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
