import Foundation

struct FTPEntry: Equatable, Sendable {
    enum Kind: Sendable { case file, directory, link }
    let name: String
    let kind: Kind
    let size: UInt64
    let modified: Date?
}

enum FTPClientError: LocalizedError {
    case invalidHost
    case unsafePath
    case malformedListing(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost: "Enter a valid server hostname."
        case .unsafePath: "The server returned an unsafe file path."
        case .malformedListing(let line): "Could not understand the server listing: \(line)"
        }
    }
}

struct FTPClient {
    let connection: FTPConnection
    let password: String
    private let runner = ProcessRunner()

    func test() async throws {
        guard !connection.host.isEmpty, !connection.host.contains(where: { $0.isWhitespace || "/?#@".contains($0) }) else {
            throw FTPClientError.invalidHost
        }
        _ = try await list(path: connection.normalizedRemotePath)
    }

    func list(path: String) async throws -> [FTPEntry] {
        do {
            let result = try await request(["--request", "MLSD", url(for: path, directory: true)], captureListing: true)
            let parsed = parseMLSD(result.stdoutString)
            if !parsed.isEmpty { return parsed }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Many older FTP servers do not implement MLSD. LIST is the compatibility path.
        }
        let result = try await request([url(for: path, directory: true)], captureListing: true)
        return try parseLIST(result.stdoutString)
    }

    func download(remotePath: String, to localURL: URL) async throws {
        let partial = localURL.appendingPathExtension("ftpmount-partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await request(["--output", partial.path, url(for: remotePath, directory: false)])
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: localURL.path) {
            _ = try FileManager.default.replaceItemAt(localURL, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: localURL)
        }
    }

    func upload(localURL: URL, remotePath: String) async throws {
        _ = try await request(["--ftp-create-dirs", "--upload-file", localURL.path,
                               url(for: remotePath, directory: false)])
    }

    func createDirectory(path: String) async throws {
        _ = try await quote("MKD \(quotePath(path))")
    }

    func removeFile(path: String) async throws {
        _ = try await quote("DELE \(quotePath(path))")
    }

    func removeDirectory(path: String) async throws {
        _ = try await quote("RMD \(quotePath(path))")
    }

    func rename(from: String, to: String) async throws {
        _ = try await request(["--quote", "RNFR \(quotePath(from))", "--quote", "RNTO \(quotePath(to))",
                               url(for: connection.normalizedRemotePath, directory: true)])
    }

    private func quote(_ command: String) async throws -> ProcessResult {
        try await request(["--quote", command, url(for: connection.normalizedRemotePath, directory: true)])
    }

    private func request(_ operationArguments: [String], captureListing: Bool = false) async throws -> ProcessResult {
        let arguments = [
            "--silent", "--show-error", "--fail", "--verbose",
            "--connect-timeout", String(connection.effectiveConnectionTimeout),
            "--max-time", String(connection.effectiveTransferTimeout),
            "--ftp-method", "singlecwd", "--config", "-"
        ] + securityArguments + operationArguments
        let transcript = FTPCommandTranscript(connectionID: connection.id, password: password)
        let result = try await runner.run("/usr/bin/curl", arguments: arguments,
                                        stdin: Data(credentialsConfig.utf8),
                                        timeoutSeconds: connection.effectiveTransferTimeout + 2,
                                        onStderr: { transcript.receive($0) })
        if captureListing, result.status == 0, !result.timedOut {
            transcript.recordListing(result.stdout)
        }
        if result.timedOut {
            let error = ProcessRunnerError.timedOut(seconds: connection.effectiveTransferTimeout + 2)
            transcript.recordFailure(error.localizedDescription)
            throw error
        }
        guard result.status == 0 else {
            // Verbose protocol lines include credentials; only expose curl's own diagnostic.
            let diagnostic = result.stderrString.components(separatedBy: .newlines)
                .filter { $0.hasPrefix("curl:") }.joined(separator: "\n")
            let message = password.isEmpty ? diagnostic : diagnostic.replacingOccurrences(of: password, with: "[REDACTED]")
            let detail = message.isEmpty ? "FTP request failed" : message
            transcript.recordFailure(detail)
            throw ProcessRunnerError.nonZeroExit(executable: "/usr/bin/curl", status: result.status, message: detail)
        }
        return result
    }

    private var securityArguments: [String] {
        var args: [String] = []
        if connection.security == .explicitTLS { args.append("--ssl-reqd") }
        if !connection.verifyTLS { args.append("--insecure") }
        return args
    }

    private var credentialsConfig: String {
        "user = \"\(escapeConfig(connection.username + ":" + password))\"\n"
    }

