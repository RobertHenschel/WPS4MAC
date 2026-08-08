import AppKit
import XCTest
import WPSKit

/// The cascade's testable halves (`WarpCenter/00-Basics.md §13.6`): where a
/// submenu lands, whether a row expands at all, and that an expandable row really
/// does carry the closure that reads it.
///
/// The panel stack itself is not here — AppKit windows and event monitors are the
/// part `VERIFY.md` covers. What is here is the arithmetic (the right-edge flip
/// and the on-screen clamps, which are invisible until someone has a small screen
/// or a desktop object near the top of it) and the plumbing.
final class WarpCenterCascadeTests: XCTestCase {
    /// A comfortable screen, origin at zero, so every expectation below is
    /// readable arithmetic rather than a coordinate puzzle.
    private let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
    private let content = NSSize(width: 200, height: 100)
    /// `content` plus the 1 pt border on each side.
    private let framed = NSSize(width: 202, height: 102)

    // MARK: - Submenu geometry

    func testSubmenuButtsAgainstTheParentSharingItsBorder() {
        let parent = NSRect(x: 0, y: 0, width: 100, height: 300)
        let frame = WarpCenterSubmenuGeometry.frame(
            content: content, rowTop: 250, parent: parent, screen: screen)
        // One point of overlap: the two panels share a border rather than drawing
        // two adjacent ones.
        XCTAssertEqual(frame.minX, parent.maxX - 1)
        XCTAssertEqual(frame.size, framed)
    }

    /// The row's **top** and the submenu's top line up — the rule every cascading
    /// menu follows, and the reason the geometry needs `rowTop` at all.
    func testSubmenuTopAlignsWithItsRowTop() {
        let frame = WarpCenterSubmenuGeometry.frame(
            content: content, rowTop: 250,
            parent: NSRect(x: 0, y: 0, width: 100, height: 300), screen: screen)
        XCTAssertEqual(frame.maxY, 250)
    }

    func testSubmenuFlipsToTheLeftWhenItWouldRunOffTheRight() {
        let parent = NSRect(x: 850, y: 0, width: 100, height: 300)
        let frame = WarpCenterSubmenuGeometry.frame(
            content: content, rowTop: 250, parent: parent, screen: screen)
        // 949 + 202 would exceed 1000, so it hangs off the parent's left edge.
        XCTAssertEqual(frame.minX, parent.minX - framed.width + 1)
        XCTAssertLessThanOrEqual(frame.maxX, screen.maxX)
    }

    /// Neither side fits — a panel wider than the screen. Overlapping the parent
    /// is the lesser evil; an off-screen submenu cannot be clicked at all.
    func testSubmenuStaysOnScreenWhenNeitherSideFits() {
        let narrow = NSRect(x: 0, y: 0, width: 200, height: 800)
        let frame = WarpCenterSubmenuGeometry.frame(
            content: content, rowTop: 250,
            parent: NSRect(x: 0, y: 0, width: 100, height: 300), screen: narrow)
        XCTAssertEqual(frame.minX, narrow.minX)
    }

    /// The strip sits on the bottom screen edge, so this is the clamp that
    /// actually fires: a row near the bottom would put the submenu below it.
    func testSubmenuIsClampedToTheBottomOfTheScreen() {
        let frame = WarpCenterSubmenuGeometry.frame(
            content: content, rowTop: 50,
            parent: NSRect(x: 0, y: 0, width: 100, height: 300), screen: screen)
        XCTAssertEqual(frame.minY, screen.minY)
        XCTAssertEqual(frame.height, framed.height)
    }

    func testSubmenuIsClampedToTheTopOfTheScreen() {
        let frame = WarpCenterSubmenuGeometry.frame(
            content: content, rowTop: 900,
            parent: NSRect(x: 0, y: 600, width: 100, height: 300), screen: screen)
        XCTAssertEqual(frame.maxY, screen.maxY)
    }

