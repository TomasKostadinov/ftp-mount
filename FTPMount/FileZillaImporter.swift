import Foundation

struct ImportedConnection {
    var connection: FTPConnection
    var password: String?
}

struct FileZillaImportResult {
    var servers: [ImportedConnection]
    var warnings: [String]
}

enum FileZillaImportError: LocalizedError {
    case invalidXML(String)
    case noServers

    var errorDescription: String? {
        switch self {
        case .invalidXML(let message): "The FileZilla XML could not be read: \(message)"
        case .noServers: "No supported FTP, FTPS, or SFTP servers were found in this FileZilla file."
        }
    }
}

final class FileZillaImporter: NSObject, XMLParserDelegate {
    private var servers: [ImportedConnection] = []
    private var warnings: [String] = []
    private var current: [String: String]?
    private var currentElement = ""
    private var currentText = ""
    private var passwordEncoding: String?
    private var parseError: Error?

    static func parse(data: Data) throws -> FileZillaImportResult {
        let importer = FileZillaImporter()
        let parser = XMLParser(data: data)
        parser.delegate = importer
        guard parser.parse() else {
            throw FileZillaImportError.invalidXML(parser.parserError?.localizedDescription ?? "Malformed XML")
        }
        if let error = importer.parseError { throw error }
        guard !importer.servers.isEmpty else { throw FileZillaImportError.noServers }
        return FileZillaImportResult(servers: importer.servers, warnings: importer.warnings)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        currentText = ""
        if elementName == "Server" { current = [:] }
        if elementName == "Pass" { passwordEncoding = attributeDict["encoding"] }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { currentText += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        guard current != nil else { return }
        if elementName == "Server" {
            finishServer()
            current = nil
            return
        }
        let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            current?[elementName] = value
            if elementName == "Pass", let passwordEncoding { current?["PassEncoding"] = passwordEncoding }
        }
        currentElement = ""
        currentText = ""
    }

    private func finishServer() {
        guard let values = current,
              let host = values["Host"], !host.isEmpty else {
            warnings.append("Skipped a FileZilla entry with no hostname.")
            return
        }
        let protocolNumber = Int(values["Protocol"] ?? "0") ?? 0
        guard [0, 1, 3, 4, 6].contains(protocolNumber) else {
            warnings.append("Skipped \(values["Name"] ?? host): protocol \(protocolNumber) is not supported.")
            return
        }

        var connection = FTPConnection()
        connection.name = values["Name"] ?? host
        connection.host = host
        connection.username = values["User"] ?? (protocolNumber == 1 ? "" : "anonymous")
        connection.remotePath = Self.decodeRemoteDirectory(values["RemoteDir"] ?? "")
        connection.privateKeyPath = values["Keyfile"] ?? ""
        if protocolNumber == 1 {
            connection.protocolKind = .sftp
            connection.port = Int(values["Port"] ?? "22") ?? 22
        } else {
            connection.protocolKind = .ftp
            connection.port = Int(values["Port"] ?? "21") ?? 21
            switch protocolNumber {
            case 3: connection.security = .implicitTLS
            case 6: connection.security = .none
            default: connection.security = .explicitTLS
            }
        }

        var decodedPassword: String?
        if let encoded = values["Pass"] {
            switch values["PassEncoding"]?.lowercased() {
            case "base64":
                decodedPassword = Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) }
            case nil, "": decodedPassword = encoded
            default:
                warnings.append("Imported \(connection.name) without its master-password-protected credential.")
            }
        }
        servers.append(ImportedConnection(connection: connection, password: decodedPassword))
    }

    /// FileZilla stores remote paths as type/safety flags followed by byte-length-prefixed components.
    static func decodeRemoteDirectory(_ encoded: String) -> String {
        guard !encoded.isEmpty else { return "/" }
        let bytes = Array(encoded.utf8)
        var index = 0
        func skipSpaces() { while index < bytes.count && bytes[index] == 32 { index += 1 } }
        func readToken() -> String? {
            skipSpaces()
            let start = index
            while index < bytes.count && bytes[index] != 32 { index += 1 }
            guard start < index else { return nil }
            return String(bytes: bytes[start..<index], encoding: .utf8)
        }
        _ = readToken() // server path type
        _ = readToken() // safe/unsafe flag
        var components: [String] = []
        while let lengthToken = readToken(), let length = Int(lengthToken), length >= 0 {
            skipSpaces()
            guard index + length <= bytes.count else { break }
            let component = String(bytes: bytes[index..<(index + length)], encoding: .utf8) ?? ""
            index += length
            if !component.isEmpty { components.append(component) }
        }
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }
}
