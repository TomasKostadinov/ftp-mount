import Foundation
import XCTest
@testable import FTPMountCore

@MainActor
final class ConnectionStoreTests: XCTestCase {
    func testAddUpdateSortReloadAndDeleteConnections() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("connections.json")
        let store = ConnectionStore(fileURL: file)
        var zebra = FTPConnection()
        zebra.name = "Zebra"
        var alpha = FTPConnection()
        alpha.name = "Alpha"

        try store.save(zebra, password: nil)
        try store.save(alpha, password: nil)
        XCTAssertEqual(store.connections.map(\.name), ["Alpha", "Zebra"])

        zebra.host = "updated.test"
        try store.save(zebra, password: nil)
        XCTAssertEqual(store.connections.count, 2)
        XCTAssertEqual(store.connection(id: zebra.id)?.host, "updated.test")

        let reloaded = ConnectionStore(fileURL: file)
        XCTAssertEqual(reloaded.connections.count, 2)
        try reloaded.delete(alpha)
        XCTAssertEqual(reloaded.connections.map(\.name), ["Zebra"])
    }
}
