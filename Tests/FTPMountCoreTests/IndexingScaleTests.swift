import Foundation
import XCTest
@testable import FTPMountCore

final class IndexingScaleTests: XCTestCase {
    func testOneHundredThousandFilesInOneFolder() async throws {
        let entries = (0..<100_000).map { FTPEntry(name: "file\($0).bin", kind: .file, size: UInt64($0), modified: nil) }
        let tree = try await RemoteTreeIndexer.scan(root: "/", list: { _ in entries })
        XCTAssertEqual(tree.count, 100_000)
        XCTAssertEqual(tree["file99999.bin"]?.size, 99_999)
    }

    func testTenThousandSubfoldersWithFiles() async throws {
        let tree = try await RemoteTreeIndexer.scan(root: "/", list: { path in
            if path == "/" {
                return (0..<10_000).map { FTPEntry(name: "folder\($0)", kind: .directory, size: 0, modified: nil) }
            }
            return (0..<10).map { FTPEntry(name: "item\($0)", kind: .file, size: 1, modified: nil) }
        })
        XCTAssertEqual(tree.count, 110_000)
        XCTAssertNotNil(tree["folder9999/item9"])
    }

    func testFiveHundredTwelveLevelsDoNotRecurseOnTheStack() async throws {
        let tree = try await RemoteTreeIndexer.scan(root: "/", list: { path in
            path.split(separator: "/").count < 512
                ? [FTPEntry(name: "d", kind: .directory, size: 0, modified: nil)] : []
        })
        XCTAssertEqual(tree.count, 512)
    }

    func testHugeFileSizesUse64BitMetadata() async throws {
        let size = UInt64(8) * 1024 * 1024 * 1024 * 1024
        let client = FTPClient(connection: FTPConnection(), password: "")
        let entries = client.parseMLSD("type=file;size=\(size);modify=20260915120000; huge.bin\n")
        XCTAssertEqual(entries.first?.size, size)
        let tree = try await RemoteTreeIndexer.scan(root: "/", list: { _ in entries })
        XCTAssertEqual(tree["huge.bin"]?.size, size)
    }

    func testTwentyThousandMLSDEntriesRetainDatesAndSizes() {
        let listing = (0..<20_000).map { "type=file;size=\($0);modify=20260915120000; file\($0)\n" }.joined()
        let start = Date()
        let entries = FTPClient(connection: FTPConnection(), password: "").parseMLSD(listing)
        print("MLSD BENCHMARK: 20000 entries in \(Date().timeIntervalSince(start))s")
        XCTAssertEqual(entries.count, 20_000)
        XCTAssertEqual(entries.last?.size, 19_999)
        XCTAssertNotNil(entries.last?.modified)
    }

    func testWideTreeFailureIsNotReturnedAsACompleteSnapshot() async throws {
        do {
            _ = try await RemoteTreeIndexer.scan(root: "/", list: { path in
                if path == "/" {
                    return (0..<1000).map { FTPEntry(name: "folder\($0)", kind: .directory, size: 0, modified: nil) }
                }
                if path == "/folder990" { throw FTPClientError.malformedListing("incomplete") }
                try await Task.sleep(for: .milliseconds(2))
                return []
            })
            XCTFail("A partial index must never be used for remote deletion reconciliation")
        } catch FTPClientError.malformedListing {}
    }
}
