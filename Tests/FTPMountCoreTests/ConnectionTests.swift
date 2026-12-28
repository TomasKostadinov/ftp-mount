import Foundation
import XCTest
@testable import FTPMountCore

final class ConnectionTests: XCTestCase {
    func testProtocolDefaultsAndNormalization() throws {
        var connection = FTPConnection()
        connection.remotePath = " projects/demo/// "
        connection.connectionTimeout = 1
        connection.transferTimeout = 2

        XCTAssertEqual(connection.remoteProtocol, .ftp)
        XCTAssertEqual(connection.normalizedRemotePath, "/projects/demo")
        XCTAssertEqual(connection.effectiveConnectionTimeout, 3)
        XCTAssertEqual(connection.effectiveTransferTimeout, 3)
    }

    func testStatusDetailDoesNotRepeatPrimaryLabel() {
        let message = "Indexing: 210 folders scanned · 2184 items · 45 folders remaining"
        let state = MountState.syncing(message)
        XCTAssertEqual(state.label, message)
        XCTAssertNil(state.secondaryDetail(activity: message))
        XCTAssertNil(MountState.mounted(URL(fileURLWithPath: "/Volumes/Test")).secondaryDetail(activity: "Connected"))
        XCTAssertEqual(MountState.mounted(URL(fileURLWithPath: "/Volumes/Test")).secondaryDetail(activity: "Up to date"), "Up to date")
        XCTAssertEqual(MountState.mounted(URL(fileURLWithPath: "/Volumes/Test")).secondaryDetail(activity: nil), "/Volumes/Test")
        XCTAssertEqual(MountState.unmounted.label, "Disconnected")
        XCTAssertEqual(MountState.mounted(URL(fileURLWithPath: "/tmp/Test")).label, "Connected")
        XCTAssertEqual(MountState.unmounted.secondaryDetail(activity: nil), "Ready to connect as a Finder location.")
        XCTAssertEqual(MountState.failed("Error").secondaryDetail(activity: nil), "The last operation did not complete.")
    }

    func testSafeVolumeName() {
        var connection = FTPConnection()
        connection.name = " Design/Assets:2026 "
        XCTAssertEqual(connection.safeVolumeName, "Design-Assets-2026")
    }

    func testOlderConnectionJSONRemainsCompatible() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000001","name":"Old FTP","host":"example.test","port":21,"username":"a","remotePath":"/","security":"none","verifyTLS":true,"readOnly":false,"mountAtLogin":false,"refreshInterval":60}"#
        let decoded = try JSONDecoder().decode(FTPConnection.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.remoteProtocol, .ftp)
        XCTAssertEqual(decoded.effectiveConnectionTimeout, 15)
        XCTAssertTrue(decoded.shouldVerifyHostKey)
    }
}
