import Foundation
import XCTest
@testable import FTPMountCore

@MainActor
private final class TestDomainManager: ProviderDomainManaging {
    var connects = 0
    var disconnects = 0
    var failDisconnect = false
    var preservedFiles: URL?
    var restored: [(UUID, MountState)] = []
    var delayed = false
    let url = URL(fileURLWithPath: "/tmp/provider-test")
    func connect(_ connection: FTPConnection) async throws -> URL {
        connects += 1
        if delayed { try await Task.sleep(for: .seconds(10)) }
        return url
    }
    func eject(_ connection: FTPConnection) async throws -> URL? {
        disconnects += 1
        if failDisconnect { throw ProviderError.conflict }
        return preservedFiles
    }
    func remove(_ connection: FTPConnection) async throws {}
    func existing() async throws -> [(UUID, MountState)] { restored }
}

@MainActor
final class ProviderLifecycleTests: XCTestCase {
    func testResettingTheMountCacheKeepsConnectionSettingsAndHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = directory.appendingPathComponent("metadata.json")
        let settings = directory.appendingPathComponent("connection.json")
        let history = directory.appendingPathComponent("Transfers", isDirectory: true)
        try Data("index".utf8).write(to: index)
        try Data("settings".utf8).write(to: settings)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)

        try ProviderShared.clearMountCache(in: directory)
        try ProviderShared.clearMountCache(in: directory)

        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        XCTAssertEqual(try Data(contentsOf: settings), Data("settings".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: history.path))
    }

    func testEjectRemovesPreviouslyDisconnectedFinderLocationAndReportsPreservedCopies() async throws {
        let manager = TestDomainManager()
        let controller = MountController(manager: manager, openInFinder: false, prepare: { _ in })
        let connection = FTPConnection()
        let preserved = URL(fileURLWithPath: "/tmp/preserved-files")
        manager.restored = [(connection.id, .disconnectedLocation)]
        manager.preservedFiles = preserved

        await controller.restore([connection])
        XCTAssertEqual(controller.state(for: connection).toolbarControls(canCancelMount: false), .disconnectedLocation)
        let result = try await controller.unmount(connection)

        XCTAssertEqual(result, preserved)
        XCTAssertEqual(controller.state(for: connection), .unmounted)
        XCTAssertTrue(controller.recentActivity[connection.id]?.contains(preserved.path) == true)
    }

    func testUnavailableAppGroupReportsSigningRequirement() throws {
        let container = URL(fileURLWithPath: "/unavailable-app-group", isDirectory: true)

        XCTAssertThrowsError(try ProviderShared.root(containerURL: container, createDirectory: { _ in
            throw CocoaError(.fileWriteNoPermission)
        })) { error in
            XCTAssertTrue(error.localizedDescription.contains("development-signed"))
            XCTAssertTrue(error.localizedDescription.contains("App Group"))
        }
    }

    func testConnectUsesProviderAndQuitLeavesLocationConnected() async throws {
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
        do {
            _ = try await controller.unmount(connection)
            XCTFail("Expected eject failure")
        } catch ProviderError.conflict {}
        XCTAssertTrue(controller.state(for: connection).isMounted, "An eject failure must preserve the connected state")
        manager.failDisconnect = false
        _ = try await controller.unmount(connection)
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
