import XCTest
@testable import FTPMountCore

final class WindowLayoutTests: XCTestCase {
    func testServerToolbarUsesASectionMenuWhenTheDetailPaneIsNarrow() {
        XCTAssertTrue(ServerToolbarLayout.usesSectionMenu(in: 400))
        XCTAssertFalse(ServerToolbarLayout.usesSectionMenu(in: 700))
    }

    func testServerToolbarOffersActionsForTheCurrentConnectionState() {
        let mounted = MountState.mounted(URL(fileURLWithPath: "/Studio Archive"))
        let connecting = MountState.syncing("Connecting…")
        XCTAssertEqual(mounted.toolbarControls(canCancelMount: false), .connected)
        XCTAssertEqual(MountState.unmounted.toolbarControls(canCancelMount: false), .disconnected)
        XCTAssertEqual(MountState.failed("Timed out").toolbarControls(canCancelMount: false), .disconnected)
        XCTAssertEqual(connecting.toolbarControls(canCancelMount: true), .cancellable)
        XCTAssertEqual(MountState.syncing("Disconnecting…").toolbarControls(canCancelMount: false), .busy)
    }

    func testCommandLogStacksAtCompactWidthsAndKeepsBothPanesSideBySideAtWideWidths() {
        XCTAssertFalse(CommandLogLayout.showsSideBySide(in: 370))
        XCTAssertFalse(CommandLogLayout.showsSideBySide(in: 520))
        XCTAssertTrue(CommandLogLayout.showsSideBySide(in: 700))
    }
}
