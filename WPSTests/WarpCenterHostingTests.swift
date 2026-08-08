import AppKit
import XCTest
import WPSKit

/// The WarpCenter's two pure halves (`WarpCenter/00-Basics.md §12.5`): the
/// shell-side listing rules the hosted source applies, and the row grouping the
/// drawn menu builds from a listing.
///
/// Neither had a test before this cut — the strip was a prototype whose
/// acceptance was entirely owner-run (ADR-0009). They earn one now because the
/// hosted listing depends on both: `isContainer` decides the grouping *and* the
/// submenu triangle, and the three no-rows states are the only thing standing
/// between a slow startup and a menu that looks broken.
final class WarpCenterHostingTests: XCTestCase {
    private func entry(
        _ title: String, isContainer: Bool = false
    ) -> WarpCenterEntry {
        WarpCenterEntry(
            title: title,
            icon: NSImage(size: NSSize(width: 16, height: 16)),
            isContainer: isContainer,
            url: nil)
    }

    private func titles(_ rows: [WarpCenterMenuRow]) -> [String] {
        rows.map {
            switch $0 {
            case .entry(let entry): return entry.title
            case .separator: return "---"
            case .message(let message): return message
            }
        }
    }

    // MARK: - Listing rules

    func testContainerIsDecidedByTheCapabilityNotTheClass() {
        XCTAssertTrue(WarpCenterHostingRules.isContainer([.open, .container]))
        XCTAssertFalse(WarpCenterHostingRules.isContainer([.open, .properties]))
        // A folder-shaped capability set that happens to lack `.container` is a
        // leaf: nothing infers container-ness from anything else.
        XCTAssertFalse(WarpCenterHostingRules.isContainer([.open, .refresh, .shadowable]))
    }

    // Ordering is no longer this file's business: plan 53 replaced the
    // unconditional title sort with the container's own resolved sort, applied
    // to the objects before they become entries. The two pins that lived here —
    // Finder-like case-insensitive ordering, and 2 before 10 — moved to
    // `ObjectSortRulesTests.testNameSortIsCaseInsensitiveAndNumericAware`,
    // which covers the same `localizedStandardCompare` rule at its new home.

    /// The three no-rows states are three different sentences on purpose — a
    /// desktop that has not started yet is not a desktop that failed.
    func testTheThreeNoRowStatesAreDistinct() {
        let states = Set([
            WarpCenterHostingRules.startingUp,
            WarpCenterHostingRules.unavailable,
            WarpCenterHostingRules.failure(CocoaError(.fileNoSuchFile)),
        ])
        XCTAssertEqual(states.count, 3)
    }

    func testFailureCarriesTheReasonThrough() {
        struct Explained: LocalizedError {
            var errorDescription: String? { "the store is locked" }
        }
        XCTAssertTrue(
            WarpCenterHostingRules.failure(Explained()).contains("the store is locked"))
    }

    // MARK: - Row grouping (`§10` item 2, now `WarpCenterMenuRow`)

    func testContainersComeFirstThenARuleThenTheLeaves() {
        let rows = WarpCenterMenuRow.rows(from: .entries([
            entry("Drives", isContainer: true),
            entry("Browsers"),
            entry("Templates", isContainer: true),
        ]))
        XCTAssertEqual(titles(rows), ["Drives", "Templates", "---", "Browsers"])
    }

    /// An all-container desktop — which the owner's real one nearly is — must not
    /// get a rule with nothing under it.
    func testAnEmptyGroupDropsItsRule() {
        let containersOnly = WarpCenterMenuRow.rows(from: .entries([
            entry("Drives", isContainer: true), entry("Tags", isContainer: true),
        ]))
        XCTAssertEqual(titles(containersOnly), ["Drives", "Tags"])

        let leavesOnly = WarpCenterMenuRow.rows(from: .entries([
            entry("Browsers"), entry("LLM Settings"),
        ]))
        XCTAssertEqual(titles(leavesOnly), ["Browsers", "LLM Settings"])
    }

    /// Grouping never reorders within a group: the source has already sorted,
    /// and a second opinion here would fight it. This matters more since plan
    /// 53 — under a Date sort the source order is chronological, and a grouping
    /// step that re-sorted by title would silently undo the whole feature.
    func testGroupingPreservesTheSourceOrderWithinAGroup() {
        let rows = WarpCenterMenuRow.rows(from: .entries([
            entry("Zulu", isContainer: true),
            entry("Alpha", isContainer: true),
            entry("Yankee"),
            entry("Bravo"),
        ]))
        XCTAssertEqual(titles(rows), ["Zulu", "Alpha", "---", "Yankee", "Bravo"])
    }

    func testEmptyAndUnavailableAreDifferentRows() {
        XCTAssertEqual(titles(WarpCenterMenuRow.rows(from: .entries([]))), ["(empty)"])
        XCTAssertEqual(
            titles(WarpCenterMenuRow.rows(from: .unavailable("nope"))), ["nope"])
    }

    /// A message row is never highlightable, so hovering the "(empty)" line does
    /// not paint a navy bar over text that cannot be clicked.
    func testOnlyEntryRowsAreSelectable() {
        XCTAssertTrue(WarpCenterMenuRow.entry(entry("Drives")).isSelectable)
        XCTAssertFalse(WarpCenterMenuRow.separator.isSelectable)
        XCTAssertFalse(WarpCenterMenuRow.message("(empty)").isSelectable)
    }
}
