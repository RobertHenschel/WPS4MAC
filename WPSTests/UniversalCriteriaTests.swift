import Foundation
import XCTest
@testable import WPSKit

/// The class-independent **"Any Object"** criteria of `48 §7`: the payload field
/// and its tolerant decode, the planner's universal-only dispatch synthesis, the
/// shell-exact filter, and the two pushdowns (IMAP's widened `SINCE`/`BEFORE`,
/// Tracker's `creation`/`activity` ranges).
///
/// Helpers are `private` — `WPSTests` is one module (the `nilIfBlank` lesson).

private let universalNow = Date(timeIntervalSince1970: 1_700_000_000)

private func universalObject(
    title: String = "Row", createdAt: Date?, updatedAt: Date? = nil
) -> WPObject {
    WPObject(
        uri: ObjectURI("universal-criteria://\(title)"),
        className: "UniversalCriteriaTestObject",
        providerID: "org.wps.test.universal-criteria",
        title: title,
        capabilities: [],
        createdAt: createdAt,
        updatedAt: updatedAt)
}

private func universalCriterion(
    _ field: WPUniversalDateField, _ op: SearchOperator, _ value: String,
    _ secondValue: String? = nil
) -> SearchCriterion {
    SearchCriterion(fieldID: field.id, op: op, value: value, secondValue: secondValue)
}

private func imapMessageGroup(_ criteria: [SearchCriterion]) -> SearchCriteriaGroup {
    SearchCriteriaGroup(
        providerID: "imap", typeID: "imap.message", conjunction: .all, criteria: criteria)
}

final class UniversalCriteriaTests: XCTestCase {

    // MARK: - The field vocabulary (§7.1)

    /// The field ids **are** the universal column ids, so the column, the
    /// criterion and the find bar stay one vocabulary.
    func testTheFieldIDsAreTheUniversalColumnIDs() {
        XCTAssertEqual(WPUniversalDateField.created.id, "wps.col.created")
        XCTAssertEqual(WPUniversalDateField.updated.id, "wps.col.updated")
        XCTAssertEqual(WPUniversalDateField.descriptors.map(\.valueKind), [.date, .date])
        XCTAssertEqual(WPUniversalDateField.field(forID: "wps.col.updated"), .updated)
        XCTAssertNil(WPUniversalDateField.field(forID: "imap.date"))
    }

    /// `.none` here means "the field applies but has no value", not "unknown
    /// field" — a bare `.none` in a `SearchFieldValue?` position would be
    /// `Optional.none`, the opposite meaning and a recurring bug in this codebase.
    func testTheValueMappingReadsTheObjectAndUsesQualifiedNone() {
        let object = universalObject(createdAt: universalNow, updatedAt: universalNow + 60)
        XCTAssertEqual(WPUniversalDateField.created.value(for: object), .date(universalNow))
        XCTAssertEqual(
            WPUniversalDateField.updated.value(for: object), .date(universalNow + 60))

        let undated = universalObject(createdAt: nil)
        XCTAssertEqual(WPUniversalDateField.created.value(for: undated), SearchFieldValue.none)
        XCTAssertEqual(WPUniversalDateField.updated.value(for: undated), SearchFieldValue.none)
    }

    // MARK: - Effectiveness and the virgin folder

    func testOnlyAUsableValueMakesACriterionEffective() {
        XCTAssertFalse(WPUniversalCriteria.isEffective([]))
        // Half-typed: narrows nothing yet, and must not blank the window.
        XCTAssertFalse(
            WPUniversalCriteria.isEffective([universalCriterion(.updated, .withinLast, "")]))
        XCTAssertFalse(
            WPUniversalCriteria.isEffective([universalCriterion(.updated, .withinLast, "0")]))
        XCTAssertFalse(
            WPUniversalCriteria.isEffective([universalCriterion(.created, .dateRange, "2026/")]))
        // A criterion naming a field that is not universal is not our business.
        XCTAssertFalse(WPUniversalCriteria.isEffective([
            SearchCriterion(fieldID: "imap.date", op: .withinLast, value: "168")
        ]))

        XCTAssertTrue(
            WPUniversalCriteria.isEffective([universalCriterion(.updated, .withinLast, "168")]))
        XCTAssertTrue(WPUniversalCriteria.isEffective([
            universalCriterion(.created, .dateRange, "2026/05/01", "2026/05/31")
        ]))
        // One open side is still a narrowing.
        XCTAssertTrue(WPUniversalCriteria.isEffective([
            universalCriterion(.created, .dateRange, "", "2026/05/31")
        ]))
    }

    // MARK: - The shell-exact filter (§7.2)

