import Foundation
import XCTest
@testable import WPSKit

/// The Details-view half of `48-universal-created-updated.md §6`: the two new
/// universal columns, their per-case kind, value resolution straight off
/// `WPObject`, the container-aware defaults, and the ⌘F pickup.
///
/// Helpers are `private` — `WPSTests` is one module (the `nilIfBlank` lesson).

private final class ColumnTestObject: WPObject, @unchecked Sendable {
    init(title: String = "Row", createdAt: Date?, updatedAt: Date? = nil) {
        super.init(
            uri: ObjectURI("universal-columns://\(title)"),
            className: "ColumnTestObject",
            providerID: "org.wps.test.universal-columns",
            title: title,
            capabilities: [.open],
            createdAt: createdAt,
            updatedAt: updatedAt)
    }
}

/// A stand-in for a Search Folder / result group — the marker the defaults are
/// keyed on, exactly as the shell keys provider column contribution on it.
private final class ColumnTestResultContainer: WPTransientFolder, WPLiveResultContainer,
    @unchecked Sendable
{
    init() {
        super.init(
            uri: ObjectURI("universal-columns://results"),
            className: "ColumnTestResultContainer",
            providerID: "org.wps.test.universal-columns",
            title: "Results",
            capabilities: [.open, .container])
    }
}

final class UniversalDateColumnTests: XCTestCase {

    // MARK: - The kind, read in both places

    /// The universal set is no longer uniformly `.text`. Both places a universal
    /// column becomes a `DetailsListColumn` must read the per-case kind — fixing
    /// one and not the other passes casual testing and silently mis-sorts a
    /// **persisted** left pane, comparing dates as localized strings.
    func testBothUniversalColumnFactoriesReadThePerCaseKind() {
        for column in DetailsUniversalColumn.allCases {
            XCTAssertEqual(
                DetailsListColumn.universal(column).kind, column.kind,
                "\(column.id) via DetailsListColumn.universal")
        }
        let persisted = DetailsUniversalColumn.allCases.map {
            DetailsViewEA.Column(id: $0.id, width: 111)
        }
        let resolved = DetailsListColumns.resolveLeftColumns(persisted: persisted)
        XCTAssertEqual(resolved.count, DetailsUniversalColumn.allCases.count)
        for (column, universal) in zip(resolved, DetailsUniversalColumn.allCases) {
            XCTAssertEqual(column.id, universal.id)
            XCTAssertEqual(column.kind, universal.kind, "\(universal.id) via resolveLeftColumns")
            XCTAssertEqual(column.width, 111, "persisted width survives")
        }
    }

    func testTheTwoNewColumnsAreDateKindWithThePlannedIDs() {
        XCTAssertEqual(DetailsUniversalColumn.created.id, "wps.col.created")
        XCTAssertEqual(DetailsUniversalColumn.updated.id, "wps.col.updated")
        XCTAssertEqual(DetailsUniversalColumn.created.title, "Created")
        XCTAssertEqual(DetailsUniversalColumn.updated.title, "Updated")
        XCTAssertEqual(DetailsUniversalColumn.created.kind, .date)
        XCTAssertEqual(DetailsUniversalColumn.updated.kind, .date)
        // Icon is still the only kindless column.
        XCTAssertNil(DetailsUniversalColumn.icon.kind)
    }

    // MARK: - Values (§3 rule 1: never fabricate)

    func testValuesResolveStraightOffTheObjectAndNilBecomesNone() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let updated = Date(timeIntervalSince1970: 1_700_500_000)

        let mutable = ColumnTestObject(createdAt: created, updatedAt: updated)
        XCTAssertEqual(
            DetailsListColumn.value(for: mutable, columnID: "wps.col.created"),
            .date(created))
        XCTAssertEqual(
            DetailsListColumn.value(for: mutable, columnID: "wps.col.updated"),
            .date(updated))

        // An immutable object: Updated coalesces, and it is the *accessor* that
        // does it — the column asks the object, never re-implements the rule.
        let immutable = ColumnTestObject(createdAt: created)
        XCTAssertEqual(
            DetailsListColumn.value(for: immutable, columnID: "wps.col.updated"),
            .date(created))

