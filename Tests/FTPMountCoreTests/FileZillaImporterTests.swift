import Foundation
import XCTest
@testable import FTPMountCore

final class FileZillaImporterTests: XCTestCase {
    func testImportsFTPFTPSAndSFTPFields() throws {
        let xml = """
        <FileZilla3><Servers>
          <Server><Host>ftp.test</Host><Port>21</Port><Protocol>4</Protocol><User>alice</User><Pass encoding="base64">c2VjcmV0</Pass><RemoteDir>1 0 4 home 5 alice</RemoteDir><Name>FTP</Name></Server>
          <Server><Host>sftp.test</Host><Port>2222</Port><Protocol>1</Protocol><User>bob</User><Keyfile>/keys/id</Keyfile><Name>SFTP</Name></Server>
          <Server><Host>implicit.test</Host><Port>990</Port><Protocol>3</Protocol><Name>Implicit</Name></Server>
        </Servers></FileZilla3>
        """
        let result = try FileZillaImporter.parse(data: Data(xml.utf8))
        XCTAssertEqual(result.servers.count, 3)
        XCTAssertEqual(result.servers[0].password, "secret")
        XCTAssertEqual(result.servers[0].connection.normalizedRemotePath, "/home/alice")
        XCTAssertEqual(result.servers[1].connection.remoteProtocol, .sftp)
        XCTAssertEqual(result.servers[1].connection.keyPath, "/keys/id")
        XCTAssertEqual(result.servers[2].connection.security, .implicitTLS)
    }

    func testWarnsForUnsupportedAndProtectedEntries() throws {
        let xml = """
        <FileZilla3><Servers>
          <Server><Host>skip.test</Host><Protocol>2</Protocol><Name>HTTP</Name></Server>
          <Server><Host>keep.test</Host><Protocol>1</Protocol><Pass encoding="crypt">cipher</Pass><Name>Protected</Name></Server>
        </Servers></FileZilla3>
        """
        let result = try FileZillaImporter.parse(data: Data(xml.utf8))
        XCTAssertEqual(result.servers.count, 1)
        XCTAssertNil(result.servers[0].password)
        XCTAssertEqual(result.warnings.count, 2)
    }
}