    func testTheExactFilterANDsEveryCriterionAndExcludesUndatedObjects() throws {
        let criteria = [universalCriterion(.created, .dateRange, "2026/04/01", "2026/04/30")]
        let april = universalObject(
            title: "April", createdAt: try XCTUnwrap(FindDateBounds.parseDay("2026/04/15")))
        let may = universalObject(
            title: "May", createdAt: try XCTUnwrap(FindDateBounds.parseDay("2026/05/15")))

        XCTAssertTrue(WPUniversalCriteria.matches(april, criteria: criteria))
        XCTAssertFalse(WPUniversalCriteria.matches(may, criteria: criteria))

        // The nil rule (`48 §3` rule 1): "things from April" does not include
        // things of unknown date. The alternative — nil matching everything —
        // silently un-narrows a narrowed search (the `37 §16.4` lesson).
        XCTAssertFalse(
            WPUniversalCriteria.matches(universalObject(createdAt: nil), criteria: criteria))

        // Two criteria are an AND, not an OR.
        let both = [
            universalCriterion(.created, .dateRange, "2026/04/01", "2026/04/30"),
            universalCriterion(.updated, .withinLast, "1"),
        ]
        XCTAssertFalse(
            WPUniversalCriteria.matches(
                april, criteria: both, now: try XCTUnwrap(may.createdAt)),
            "April's Updated coalesces to April, so the 1-hour window fails")
    }

    /// An inert row is skipped rather than failing everything — a half-typed date
    /// must narrow progressively, never empty the window.
    func testAnInertCriterionDoesNotExcludeAnything() {
        let object = universalObject(createdAt: universalNow)
        XCTAssertTrue(WPUniversalCriteria.matches(
            object, criteria: [universalCriterion(.created, .dateRange, "", "")]))
    }

    /// `updatedAt` coalescing happens on the object, so a criterion on Updated
    /// finds an immutable object by its creation date — which is what keeps an
    /// "updated in the last week" search from hiding every message.
    func testAnUpdatedCriterionFindsAnImmutableObjectByItsCreationDate() {
        let message = universalObject(createdAt: universalNow.addingTimeInterval(-3600))
        XCTAssertTrue(WPUniversalCriteria.matches(
            message, criteria: [universalCriterion(.updated, .withinLast, "2")],
            now: universalNow))
        XCTAssertFalse(WPUniversalCriteria.matches(
            message, criteria: [universalCriterion(.updated, .withinLast, "0.5")],
            now: universalNow))
    }

    // MARK: - Bounds derivation (§7.2)

    func testBoundsAreDerivedPerFieldAndSeveralCriteriaIntersect() throws {
        XCTAssertNil(WPUniversalCriteria.bounds([]))
        XCTAssertNil(
            WPUniversalCriteria.bounds([universalCriterion(.updated, .withinLast, "")]))

        let bounds = try XCTUnwrap(WPUniversalCriteria.bounds(
            [
                universalCriterion(.created, .dateRange, "2026/04/01", "2026/04/30"),
                // Match-All means the tightest bound wins on each side.
                universalCriterion(.created, .dateRange, "2026/04/10", "2026/04/20"),
                universalCriterion(.updated, .withinLast, "24"),
            ],
            now: universalNow))
        XCTAssertEqual(bounds.createdFrom, FindDateBounds.parseDay("2026/04/10"))
        XCTAssertEqual(
            bounds.createdUntil,
            FindDateBounds.exclusiveUpper(ofDay: try XCTUnwrap(
                FindDateBounds.parseDay("2026/04/20"))))
        XCTAssertEqual(bounds.updatedFrom, universalNow.addingTimeInterval(-24 * 3600))
        XCTAssertNil(bounds.updatedUntil)
    }

    func testWideningMovesEveryBoundOutward() {
        let bounds = WPUniversalDateBounds(
            createdFrom: universalNow, createdUntil: universalNow + 100,
            updatedFrom: universalNow, updatedUntil: universalNow + 100)
        let widened = bounds.widened(by: 10)
        XCTAssertEqual(widened.createdFrom, universalNow - 10)
        XCTAssertEqual(widened.createdUntil, universalNow + 110)
        XCTAssertEqual(widened.updatedFrom, universalNow - 10)
        XCTAssertEqual(widened.updatedUntil, universalNow + 110)
        // An open side stays open — widening must not invent a bound.
        let openEnded = WPUniversalDateBounds(createdFrom: universalNow).widened(by: 10)
        XCTAssertNil(openEnded.createdUntil)
    }

    // MARK: - Planning (§7.1)