    private func escapeConfig(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    private func url(for path: String, directory: Bool) -> String {
        guard !connection.host.isEmpty else { return "invalid://" }
        let scheme = connection.security == .implicitTLS ? "ftps" : "ftp"
        let normalized = normalizedPath(path)
        let pathSegmentCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~!$&'()*+,;=:@"))
        let encoded = normalized.split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: pathSegmentCharacters) ?? String($0) }
            .joined(separator: "/")
        let suffix = directory && !encoded.isEmpty ? "/" : ""
        let host = connection.host.contains(":") && !connection.host.hasPrefix("[") ? "[\(connection.host)]" : connection.host
        return "\(scheme)://\(host):\(connection.port)/\(encoded)\(suffix)"
    }

    private func normalizedPath(_ value: String) -> String {
        var components: [String] = []
        for component in value.split(separator: "/") {
            if component == "." || component.isEmpty { continue }
            if component == ".." { _ = components.popLast() } else { components.append(String(component)) }
        }
        return "/" + components.joined(separator: "/")
    }

    private func quotePath(_ path: String) -> String {
        // CR/LF would inject another FTP command. Other spaces are valid in FTP paths.
        normalizedPath(path).replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    func parseMLSD(_ listing: String) -> [FTPEntry] {
        // Construct formatters per listing, not per file (large folders contain tens of thousands).
        let seconds = Self.mlsdFormatter("yyyyMMddHHmmss")
        let fractional = Self.mlsdFormatter("yyyyMMddHHmmss.SSS")
        return listing.split(whereSeparator: \Character.isNewline).compactMap { raw in
            let line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let split = line.firstIndex(of: " ") else { return nil }
            let factsPart = line[..<split]
            let name = String(line[line.index(after: split)...]).trimmingCharacters(in: .whitespaces)
            guard name != ".", name != "..", isSafeName(name) else { return nil }
            var facts: [String: String] = [:]
            for fact in factsPart.split(separator: ";") {
                let pair = fact.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2 { facts[pair[0].lowercased()] = pair[1] }
            }
            let type = facts["type"]?.lowercased() ?? "file"
            if type == "cdir" || type == "pdir" { return nil }
            let kind: FTPEntry.Kind = type.hasPrefix("dir") ? .directory : (type.contains("slink") ? .link : .file)
            return FTPEntry(name: name, kind: kind, size: UInt64(facts["size"] ?? "") ?? 0,
                            modified: facts["modify"].flatMap { ($0.contains(".") ? fractional : seconds).date(from: $0) })
        }
    }

    func parseLIST(_ listing: String) throws -> [FTPEntry] {
        let dated = Self.mlsdFormatter("MMM d yyyy")
        let recent = Self.mlsdFormatter("MMM d yyyy HH:mm")
        let windows = Self.mlsdFormatter("MM-dd-yy hh:mma")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date()
        let year = calendar.component(.year, from: now)
        var entries: [FTPEntry] = []
        for raw in listing.split(whereSeparator: \Character.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.lowercased().hasPrefix("total ") { continue }
            let fields = line.split(omittingEmptySubsequences: true, whereSeparator: \Character.isWhitespace)
            if fields.count >= 9, let marker = fields.first?.first, "-dl".contains(marker) {
                let name = fields[8...].joined(separator: " ").components(separatedBy: " -> ").first ?? ""
                guard isSafeName(name) else { continue }
                let kind: FTPEntry.Kind = marker == "d" ? .directory : (marker == "l" ? .link : .file)
                var modified: Date?
                if fields[7].contains(":") {
                    modified = recent.date(from: "\(fields[5]) \(fields[6]) \(year) \(fields[7])")
                    if let date = modified, date > now.addingTimeInterval(86400) {
                        modified = calendar.date(byAdding: .year, value: -1, to: date)
                    }
                } else { modified = dated.date(from: fields[5...7].joined(separator: " ")) }
                entries.append(FTPEntry(name: name, kind: kind, size: UInt64(fields[4]) ?? 0, modified: modified))
                continue
            }
            // Microsoft/IIS format: 09-15-26  11:42AM       <DIR> name
            if fields.count >= 4, fields[0].contains("-"), fields[1].uppercased().hasSuffix("M") {
                let isDirectory = fields[2].uppercased() == "<DIR>"
                let name = fields[3...].joined(separator: " ")
                guard isSafeName(name) else { continue }
                entries.append(FTPEntry(name: name, kind: isDirectory ? .directory : .file,
                                        size: isDirectory ? 0 : UInt64(fields[2]) ?? 0,
                                        modified: windows.date(from: "\(fields[0]) \(fields[1])")))
                continue
            }
            throw FTPClientError.malformedListing(line)
        }
        return entries
    }

    private func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private static func mlsdFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }
}