    /// A container with more children than the screen is tall gets a capped
    /// panel, which is what makes the level scroll instead of losing rows.
    func testATallListingIsCappedToTheScreenHeight() {
        let frame = WarpCenterSubmenuGeometry.frame(
            content: NSSize(width: 200, height: 5_000), rowTop: 700,
            parent: NSRect(x: 0, y: 0, width: 100, height: 300), screen: screen)
        XCTAssertEqual(frame.height, screen.height)
        XCTAssertEqual(frame.minY, screen.minY)
    }

    /// Fractional origins would put the 1 pt border on a half pixel and blur it.
    func testFrameOriginIsIntegral() {
        let frame = WarpCenterSubmenuGeometry.frame(
            content: content, rowTop: 250.4,
            parent: NSRect(x: 10.5, y: 0.25, width: 100.75, height: 300),
            screen: screen)
        XCTAssertEqual(frame.minX, frame.minX.rounded())
        XCTAssertEqual(frame.minY, frame.minY.rounded())
    }

    // MARK: - What expands

    func testAnOrdinaryObjectExpandsOnlyIfItIsAContainer() {
        XCTAssertTrue(WarpCenterHostingRules.expandsAsContainer(
            capabilities: [.open, .container], isShadow: false,
            resolvedTargetCapabilities: nil))
        XCTAssertFalse(WarpCenterHostingRules.expandsAsContainer(
            capabilities: [.open, .properties], isShadow: false,
            resolvedTargetCapabilities: nil))
    }

    /// The optimistic ►: an unresolved shadow is assumed expandable, because
    /// resolving every shadow to decide would be a network round trip per row.
    func testAnUnresolvedShadowIsAssumedExpandable() {
        XCTAssertTrue(WarpCenterHostingRules.expandsAsContainer(
            capabilities: [.open, .properties], isShadow: true,
            resolvedTargetCapabilities: nil))
    }

    /// Once the background resolution has run, the *target* decides — so a
    /// shadow of a file loses its triangle rather than expanding into an error.
    func testAResolvedShadowAsksItsTarget() {
        XCTAssertTrue(WarpCenterHostingRules.expandsAsContainer(
            capabilities: [.open, .properties], isShadow: true,
            resolvedTargetCapabilities: [.open, .container]))
        XCTAssertFalse(WarpCenterHostingRules.expandsAsContainer(
            capabilities: [.open, .properties], isShadow: true,
            resolvedTargetCapabilities: [.open, .properties]))
    }

    /// A shadow's own capabilities are never consulted for expansion — that is
    /// the bug this rule exists to avoid.
    func testAShadowsOwnContainerFlagIsIrrelevant() {
        XCTAssertFalse(WarpCenterHostingRules.expandsAsContainer(
            capabilities: [.open, .container], isShadow: true,
            resolvedTargetCapabilities: [.open, .properties]))
    }

    func testExpansionFailureNamesWhatFailed() {
        struct Explained: LocalizedError {
            var errorDescription: String? { "host is down" }
        }
        let message = WarpCenterHostingRules.failure(Explained(), expanding: "Cendio Slack")
        XCTAssertTrue(message.contains("Cendio Slack"))
        XCTAssertTrue(message.contains("host is down"))
        // Distinct from the desktop's own failure: two different events.
        XCTAssertNotEqual(message, WarpCenterHostingRules.failure(Explained()))
        XCTAssertTrue(WarpCenterHostingRules.notAContainer("Notes.txt").contains("Notes.txt"))
    }

    // MARK: - The standalone source's plumbing