    /// The motivating query: "everything updated in the last 7 days across my
    /// accounts", with no class group anywhere. It must dispatch, not be skipped.
    func testAUniversalOnlyQuerySynthesizesOneSlicePerSource() {
        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap"), SearchSource(providerID: "tracker")],
            groups: [],
            universalCriteria: [universalCriterion(.updated, .withinLast, "168")])
        let typeIDs = [
            "imap": ["imap.message"],
            "tracker": ["tracker.issue", "tracker.organization", "tracker.sa"],
        ]
        let slices = WPSearchPlanning.slices(
            for: query, searchableTypeIDs: { typeIDs[$0] ?? [] })

        // One slice per **source**, not per class (`48 §16`): a provider with no
        // groups searches its whole space, so per-class slices would ask Tracker
        // for the same three walks three times over.
        XCTAssertEqual(slices.count, 2)
        XCTAssertEqual(slices.map(\.providerID), ["imap", "tracker"])
        XCTAssertTrue(slices.allSatisfy { $0.groups.isEmpty })
        XCTAssertTrue(WPSearchPlanning.hasSearchableWork(
            query, searchableTypeIDs: { typeIDs[$0] ?? [] }))
    }

    /// A virgin folder — sources but no criteria of any kind — still opens
    /// instantly and empty.
    func testAVirginFolderStaysWorkFreeEvenWithSourcesEnabled() {
        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap")], groups: [], universalCriteria: [])
        XCTAssertTrue(WPSearchPlanning.slices(
            for: query, searchableTypeIDs: { _ in ["imap.message"] }).isEmpty)
        XCTAssertFalse(WPSearchPlanning.hasSearchableWork(
            query, searchableTypeIDs: { _ in ["imap.message"] }))

        // Same for a half-typed universal row.
        let halfTyped = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap")], groups: [],
            universalCriteria: [universalCriterion(.updated, .withinLast, "")])
        XCTAssertFalse(WPSearchPlanning.hasSearchableWork(
            halfTyped, searchableTypeIDs: { _ in ["imap.message"] }))
    }

    /// Universal criteria are an AND **on top of** the group union — they are
    /// never injected into a group, where a Match-Any conjunction would OR them.
    func testUniversalCriteriaNeverEnterAPerClassGroup() {
        let subject = SearchCriterion(fieldID: "imap.subject", op: .matches, value: "invoice")
        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap")],
            groups: [imapMessageGroup([subject])],
            universalCriteria: [universalCriterion(.updated, .withinLast, "168")])
        let slices = WPSearchPlanning.slices(
            for: query, searchableTypeIDs: { _ in ["imap.message"] })
        XCTAssertEqual(slices.count, 1)
        XCTAssertEqual(slices[0].groups.count, 1)
        XCTAssertEqual(slices[0].groups[0].criteria, [subject])
    }

    /// A provider with a group of its own is unaffected by the synthesis: the
    /// groups still decide which classes are searched.
    func testASourceWithGroupsIsNotAlsoSynthesized() {
        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap"), SearchSource(providerID: "notion")],
            groups: [imapMessageGroup([
                SearchCriterion(fieldID: "imap.subject", op: .matches, value: "x")
            ])],
            universalCriteria: [universalCriterion(.updated, .withinLast, "168")])
        let slices = WPSearchPlanning.slices(
            for: query,
            searchableTypeIDs: { $0 == "notion" ? ["notion.row"] : ["imap.message"] })
        XCTAssertEqual(slices.count, 2)
        XCTAssertEqual(slices[0].groups.count, 1, "IMAP keeps its own group")
        XCTAssertTrue(slices[1].groups.isEmpty, "Notion has only the universal work")
    }

    // MARK: - Tolerant payload decode (ADR-0089)

    func testTheQueryDecodesWithoutTheNewKeyAndRoundTripsWithIt() throws {
        // A payload written before plan 48 has no `universalCriteria` key at all.
        let legacy: [String: Any] = ["schemaVersion": 1]
        let data = try PropertyListSerialization.data(
            fromPropertyList: legacy, format: .binary, options: 0)
        let decodedLegacy = try WPSavedSearchPayload.decode(data)
        XCTAssertTrue(decodedLegacy.query.universalCriteria.isEmpty)

        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap")],
            groups: [],
            universalCriteria: [universalCriterion(.updated, .withinLast, "168")])
        let payload = WPSavedSearchPayload(query: query)
        let decoded = try WPSavedSearchPayload.decode(payload.encoded())
        XCTAssertEqual(decoded.query.universalCriteria, query.universalCriteria)
    }

    // The IMAP and Tracker search-pushdown cases that followed here are not
    // part of this build: they exercise the compilers inside the IMAP and
    // Tracker providers, which do not ship in WPS4MAC. The shell-side half of
    // universal criteria — everything above — is unchanged.
}
