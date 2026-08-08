import Foundation
import XCTest
@testable import WPSKit

/// The open-request rule behind concurrent container views: one window per
/// (container, displayed view). `WorkspaceController` lives in the app target
/// and is not compiled into this bundle, so the rule it applies lives in
/// `ContainerWindowRouting` and is exercised directly here.
final class ContainerWindowRoutingTests: XCTestCase {
    private let timeline = ContainerViewMode.pane("shell.timeline")

    // MARK: - Plain open (no "Open As" override)

    func testPlainOpenWithNoWindowsCreatesWithoutCascade() {
        XCTAssertEqual(
            ContainerWindowRouting.action(existingModes: [], requested: nil),
            .create(cascade: false))
    }

    func testPlainOpenRaisesTheFirstExistingWindowWhateverItsView() {
        XCTAssertEqual(
            ContainerWindowRouting.action(existingModes: [.icon], requested: nil),
            .raise(0))
        // Several views open: a plain open raises the original window, it
        // does not spawn a third.
        XCTAssertEqual(
            ContainerWindowRouting.action(
                existingModes: [timeline, .details], requested: nil),
            .raise(0))
    }

    // MARK: - "Open As" with windows already open

    func testOpenAsRaisesTheWindowAlreadyShowingThatView() {
        XCTAssertEqual(
            ContainerWindowRouting.action(
                existingModes: [.icon, timeline], requested: timeline),
            .raise(1))
        XCTAssertEqual(
            ContainerWindowRouting.action(
                existingModes: [.icon, timeline], requested: .icon),
            .raise(0))
    }

    func testOpenAsForAViewNoWindowShowsOpensAnAdditionalCascadedWindow() {
        // The reported gesture: an icon-view tag window is open and the owner
        // asks for the Timeline — both must end up on screen.
        XCTAssertEqual(
            ContainerWindowRouting.action(existingModes: [.icon], requested: timeline),
            .create(cascade: true))
        XCTAssertEqual(
            ContainerWindowRouting.action(existingModes: [timeline], requested: .details),
            .create(cascade: true))
    }

    func testOpenAsWithNoWindowsSeedsAFreshUncascadedWindow() {
        XCTAssertEqual(
            ContainerWindowRouting.action(existingModes: [], requested: timeline),
            .create(cascade: false))
    }

    func testPaneModesMatchByPaneIDNotByBeingPanes() {
        // A Mail View window must not satisfy an Open As ▸ Timeline request.
        XCTAssertEqual(
            ContainerWindowRouting.action(
                existingModes: [ContainerViewMode.pane("imap.mail")], requested: timeline),
            .create(cascade: true))
    }

    func testDuplicateViewsRaiseTheEarliestMatch() {
        // Two windows switched to the same view via the in-window View menu
        // stay legal; an open request raises the first of them.
        XCTAssertEqual(
            ContainerWindowRouting.action(
                existingModes: [.details, .details], requested: .details),
            .raise(0))
    }
}
