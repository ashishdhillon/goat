import XCTest
@testable import GoatMobileiOSCore

@MainActor
final class S13aRemoteBrowserSurfaceTests: XCTestCase {
    func testDesktopUnavailableCopy() {
        XCTAssertEqual(RemoteBrowserUnavailableReason.tabClosed.message, "The window is closed.")
        XCTAssertEqual(RemoteBrowserUnavailableReason.waitingForTab.message, "Waiting for the agent's window...")
        XCTAssertEqual(RemoteBrowserUnavailableReason.hostUnsupported.message, "Live view is not supported on this host.")
        XCTAssertEqual(RemoteBrowserUnavailableReason.liveAccessOff.message, "This machine does not share its desktop with other devices.")
        XCTAssertEqual(RemoteBrowserUnavailableReason.liveAccessViewOnly.message, "View only. This machine lets other devices watch its desktop but not control it.")
    }
}
