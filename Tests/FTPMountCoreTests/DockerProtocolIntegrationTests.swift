import Foundation
import XCTest
@testable import FTPMountCore

final class DockerProtocolIntegrationTests: XCTestCase {
    private let password = "ftppass"

    func testFTPListingLogsControlRepliesAndReceivedDirectoryEntries() async throws {
        try requireDockerTests()
        let connection = ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .none)
        let client = RemoteClient(connection: connection, password: password)
        _ = try await client.list(path: connection.normalizedRemotePath)

        let records = FTPCommandLogStore.shared.records(for: connection.id)
        XCTAssertTrue(records.contains {
            ["MLSD", "LIST"].contains($0.verb) && $0.replyCode == "226"
                && $0.receivedData?.contains("fixture.txt") == true && $0.outcome == .succeeded
        })
    }

    func testSFTPLogsSuccessfulAndFailedListingsWithTheirOutput() async throws {
        try requireDockerTests()
        var connection = baseConnection()
        connection.protocolKind = .sftp
        connection.port = envPort("SFTP_TEST_PORT", fallback: 2222)
        connection.verifyHostKey = false
        let client = RemoteClient(connection: connection, password: password)

        _ = try await client.list(path: "/data")
        do {
            _ = try await client.list(path: "/data/missing-command-log-folder")
            XCTFail("Expected missing folder")
        } catch {}
        await client.close()

        let records = FTPCommandLogStore.shared.records(for: connection.id, verb: "LS")
        XCTAssertEqual(records.map(\.command), ["ls -la \"/data/missing-command-log-folder\"", "ls -la \"/data\""])
        XCTAssertTrue(records.first?.response.localizedCaseInsensitiveContains("missing-command-log-folder") == true)
        XCTAssertTrue(records.last?.response.contains("fixture.txt") == true)
        XCTAssertEqual(records.map(\.outcome), [.failed, .succeeded])
    }

    func testSFTPBatchFailureDoesNotReplaceAnyExistingDestinations() async throws {
        try requireDockerTests()
        var connection = baseConnection()
        connection.protocolKind = .sftp
        connection.port = envPort("SFTP_TEST_PORT", fallback: 2222)
        connection.verifyHostKey = false
        let client = RemoteClient(connection: connection, password: password)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let first = scratch.appendingPathComponent("first.txt")
        let second = scratch.appendingPathComponent("second.txt")
        try Data("original".utf8).write(to: first)
        try Data("original".utf8).write(to: second)
        do {
            try await client.downloadBatch([
                RemoteDownload(remotePath: "/data/fixture.txt", localURL: first),
                RemoteDownload(remotePath: "/data/missing-\(UUID().uuidString)", localURL: second)
            ])
            XCTFail("Expected batch failure")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: first), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).count, 2)
        let commands = FTPCommandLogStore.shared.records(for: connection.id, verb: "GET")
        XCTAssertEqual(commands.map(\.outcome), [.failed, .succeeded])
        XCTAssertTrue(commands.first?.response.contains("/data/missing-") == true)
        await client.close()
    }

    func testSFTPReusesTransportAndClosesItExplicitly() async throws {
        try requireDockerTests()
        var connection = baseConnection()
        connection.protocolKind = .sftp
        connection.port = envPort("SFTP_TEST_PORT", fallback: 2222)
        connection.remotePath = "/data"
        connection.verifyHostKey = false
        let client = RemoteClient(connection: connection, password: password)
        try await client.test()
        let first = try await client.sftpTransportIdentifier()
        try await BoundedWork.forEach(Array(0..<24), concurrency: 6) { _ in
            _ = try await client.list(path: "/data")
        }
        let second = try await client.sftpTransportIdentifier()
        XCTAssertEqual(first, second, "Listings must reuse the same authenticated SSH transport")
        await client.close()
        do { _ = try await client.sftpTransportIdentifier(); XCTFail("Transport should be closed") }
        catch {}
    }

    func testPlainFTPFullOperationMatrix() async throws {
        try requireDockerTests()
        try await exerciseOperations(connection: ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .none))
    }

    func testExplicitFTPSFullOperationMatrix() async throws {
        try requireDockerTests()
        try await exerciseOperations(connection: ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121),
                                                                security: .explicitTLS))
    }

    func testImplicitFTPSFullOperationMatrix() async throws {
        try requireDockerTests()
        try await exerciseOperations(connection: ftpConnection(port: envPort("FTPS_TEST_PORT", fallback: 2990),
                                                                security: .implicitTLS))
    }

    func testSFTPFullOperationMatrix() async throws {
        try requireDockerTests()
        var connection = baseConnection()
        connection.protocolKind = .sftp
        connection.port = envPort("SFTP_TEST_PORT", fallback: 2222)
        connection.remotePath = "/data"
        connection.verifyHostKey = false
        try await exerciseOperations(connection: connection)
    }

    func testSFTPPrivateKeyAuthentication() async throws {
        try requireDockerTests()
        let keyPath = try XCTUnwrap(ProcessInfo.processInfo.environment["SFTP_TEST_KEY_PATH"],
                                    "scripts/test-integration.sh must provide the container's test key")
        var connection = baseConnection()
        connection.protocolKind = .sftp
        connection.port = envPort("SFTP_TEST_PORT", fallback: 2222)
        connection.remotePath = "/data"
        connection.privateKeyPath = keyPath
        connection.verifyHostKey = false
        try await RemoteClient(connection: connection, password: "").test()
    }

    func testReadOnlySyncNeverUploadsLocalChanges() async throws {
        try requireDockerTests()
        var connection = ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .none)
        connection.readOnly = true
        connection.remotePath = "/"
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = FTPSyncEngine(connection: connection, password: password, rootURL: cache)
        try await engine.initialPull { _ in }
        let fileName = "read-only-\(UUID().uuidString).txt"
        try Data("must remain local".utf8).write(to: cache.appendingPathComponent(fileName))
        try await engine.pushLocalChanges { _ in }
        let listing = try await RemoteClient(connection: connection, password: password).list(path: "/")
        XCTAssertFalse(listing.contains { $0.name == fileName })
        try? FileManager.default.removeItem(at: cache)
    }

    func testTLSVerificationRejectsDevelopmentCertificateHelpfully() async throws {
        try requireDockerTests()
        var connection = ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .explicitTLS)
        connection.verifyTLS = true
        do {
            try await RemoteClient(connection: connection, password: password).test()
            XCTFail("Expected the self-signed certificate to fail verification")
        } catch {
            XCTAssertTrue(ConnectionDiagnostics.message(for: error, connection: connection).contains("certificate verification failed"))
            XCTAssertFalse(ConnectionDiagnostics.shouldRetry(error))
        }
    }

    func testSyncEnginePullPushMoveDeleteAndEvents() async throws {
        try requireDockerTests()
        let adminConnection = ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .none)
        let admin = RemoteClient(connection: adminConnection, password: password)
        let folder = "/sync-\(UUID().uuidString)"
        try await admin.createDirectory(path: folder)
        let fixture = temporaryFile(contents: "from server\n")
        try await admin.upload(localURL: fixture, remotePath: folder + "/fixture.txt")

        var connection = adminConnection
        connection.remotePath = folder
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manifest = cache.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".json")
        let sink = DockerEventSink()
        let engine = FTPSyncEngine(connection: connection, password: password, rootURL: cache,
                                   manifestURL: manifest) { await sink.record($0) }
        try await engine.initialPull { _ in }
        XCTAssertEqual(try String(contentsOf: cache.appendingPathComponent("fixture.txt"), encoding: .utf8), "from server\n")

        let created = cache.appendingPathComponent("created.txt")
        try Data("from disk\n".utf8).write(to: created)
        try await engine.pushLocalChanges { _ in }
        let renamed = cache.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: created, to: renamed)
        try await engine.pushLocalChanges { _ in }
        try FileManager.default.removeItem(at: renamed)
        try await engine.pushLocalChanges { _ in }

        let records = await sink.values()
        XCTAssertTrue(records.contains { $0.operation == .upload && $0.status == .successful })
        XCTAssertTrue(records.contains { $0.operation == .move && $0.status == .successful })
        XCTAssertTrue(records.contains { $0.operation == .delete && $0.status == .successful })

        let remoteChange = temporaryFile(contents: "changed elsewhere\n")
        try await admin.upload(localURL: remoteChange, remotePath: folder + "/remote.txt")
        try await engine.reconcile { _ in }
        XCTAssertEqual(try String(contentsOf: cache.appendingPathComponent("remote.txt"), encoding: .utf8),
                       "changed elsewhere\n")

        try await admin.removeFile(path: folder + "/fixture.txt")
        try await admin.removeFile(path: folder + "/remote.txt")
        try await admin.removeDirectory(path: folder)
        try? FileManager.default.removeItem(at: remoteChange)
        try? FileManager.default.removeItem(at: cache)
        try? FileManager.default.removeItem(at: manifest)
    }

    func testBadCredentialsProduceHelpfulNonRetryableError() async throws {
        try requireDockerTests()
        let connection = ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .none)
        do {
            try await RemoteClient(connection: connection, password: "wrong").test()
            XCTFail("Expected authentication failure")
        } catch {
            XCTAssertTrue(ConnectionDiagnostics.message(for: error, connection: connection).contains("Authentication failed"))
            XCTAssertFalse(ConnectionDiagnostics.shouldRetry(error))
        }
    }

    func testOnDemandProviderAcrossProtocols() async throws {
        try requireDockerTests()
        var sftp = baseConnection()
        sftp.protocolKind = .sftp
        sftp.port = envPort("SFTP_TEST_PORT", fallback: 2222)
        sftp.remotePath = "/data"
        sftp.verifyHostKey = false
        let connections = [
            ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .none),
            ftpConnection(port: envPort("FTP_TEST_PORT", fallback: 2121), security: .explicitTLS),
            ftpConnection(port: envPort("FTPS_TEST_PORT", fallback: 2990), security: .implicitTLS), sftp
        ]
        for connection in connections {
            let client = RemoteClient(connection: connection, password: password)
            let backend = try ProviderBackend(connection: connection, remote: client)
            let folderName = "provider-" + UUID().uuidString
            let base = connection.normalizedRemotePath == "/" ? "" : connection.normalizedRemotePath
            let source = temporaryFile(contents: "on demand contents")
            let download = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: download) }
            do {
                let folder = try await backend.create(parentID: ProviderItem.rootID, name: folderName, directory: true, contents: nil, requestID: UUID().uuidString)
                let created = try await backend.create(parentID: folder.id, name: "file.txt", directory: false, contents: source, requestID: UUID().uuidString)
                let listed = try await backend.children(of: folder.id, refresh: true)
                XCTAssertEqual(listed.first?.id, created.id)
                XCTAssertEqual(listed.first?.contentVersion, created.contentVersion, "Created version must match server metadata")
                _ = try await backend.fetch(created.id, version: created.contentVersion, to: download)
                XCTAssertEqual(try Data(contentsOf: download), try Data(contentsOf: source))
                try Data("edited contents".utf8).write(to: source)
                let edited = try await backend.modify(created.id, baseVersion: created.contentVersion, parentID: nil, name: "renamed.txt", contents: source)
                XCTAssertEqual(edited.id, created.id)
                let fresh = try await backend.children(of: folder.id, refresh: true)
                XCTAssertEqual(fresh.first?.contentVersion, edited.contentVersion, "Uploaded version must match server metadata")
                try await backend.delete(edited.id, baseVersion: edited.contentVersion, recursive: false)
                try await backend.delete(folder.id, baseVersion: folder.contentVersion, recursive: true)
                await client.close()
            } catch {
                try? await client.removeFile(path: base + "/" + folderName + "/file.txt")
                try? await client.removeFile(path: base + "/" + folderName + "/renamed.txt")
                try? await client.removeDirectory(path: base + "/" + folderName)
                await client.close()
                throw error
            }
        }
    }

    private func exerciseOperations(connection: FTPConnection) async throws {
        let client = RemoteClient(connection: connection, password: password)
        try await client.test()
        let base = connection.normalizedRemotePath == "/" ? "" : connection.normalizedRemotePath
        let folder = base + "/operations-\(UUID().uuidString)"
        let source = temporaryFile(contents: "upload contents\n")
        let download = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try await client.createDirectory(path: folder)
        try await client.upload(localURL: source, remotePath: folder + "/uploaded.txt")
        let uploadedListing = try await client.list(path: folder)
        XCTAssertTrue(uploadedListing.contains { $0.name == "uploaded.txt" })
        try await client.download(remotePath: folder + "/uploaded.txt", to: download)
        XCTAssertEqual(try String(contentsOf: download, encoding: .utf8), "upload contents\n")
        try await client.rename(from: folder + "/uploaded.txt", to: folder + "/renamed.txt")
        let renamedListing = try await client.list(path: folder)
        XCTAssertTrue(renamedListing.contains { $0.name == "renamed.txt" })
        try await client.removeFile(path: folder + "/renamed.txt")
        try await client.removeDirectory(path: folder)
        if connection.protocolKind == .ftp {
            let records = FTPCommandLogStore.shared.records(for: connection.id)
            for verb in ["USER", "PASS", "MKD", "STOR", "RETR", "RNFR", "RNTO", "DELE", "RMD"] {
                XCTAssertTrue(records.contains { $0.command.hasPrefix(verb + " ") && !$0.response.isEmpty },
                              "Expected logged command and reply for \(verb)")
            }
            XCTAssertFalse(records.contains { $0.command.contains(password) || $0.response.contains(password) })
            XCTAssertTrue(records.contains { $0.command == "PASS [REDACTED]" })
        }
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: download)
    }

    private func ftpConnection(port: Int, security: FTPSecurity) -> FTPConnection {
        var connection = baseConnection()
        connection.protocolKind = .ftp
        connection.port = port
        connection.security = security
        connection.verifyTLS = false
        return connection
    }

    private func baseConnection() -> FTPConnection {
        var connection = FTPConnection()
        connection.host = ProcessInfo.processInfo.environment["FTP_TEST_HOST"] ?? "127.0.0.1"
        connection.username = "ftpuser"
        connection.remotePath = "/"
        connection.connectionTimeout = 5
        connection.transferTimeout = 30
        return connection
    }

    private func envPort(_ name: String, fallback: Int) -> Int {
        Int(ProcessInfo.processInfo.environment[name] ?? "") ?? fallback
    }

    private func requireDockerTests() throws {
        guard ProcessInfo.processInfo.environment["RUN_DOCKER_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_DOCKER_TESTS=1 or run scripts/test-integration.sh")
        }
    }

    private func temporaryFile(contents: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! Data(contents.utf8).write(to: url)
        return url
    }
}

private actor DockerEventSink {
    private var records: [UUID: TransferRecord] = [:]
    func record(_ value: TransferRecord) { records[value.id] = value }
    func values() -> [TransferRecord] { Array(records.values) }
}
