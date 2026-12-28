import XCTest
@testable import FTPMountCore

final class WindowLayoutTests: XCTestCase {
    func testCommandLogStacksAtCompactWidthsAndKeepsBothPanesSideBySideAtWideWidths() {
        XCTAssertFalse(CommandLogLayout.showsSideBySide(in: 370))
        XCTAssertFalse(CommandLogLayout.showsSideBySide(in: 520))
        XCTAssertTrue(CommandLogLayout.showsSideBySide(in: 700))
    }
}
