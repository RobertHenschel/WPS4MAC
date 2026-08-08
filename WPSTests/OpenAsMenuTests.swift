import XCTest
@testable import WPSKit

/// The right-click "Open" area composition (`33 §20.1`): a container's open
/// variants merge *into* its Open As submenu, while every pre-existing shape
/// (Open ▸ variants on a leaf, plain Open) is preserved byte-for-byte.
final class OpenAsMenuTests: XCTestCase {

    private let webView = ProviderObjectCommand(
        id: "tracker.issue.web", title: "Web View", isOpenVariant: true)

    func testAContainerWithoutVariantsListsViewsAndPanes() {
        let plan = OpenAsMenuModel.plan(
            opensAsContainer: true,
            paneEntries: [(id: "tracker.conversation", title: "Conversation View")],
            openVariants: [])
        XCTAssertEqual(plan, .openAs([
            .mode(.icon, title: "Icon View"),
            .mode(.details, title: "Details View"),
            .mode(.pane("tracker.conversation"), title: "Conversation View"),
        ]))
    }

    /// The `33 §20.1` merge — the case that was either/or before: an issue
    /// with panes *and* the Web View variant gets one submenu, views first,
    /// commands after a separator.
    func testAContainersOpenVariantsMergeIntoOpenAs() {
        let plan = OpenAsMenuModel.plan(
            opensAsContainer: true,
            paneEntries: [(id: "tracker.conversation", title: "Conversation View")],
            openVariants: [webView])
        XCTAssertEqual(plan, .openAs([
            .mode(.icon, title: "Icon View"),
            .mode(.details, title: "Details View"),
            .mode(.pane("tracker.conversation"), title: "Conversation View"),
            .separator,
            .command(webView),
        ]))
    }

    /// URL bookmarks and Slack permalinks: a leaf's variants keep the legacy
    /// "Open ▸" submenu — the merge must not reach non-containers.
    func testALeafWithVariantsKeepsTheLegacyOpenSubmenu() {
        let plan = OpenAsMenuModel.plan(
            opensAsContainer: false,
            paneEntries: [],
            openVariants: [webView])
        XCTAssertEqual(plan, .openVariants([webView]))
    }

    func testAPlainLeafKeepsThePlainOpen() {
        XCTAssertEqual(
            OpenAsMenuModel.plan(
                opensAsContainer: false, paneEntries: [], openVariants: []),
            .plainOpen)
    }
}
