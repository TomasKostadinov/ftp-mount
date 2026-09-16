import Foundation
import XCTest
@testable import FTPMountCore

private actor ListingFixture {
    var active = 0
    var peak = 0
    var visited: [String] = []

    func list(_ path: String) async throws -> [FTPEntry] {
        active += 1
        peak = max(peak, active)
        visited.append(path)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(40))
        if path == "/root" {
            return (0..<24).map { FTPEntry(name: "folder\($0)", kind: .directory, size: 0, modified: nil) }
        }
        return [FTPEntry(name: "file.txt", kind: .file, size: 42, modified: nil)]
    }

    func stats() -> (Int, Int, Int) { (active, peak, visited.count) }
}

final class IndexingTests: XCTestCase {
    func testBoundedParallelIndexMatchesSerialAndIsFaster() async throws {
        let serial = ListingFixture()
        let serialStart = Date()
        let expected = try await RemoteTreeIndexer.scan(root: "/root", concurrency: 1, list: { try await serial.list($0) })
        let serialTime = Date().timeIntervalSince(serialStart)
        let parallel = ListingFixture()
        let parallelStart = Date()
        let actual = try await RemoteTreeIndexer.scan(root: "/root", concurrency: 6, list: { try await parallel.list($0) })
        let parallelTime = Date().timeIntervalSince(parallelStart)
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(actual.count, 48)
        let (_, peak, count) = await parallel.stats()
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, 6)
        XCTAssertEqual(count, 25)
        XCTAssertLessThan(parallelTime, serialTime * 0.65)
        print("INDEX BENCHMARK (40ms/list, 25 directories): serial=\(serialTime)s parallel=\(parallelTime)s speedup=\(serialTime / parallelTime)x")
    }

    func testCancellationDrainsAllWorkers() async throws {
        let fixture = ListingFixture()
        let task = Task {
            try await RemoteTreeIndexer.scan(root: "/root", concurrency: 4, list: { try await fixture.list($0) })
        }
        try await Task.sleep(for: .milliseconds(70))
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        let (active, peak, count) = await fixture.stats()
        XCTAssertEqual(active, 0)
        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertLessThan(count, 25)
    }

    func testUnsafeNamesFailAndLinksAreNotTraversed() async throws {
        do {
            _ = try await RemoteTreeIndexer.scan(root: "/", list: { _ in
                [FTPEntry(name: "../escape", kind: .directory, size: 0, modified: nil)]
            })
            XCTFail("Unsafe listing must fail the scan")
        } catch FTPClientError.unsafePath {}
        let result = try await RemoteTreeIndexer.scan(root: "/", list: { path in
            XCTAssertEqual(path, "/")
            return [FTPEntry(name: "link", kind: .link, size: 0, modified: nil),
                    FTPEntry(name: ".Spotlight-V100", kind: .directory, size: 0, modified: nil)]
        })
        XCTAssertEqual(Set(result.keys), ["link"])
    }

    func testEmptyDirectoryAndDeepTree() async throws {
        let empty = try await RemoteTreeIndexer.scan(root: "/", list: { _ in [] })
        XCTAssertTrue(empty.isEmpty)
        let tree = try await RemoteTreeIndexer.scan(root: "/", list: { path in
            path.split(separator: "/").count < 40
                ? [FTPEntry(name: "nested", kind: .directory, size: 0, modified: nil)] : []
        })
        XCTAssertEqual(tree.count, 40)
    }
}
