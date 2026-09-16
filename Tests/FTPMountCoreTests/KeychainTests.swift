import Foundation
import XCTest
@testable import FTPMountCore

final class KeychainTests: XCTestCase {
    func testPasswordRoundTripAndDelete() throws {
        let id = UUID()
        defer { KeychainStore.deletePassword(for: id) }
        try KeychainStore.setPassword("test-\(id.uuidString)", for: id)
        XCTAssertEqual(KeychainStore.password(for: id), "test-\(id.uuidString)")
        KeychainStore.deletePassword(for: id)
        XCTAssertEqual(KeychainStore.password(for: id), "")
    }
}