    /// The cascade end to end for the standalone app: a directory entry carries a
    /// closure, a file does not, and calling the closure reads *that* directory.
    @MainActor
    func testADirectoryCarriesItsOwnListingClosure() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "warpcenter-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: root.appending(path: "Folder", directoryHint: .isDirectory),
            withIntermediateDirectories: true)
        try Data("leaf".utf8).write(to: root.appending(path: "Leaf.txt"))
        try Data("inner".utf8).write(to: root.appending(path: "Folder/Inner.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        guard case .entries(let entries) = FileSystemDesktopSource.listing(of: root) else {
            return XCTFail("expected a readable directory")
        }
        XCTAssertEqual(entries.count, 2)
        // Titles come from `displayName(atPath:)`, which honours "hide
        // extensions" — so match on the stem, never the full filename.
        let folder = try XCTUnwrap(entries.first { $0.title == "Folder" })
        let leaf = try XCTUnwrap(entries.first { $0.title.hasPrefix("Leaf") })

        XCTAssertTrue(folder.isContainer)
        XCTAssertNotNil(folder.children)
        XCTAssertFalse(leaf.isContainer)
        XCTAssertNil(leaf.children, "a file must not offer a submenu")

        let awaited = await folder.children?()
        let content = try XCTUnwrap(awaited)
        guard case .entries(let inner) = content.listing else {
            return XCTFail("expected the subdirectory's own entries")
        }
        XCTAssertEqual(inner.count, 1)
        XCTAssertTrue(try XCTUnwrap(inner.first).title.hasPrefix("Inner"))
        // No refresh key: the standalone host reports no changes, so a key
        // would promise a refresh that can never arrive (`§16`).
        XCTAssertNil(content.refreshKey)
    }

    // MARK: - Live refill (`§16`, `WarpCenterRefillRule`)

    /// The rule the whole `§16` cut hangs on: a level re-reads exactly when the
    /// changed container is the one its rows came from.
    func testRefillRequiresAMatchingKey() {
        XCTAssertEqual(
            WarpCenterRefillRule.decision(
                levelKey: "imap://acct/INBOX", changedKey: "imap://acct/INBOX",
                hasOpenSubmenu: false, isFilling: false),
            .refill)
        XCTAssertEqual(
            WarpCenterRefillRule.decision(
                levelKey: "imap://acct/INBOX", changedKey: "imap://acct/Sent",
                hasOpenSubmenu: false, isFilling: false),
            .skip)
    }

    /// A keyless level is never refreshed — the root (snapshot-per-open by
    /// design), the standalone app, and any expansion that ended in a message
    /// row. Without this guard every workspace change would re-read the desktop.
    func testAKeylessLevelIsNeverRefilled() {
        XCTAssertEqual(
            WarpCenterRefillRule.decision(
                levelKey: nil, changedKey: "imap://acct/INBOX",
                hasOpenSubmenu: false, isFilling: false),
            .skip)
    }

    /// Swapping a parent's rows would orphan the submenu the user is inside, so
    /// an expanded level skips even a matching change.
    func testAnOpenSubmenuBlocksItsParentsRefill() {
        XCTAssertEqual(
            WarpCenterRefillRule.decision(
                levelKey: "imap://acct/INBOX", changedKey: "imap://acct/INBOX",
                hasOpenSubmenu: true, isFilling: false),
            .skip)
    }

    /// A change during an in-flight read queues exactly one follow-up rather
    /// than stacking tasks — the read already running may land pre-change rows,
    /// so dropping the notification would re-open the staleness this fixes,
    /// and starting a second concurrent read races the first's `setRows`.
    func testAChangeDuringAnInFlightFillQueuesOneMoreRead() {
        XCTAssertEqual(
            WarpCenterRefillRule.decision(
                levelKey: "imap://acct/INBOX", changedKey: "imap://acct/INBOX",
                hasOpenSubmenu: false, isFilling: true),
            .queue)
    }

    /// `WarpCenterLevelContent` defaults to keyless, so every construction site
    /// that does not explicitly promise refreshability — the unavailable
    /// fallbacks, the standalone source — stays out of the refill path without
    /// each having to say so.
    @MainActor
    func testLevelContentDefaultsToKeyless() {
        XCTAssertNil(WarpCenterLevelContent(listing: .entries([])).refreshKey)
    }

    /// An unreadable level reports itself rather than looking empty — the
    /// distinction `§3.2` asks for, one level down.
    @MainActor
    func testAnUnreadableDirectoryIsUnavailableNotEmpty() {
        let missing = FileManager.default.temporaryDirectory
            .appending(path: "warpcenter-missing-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard case .unavailable(let message) = FileSystemDesktopSource.listing(of: missing) else {
            return XCTFail("expected .unavailable")
        }
        XCTAssertTrue(message.contains(missing.lastPathComponent))
    }
}
