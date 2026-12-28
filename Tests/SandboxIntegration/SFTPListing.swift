import Foundation

@main
struct SFTPListing {
    static func main() async throws {
        var connection = FTPConnection()
        connection.host = "127.0.0.1"
        connection.username = "ftpuser"
        connection.port = 2222
        connection.protocolKind = .sftp
        connection.verifyHostKey = false // The Docker fixture generates a new host key.
        connection.remotePath = "/data"
        connection.connectionTimeout = 5
        connection.transferTimeout = 10
        let client = RemoteClient(connection: connection, password: "ftppass")

        do {
            let entries = try await client.list(path: connection.normalizedRemotePath)
            guard entries.contains(where: { $0.name == "fixture.txt" }) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            _ = try await client.sftpTransportIdentifier()
            await client.close()
            print("Sandboxed SFTP password authentication and directory listing passed")
        } catch {
            await client.close()
            throw error
        }
    }
}
