import XCTest
@testable import FTPMountCore

final class ListingParserTests: XCTestCase {
    private let client = FTPClient(connection: FTPConnection(), password: "")

    func testMLSDUnixAndIISListings() throws {
        let mlsd = client.parseMLSD("type=dir;modify=20260915114200; docs\r\ntype=file;size=42;modify=20260915114300; note.txt\r\n")
        XCTAssertEqual(mlsd.map(\.name), ["docs", "note.txt"])
        XCTAssertEqual(mlsd[1].size, 42)

        let unix = try client.parseLIST("drwxr-xr-x 2 user group 4096 Sep 15 11:42 My Folder\n-rw-r--r-- 1 user group 12 Sep 15 11:43 a.txt\n")
        XCTAssertEqual(unix.map(\.name), ["My Folder", "a.txt"])

        let iis = try client.parseLIST("09-15-26  11:42AM <DIR> Windows Folder\r\n09-15-26  11:43AM 123 file.bin\r\n")
        XCTAssertEqual(iis.map(\.name), ["Windows Folder", "file.bin"])
    }

    func testListMetadataIncludesModificationTimeForSameSizeChanges() throws {
        let unix = try client.parseLIST("-rw-r--r-- 1 user group 12 Sep 15 2025 a.txt\n-rw-r--r-- 1 user group 12 Sep 16 2025 b.txt\n")
        XCTAssertNotNil(unix[0].modified)
        XCTAssertNotEqual(unix[0].modified, unix[1].modified)
        let iis = try client.parseLIST("09-15-26  11:42AM 123 file.bin\r\n")
        XCTAssertNotNil(iis[0].modified)
    }

    func testUnsafeNamesAreIgnoredAndMalformedListingsThrow() throws {
        XCTAssertTrue(client.parseMLSD("type=file;size=1; ../escape\r\n").isEmpty)
        XCTAssertThrowsError(try client.parseLIST("this is not a directory listing"))
    }
}
