import Foundation
import XCTest
@testable import FTPMountCore

@MainActor
private final class TestDomainManager: ProviderDomainManaging {
    var connects = 0
    var disconnects = 0
    var failDisconnect = false
    var delayed = false
    let url = URL(fileURLWithPath: "/tmp/provider-test")
    func connect(_ connection: FTPConnection) async throws -> URL {
        connects += 1
        if delayed { try await Task.sleep(for: .seconds(10)) }
        return url
    }
    func disconnect(_ connection: FTPConnection) async throws {
        disconnects += 1
        if failDisconnect { throw ProviderError.conflict }
    }
    func remove(_ connection: FTPConnection) async throws {}
    func existing() async throws -> [(UUID, URL)] { [] }
}

@MainActor
final class ProviderLifecycleTests: XCTestCase {
    func testUnavailableAppGroupReportsSigningRequirement() throws {
        let container = URL(fileURLWithPath: "/unavailable-app-group", isDirectory: true)

        XCTAssertThrowsError(try ProviderShared.root(containerURL: container, createDirectory: { _ in
            throw CocoaError(.fileWriteNoPermission)
        })) { error in
            XCTAssertTrue(error.localizedDescription.contains("development-signed"))
            XCTAssertTrue(error.localizedDescription.contains("App Group"))
        }
    }

    func testConnectUsesProviderAndQuitLeavesLocationConnected() async {
        let manager = TestDomainManager()
        let controller = MountController(manager: manager, openInFinder: false, prepare: { _ in })
        let connection = FTPConnection()
        await controller.mount(connection)
        XCTAssertEqual(controller.state(for: connection), .mounted(manager.url))
        await controller.mount(connection)
        XCTAssertEqual(manager.connects, 1)
        await controller.unmountAll()
        XCTAssertEqual(manager.disconnects, 0, "Quitting must let the system continue syncing")
        manager.failDisconnect = true
        await controller.unmount(connection)
        XCTAssertTrue(controller.state(for: connection).isMounted, "An upload failure must preserve the connected state")
        manager.failDisconnect = false
        await controller.unmount(connection)
        XCTAssertEqual(controller.state(for: connection), .unmounted)
    }

    func testCancelConnectResetsStateWithoutStartingFullTreePull() async throws {
        let manager = TestDomainManager()
        manager.delayed = true
        let controller = MountController(manager: manager, openInFinder: false, prepare: { _ in })
        let connection = FTPConnection()
        let task = Task { await controller.mount(connection) }
        while manager.connects == 0 { await Task.yield() }
        controller.cancelMount(connection)
        await task.value
        XCTAssertEqual(controller.state(for: connection), .unmounted)
        XCTAssertFalse(controller.hasActiveMounts)
    }
}