        // Genuinely unknown: `.none`, which renders "—" and sorts last.
        let undated = ColumnTestObject(createdAt: nil)
        XCTAssertEqual(
            DetailsListColumn.value(for: undated, columnID: "wps.col.created"), .none)
        XCTAssertEqual(
            DetailsListColumn.value(for: undated, columnID: "wps.col.updated"), .none)
    }

    /// An undated row must sort **last in either direction**, which is what puts
    /// the "—" rows at the bottom of an Updated-descending mixed listing.
    ///
    /// The rule keys on `isNone`, and the row model applies it *before* it
    /// consults `isOrderedBefore` — which is load-bearing, not incidental:
    /// `isOrderedBefore` has no `.none` case, so its display-text fallback would
    /// sort an empty value **first**. This pins both halves.
    func testAnUndatedValueIsDistinguishableAndMustNotBeOrderedByFallbackText() {
        let dated = DetailsValue.date(Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertTrue(DetailsValue.none.isNone)
        XCTAssertFalse(dated.isNone)
        XCTAssertTrue(
            DetailsValue.isOrderedBefore(DetailsValue.none, dated),
            "the fallback would sort empty first — so the sort must never reach here")
    }

    // MARK: - Container-aware defaults (§6)

    func testOrdinaryContainersKeepTheDateColumnsHiddenByDefault() {
        let visible = DetailsListColumns.universalColumns().map(\.id)
        XCTAssertEqual(
            visible,
            ["wps.col.icon", "wps.col.title", "wps.col.class", "wps.col.provider"],
            "adding the dates globally would widen every Details window in the app")
        XCTAssertFalse(DetailsUniversalColumn.created.visibleByDefault)
        XCTAssertFalse(DetailsUniversalColumn.updated.visibleByDefault)
        // Still offered everywhere — the Tags precedent.
        let available = DetailsListColumns.availableUniversalColumns().map(\.id)
        XCTAssertTrue(available.contains("wps.col.created"))
        XCTAssertTrue(available.contains("wps.col.updated"))
    }

    func testLiveResultContainersShowBothDatesAndSortUpdatedDescending() {
        let visible = DetailsListColumns
            .universalColumns(inLiveResultContainer: true).map(\.id)
        XCTAssertEqual(
            visible,
            [
                "wps.col.icon", "wps.col.title", "wps.col.class", "wps.col.provider",
                "wps.col.created", "wps.col.updated",
            ])
        XCTAssertFalse(
            visible.contains("wps.col.tags"),
            "Tags stays opt-in — only the two dates become container-aware")

        let sort = DetailsListColumns.defaultSort(
            providerColumns: [], inLiveResultContainer: true)
        XCTAssertEqual(sort.id, "wps.col.updated")
        XCTAssertFalse(sort.ascending, "newest activity first — the screenshot fix")

        // The divider default has to make room for the two extra columns, or the
        // new defaults open clipped behind it.
        XCTAssertGreaterThan(
            DetailsListColumns.naturalSplitX(inLiveResultContainer: true),
            DetailsListColumns.naturalSplitX())
    }

    /// The Updated default wins over a provider's declared `defaultSort` in a
    /// result window on purpose: that declaration belongs to one of several
    /// classes present, so honoring it would re-clump the rows it cannot cover.
    func testALiveResultSortWinsOverAProviderDeclaredDefaultSort() {
        let declaring = [
            DetailsColumnDescriptor(
                id: "imap.date", title: "Date", kind: .date, defaultWidth: 150,
                visibleByDefault: true, defaultSort: .descending)
        ]
        XCTAssertEqual(
            DetailsListColumns.defaultSort(providerColumns: declaring).id, "imap.date",
            "an ordinary container still honors the provider")
        XCTAssertEqual(
            DetailsListColumns.defaultSort(
                providerColumns: declaring, inLiveResultContainer: true).id,
            "wps.col.updated")
    }

    /// A persisted `DetailsViewEA` overrides the container-aware default as
    /// always — including a left pane that deliberately does *not* list the dates.
    func testPersistedLeftPaneOverridesTheLiveResultDefault() {
        let persisted = [
            DetailsViewEA.Column(id: "wps.col.icon", width: 36),
            DetailsViewEA.Column(id: "wps.col.title", width: 240),
        ]
        let resolved = DetailsListColumns.resolveLeftColumns(
            persisted: persisted, inLiveResultContainer: true)
        XCTAssertEqual(resolved.map(\.id), ["wps.col.icon", "wps.col.title"])
    }

    func testTheLiveResultContainerMarkerIsWhatDrivesTheDefaults() {
        // The shell reads exactly this; the test pins that the stand-in shape a
        // Search Folder has (`WPLiveResultContainer`) is the trigger.
        let container: WPObject = ColumnTestResultContainer()
        XCTAssertTrue(container is any WPLiveResultContainer)
        let ordinary = ColumnTestObject(createdAt: nil)
        XCTAssertFalse(ordinary is any WPLiveResultContainer)
    }

    // MARK: - ⌘F for free (§6)

    /// The find bar builds its targets from the listing's columns **by kind**, so
    /// a visible Created/Updated column becomes a two-bound date filter with no
    /// new code. This pins that wiring rather than re-implementing it.
    func testAVisibleDateColumnBecomesARangeFindTarget() {
        for universal in [DetailsUniversalColumn.created, .updated] {
            let column = DetailsListColumn.universal(universal)
            let field = FindField(
                columnID: column.id, title: column.title, kind: column.kind)
            XCTAssertTrue(field.usesRange, "\(universal.id) must filter as a range")
        }
        let title = DetailsListColumn.universal(.title)
        XCTAssertFalse(
            FindField(columnID: title.id, title: title.title, kind: title.kind).usesRange)
    }
}
