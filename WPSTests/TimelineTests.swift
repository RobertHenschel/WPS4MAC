import AppKit
import XCTest
@testable import WPSKit

/// `41-tag-timeline-view.md §11`. Three things carry this feature and are
/// covered here: the **data pass** (which column is a member's moment in time,
/// who counts as a participant, and that all three facts come from one source),
/// the **pure layout engine** (axis mapping, calendar ticks, pixel-bucket
/// stacking, the filter matrix, deterministic shapes), and the two identity
/// rules the plan is opinionated about — chip identity across a directory edit,
/// and which containers may offer the pane at all.
///
/// The canvas, the chip panels and the preview card's appearance are view code
/// and are owner-verified (ADR-0009); the card's *value-selection rule* is a
/// pure helper and is covered.
@MainActor
final class TimelineTests: XCTestCase {

    // MARK: - Test doubles

    /// A subject with exactly the synchronous accessors the data pass reads.
    private final class StubObject: WPObject, @unchecked Sendable {
        private let values: [String: DetailsValue]
        private let pills: [String: [AddressPillInput]]
        private let declared: [WPParticipant]?

        init(
            uri: String, className: String, title: String? = nil,
            values: [String: DetailsValue] = [:],
            pills: [String: [AddressPillInput]] = [:],
            declared: [WPParticipant]? = nil
        ) {
            self.values = values
            self.pills = pills
            self.declared = declared
            super.init(
                uri: ObjectURI(uri), className: className, providerID: "test.provider",
                title: title ?? uri, capabilities: [.properties, .shadowable])
        }

        override func detailsValue(for columnID: String) -> DetailsValue {
            values[columnID] ?? .none
        }

        override func addressPills(for columnID: String) -> [AddressPillInput]? {
            pills[columnID]
        }

        override func participants() -> [WPParticipant]? { declared }
    }

    private let messageClass = "test.message"
    private let fileClass = "test.file"

    private func column(
        _ id: String, _ title: String, _ kind: DetailsValueKind, internalOnly: Bool = false
    ) -> WPSnapshotColumn {
        WPSnapshotColumn(DetailsColumnDescriptor(
            id: id, title: title, kind: kind, defaultWidth: 120,
            visibleByDefault: true, internalOnly: internalOnly))
    }

    /// The provider-wide column union a message-carrying provider produces: the
    /// address columns, an internal date ahead of the real one, and a *second*
    /// date column belonging to a different class of the same provider — the
    /// Slack conversation/message shape that makes the rule interesting.
    private var providerColumns: [WPSnapshotColumn] {
        [
            column("conv.last", "Last Message", .date),
            column("msg.hidden", "Indexed At", .date, internalOnly: true),
            column("msg.from", "From", .addressPills),
            column("msg.to", "To", .addressPills),
            column("msg.subject", "Subject", .text),
            column("msg.date", "Date", .date),
            column("msg.size", "Size", .byteSize),
        ]
    }

    private func date(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.date(from: iso)!
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private let posix = Locale(identifier: "en_US_POSIX")

    // MARK: - The event date rule (`41 §5`)

    func testEventDateIsTheFirstNonInternalDateColumnThatHasAValue() {
        let values: [String: DetailsValue] = [
            "msg.hidden": .date(date("2020-01-01T00:00:00Z")),
            "msg.date": .date(date("2026-07-12T14:03:00Z")),
        ]
        let resolved = TimelineDateRule.eventDate(columns: providerColumns) {
            values[$0] ?? .none
        }
        // Not "conv.last" (no value for this class) and not the internal
        // "Indexed At", even though both are declared earlier.
        XCTAssertEqual(resolved, date("2026-07-12T14:03:00Z"))
    }

    func testEventDatePrefersTheEarlierDeclaredColumnWhenBothHaveValues() {
        // The FS case: "Date Modified" is declared before "Date Created", so
        // Modified wins — the plan's table depends on exactly this.
        let columns = [
            column("fs.modified", "Date Modified", .date),
            column("fs.created", "Date Created", .date),
        ]
        let values: [String: DetailsValue] = [
            "fs.modified": .date(date("2026-02-02T00:00:00Z")),
            "fs.created": .date(date("2020-02-02T00:00:00Z")),
        ]
        XCTAssertEqual(
            TimelineDateRule.eventDate(columns: columns) { values[$0] ?? .none },
            date("2026-02-02T00:00:00Z"))
    }

    func testAClassWithNoDateColumnValueIsUndated() {
        // The RT ticket shape: Opened/Last Updated are `.number` relative
        // phrases, so the rule finds nothing and the member gets no marker.
        let columns = [
            column("rt.opened", "Opened", .number),
            column("rt.updated", "Last Updated", .number),
            column("rt.subject", "Subject", .text),
        ]
        XCTAssertNil(
            TimelineDateRule.eventDate(columns: columns) { _ in .text("3 weeks ago") })
        XCTAssertNil(TimelineDateRule.eventDate(columns: providerColumns) { _ in .none })
        XCTAssertNil(TimelineDateRule.eventDate(columns: []) { _ in .none })
    }

    // MARK: - The universal date wins, the heuristic remains the fallback (`48 §8`)

    func testTheUniversalDateWinsOverTheColumnHeuristic() {
        let values: [String: DetailsValue] = [
            "msg.date": .date(date("2026-07-12T14:03:00Z")),
        ]
        XCTAssertEqual(
            TimelineDateRule.eventDate(
                universal: date("2026-08-04T09:00:00Z"), columns: providerColumns
            ) { values[$0] ?? .none },
            date("2026-08-04T09:00:00Z"))
    }

    /// A pre-plan-48 snapshot carries no dates and must keep its place on the
    /// timeline until the next resolution refreshes it (`41`'s drain pattern).
    func testAnOldSnapshotWithNoUniversalDateFallsBackToTheHeuristic() {
        let values: [String: DetailsValue] = [
            "msg.date": .date(date("2026-07-12T14:03:00Z")),
        ]
        XCTAssertEqual(
            TimelineDateRule.eventDate(universal: nil, columns: providerColumns) {
                values[$0] ?? .none
            },
            date("2026-07-12T14:03:00Z"))
    }

    /// The two wrongs `41 §5` documented, now fixed by the universal date: a
    /// Person placed by their **Birthday**, and an RT ticket undated entirely
    /// because its date columns are `.number` relative phrases.
    func testTheUniversalDateRetiresTheHeuristicsTwoDocumentedWrongs() {
        let personColumns = [
            column("people.birthday", "Birthday", .date),
            column("people.created", "Created", .date),
        ]
        let personValues: [String: DetailsValue] = [
            "people.birthday": .date(date("1815-12-10T00:00:00Z")),
            "people.created": .date(date("2026-01-02T03:04:05Z")),
        ]
        XCTAssertEqual(
            TimelineDateRule.eventDate(columns: personColumns) { personValues[$0] ?? .none },
            date("1815-12-10T00:00:00Z"),
            "the old rule reached for the Birthday — pinned so the fix is visible")
        XCTAssertEqual(
            TimelineDateRule.eventDate(
                universal: date("2026-03-04T05:06:07Z"), columns: personColumns
            ) { personValues[$0] ?? .none },
            date("2026-03-04T05:06:07Z"))

        let ticketColumns = [
            column("rt.opened", "Opened", .number),
            column("rt.updated", "Last Updated", .number),
        ]
        XCTAssertNil(
            TimelineDateRule.eventDate(columns: ticketColumns) { _ in .text("3 weeks ago") },
            "the old rule found nothing at all for an RT ticket")
        XCTAssertEqual(
            TimelineDateRule.eventDate(
                universal: date("2026-07-01T00:00:00Z"), columns: ticketColumns
            ) { _ in .text("3 weeks ago") },
            date("2026-07-01T00:00:00Z"),
            "now dated — which is what closes plan 41's RT gap")
    }

    func testAMemberWithNeitherAUniversalDateNorADateColumnStaysUndated() {
        XCTAssertNil(TimelineDateRule.eventDate(universal: nil, columns: []) { _ in .none })
    }

    func testAddressPillColumnIDsAreTheAddressColumnsInDeclarationOrder() {
        XCTAssertEqual(
            TimelineDateRule.addressPillColumnIDs(in: providerColumns),
            ["msg.from", "msg.to"])
    }

    // MARK: - Participants (`41 §6`)

    func testParticipantsAreUnionedFromAddressPillColumnsAndDeduplicated() {
        let message = StubObject(
            uri: "test://m/1", className: messageClass,
            pills: [
                "msg.from": [AddressPillInput(name: "Jane Doe", address: "Jane@Example.com")],
                "msg.to": [
                    AddressPillInput(name: nil, address: "jane@example.com"),
                    AddressPillInput(name: "Bob", address: "bob@example.com"),
                ],
            ])
        let participants = WPParticipantDerivation.participants(
            of: message,
            addressPillColumnIDs: TimelineDateRule.addressPillColumnIDs(in: providerColumns))
        // From/To overlap constantly, and the casing differs — one Jane.
        XCTAssertEqual(participants.count, 2)
        XCTAssertEqual(participants[0].address, "Jane@Example.com")
        XCTAssertEqual(participants[0].name, "Jane Doe")
        XCTAssertEqual(participants[1].address, "bob@example.com")
    }

    func testDeclaredParticipantsWinOverTheDerivationRule() {
        // The Slack shape: a name with no address anywhere, and no address
        // columns to derive from.
        let slackish = StubObject(
            uri: "test://s/1", className: "test.slack",
            pills: ["msg.from": [AddressPillInput(name: nil, address: "ignored@example.com")]],
            declared: [WPParticipant(name: "Robert Henschel", address: nil)])
        let participants = WPParticipantDerivation.participants(
            of: slackish, addressPillColumnIDs: ["msg.from"])
        XCTAssertEqual(participants, [WPParticipant(name: "Robert Henschel", address: nil)])
    }

    func testAnObjectWithNoPillsAndNoDeclarationHasNoParticipants() {
        let file = StubObject(uri: "test://f/1", className: fileClass)
        XCTAssertTrue(
            WPParticipantDerivation.participants(
                of: file, addressPillColumnIDs: ["msg.from", "msg.to"]).isEmpty)
    }

    func testEmptyParticipantsAreDropped() {
        XCTAssertTrue(WPParticipantDerivation.deduplicated([
            WPParticipant(name: nil, address: nil),
            WPParticipant(name: "   ", address: "  "),
        ]).isEmpty)
    }

    // MARK: - The snapshot blob (`41 §6`, the `32 §4.1` precedent)

    func testSnapshotRoundTripsParticipantsAndOldBlobsStillDecode() async throws {
        let harness = try await makeHarness()
        await harness.snapshots.register(providerColumns.map(\.descriptor), for: "test.provider")
        let handle = try await harness.handles.mint(for: .transient(uri: ObjectURI("test://m/1")))
        let message = StubObject(
            uri: "test://m/1", className: messageClass,
            values: ["msg.date": .date(date("2026-07-12T14:03:00Z"))],
            pills: ["msg.from": [AddressPillInput(name: "Jane", address: "jane@example.com")]])
        try await harness.snapshots.capture(message, handle: handle)

        let stored = try await harness.snapshots.snapshot(for: handle)
        XCTAssertEqual(stored?.participants.count, 1)
        XCTAssertEqual(stored?.participants.first?.address, "jane@example.com")
        XCTAssertEqual(stored?.details["msg.date"], .date(date("2026-07-12T14:03:00Z")))

        // A pre-plan-41 blob has no `participants` key at all. It must decode
        // to "no participants", never to "no cached details" — the failure mode
        // `32 §4.1` was written to prevent.
        let legacy = try PropertyListEncoder().encode(LegacyDetailsPayload(
            values: ["msg.subject": .text("Re: 2-3 slides?")],
            columns: providerColumns))
        try await harness.ini.upsertObjectSnapshot(WPStoredObjectSnapshot(
            handle: handle, className: messageClass, providerID: "test.provider",
            title: "old", details: legacy, iconPNG: nil, capturedAt: Date()))
        let reread = try await harness.snapshots.snapshot(for: handle)
        XCTAssertEqual(reread?.details["msg.subject"], .text("Re: 2-3 slides?"))
        XCTAssertEqual(reread?.columns.count, providerColumns.count)
        XCTAssertTrue(reread?.participants.isEmpty == true)
    }

    /// The exact shape the details blob had before plan 41.
    private struct LegacyDetailsPayload: Codable {
        let values: [String: DetailsValue]
        let columns: [WPSnapshotColumn]
    }

    // MARK: - `WPTagService.timelineMembers` (`41 §4`)

    func testALiveTargetSuppliesClassDateAndParticipantsFromOneSource() async throws {
        let harness = try await makeHarness()
        await harness.snapshots.register(providerColumns.map(\.descriptor), for: "test.provider")
        let tag = try await makeTag(harness, title: "Work")
        let message = StubObject(
            uri: "test://m/1", className: messageClass, title: "Re: 2-3 slides?",
            values: [
                "conv.last": .none,
                "msg.date": .date(date("2026-07-12T14:03:00Z")),
                "msg.subject": .text("Re: 2-3 slides?"),
            ],
            pills: ["msg.from": [AddressPillInput(name: "Jane", address: "jane@example.com")]])
        _ = try await harness.shadows.createShadow(of: message, in: tag)

        let members = try await harness.service.timelineMembers(of: tag)
        XCTAssertEqual(members.count, 1)
        XCTAssertNotNil(members[0].shadow.target, "the live target is this session's resolution")
        XCTAssertEqual(members[0].className, messageClass)
        XCTAssertEqual(members[0].date, date("2026-07-12T14:03:00Z"))
        XCTAssertEqual(members[0].participants.map(\.address), ["jane@example.com"])
        XCTAssertEqual(members[0].title, "Re: 2-3 slides?")
        XCTAssertEqual(members[0].classKey, messageClass)
    }

    func testAColdMemberIsAnsweredEntirelyFromItsSnapshot() async throws {
        let harness = try await makeHarness()
        await harness.snapshots.register(providerColumns.map(\.descriptor), for: "test.provider")
        let tag = try await makeTag(harness, title: "Work")
        let message = StubObject(
            uri: "test://m/2", className: messageClass, title: "Budget",
            values: ["msg.date": .date(date("2025-03-04T09:00:00Z"))],
            pills: ["msg.to": [AddressPillInput(name: "Ann", address: "ann@example.com")]])
        try await makeColdMember(harness, of: message, in: tag, snapshot: true)

        let members = try await harness.service.timelineMembers(of: tag)
        XCTAssertEqual(members.count, 1)
        XCTAssertNil(members[0].shadow.target, "the target was never resolved in this session")
        XCTAssertEqual(members[0].className, messageClass)
        XCTAssertEqual(members[0].date, date("2025-03-04T09:00:00Z"))
        // Pills are not derivable offline; the snapshot's captured copy is.
        XCTAssertEqual(members[0].participants.map(\.address), ["ann@example.com"])
        XCTAssertFalse(members[0].columns.isEmpty, "the preview card needs the column titles")
    }

    func testAMemberWithNoSnapshotIsUnresolvedAndUndated() async throws {
        let harness = try await makeHarness()
        let tag = try await makeTag(harness, title: "Work")
        let message = StubObject(uri: "test://m/3", className: messageClass)
        try await makeColdMember(harness, of: message, in: tag, snapshot: false)

        let members = try await harness.service.timelineMembers(of: tag)
        XCTAssertEqual(members.count, 1)
        XCTAssertNil(members[0].className)
        XCTAssertNil(members[0].date)
        XCTAssertTrue(members[0].participants.isEmpty)
        XCTAssertEqual(members[0].classKey, TimelineClassKey.unresolved)
        XCTAssertEqual(members[0].displayClassName, "Unresolved")
    }

    func testTimelineMembersAreIndependentOfTheGroupByTypeToggle() async throws {
        let harness = try await makeHarness()
        await harness.snapshots.register(providerColumns.map(\.descriptor), for: "test.provider")
        let tag = try await makeTag(harness, title: "Work")
        _ = try await harness.shadows.createShadow(
            of: StubObject(
                uri: "test://m/1", className: messageClass,
                values: ["msg.date": .date(date("2026-01-01T00:00:00Z"))]),
            in: tag)
        let grouped = try await harness.service.timelineMembers(of: tag).count
        try await harness.service.setGroupsByType(false, on: tag)
        let flat = try await harness.service.timelineMembers(of: tag).count
        XCTAssertEqual(grouped, 1)
        XCTAssertEqual(flat, grouped, "the pane sources members itself (`41 §2.2`)")
    }

    // MARK: - Routing (`41 §8`)

    func testTimelineIsOfferedForATagAndNothingElse() async throws {
        let harness = try await makeHarness()
        let tag = try await makeTag(harness, title: "Work")
        XCTAssertTrue(TimelinePaneRouting.offersTimeline(for: tag))

        let template = WPTag(
            recordID: "tpl", title: "New Tag", handle: nil, style: [.template],
            presentation: nil, payload: WPTagPayload())
        XCTAssertFalse(
            TimelinePaneRouting.offersTimeline(for: template),
            "the Templates folder's tag template has no members")

        let group = WPTagGroup(
            tagRecordID: tag.recordID, memberClassName: messageClass,
            displayName: "Messages", count: 1, tag: tag)
        XCTAssertFalse(TimelinePaneRouting.offersTimeline(for: group))

        let folder = WPFolder(
            fileURL: URL(fileURLWithPath: "/tmp/Tags"), className: "org.wps.fs.tags-folder",
            providerID: "org.wps.fs", title: "Tags", capabilities: [.open, .container])
        XCTAssertFalse(TimelinePaneRouting.offersTimeline(for: folder))
    }

    // MARK: - The axis

    func testTheScaleMapsLinearlyAndInverts() {
        let scale = TimelineScale(
            start: date("2024-01-01T00:00:00Z"), end: date("2026-01-01T00:00:00Z"),
            minX: 20, maxX: 220)
        XCTAssertEqual(scale.x(for: scale.start), 20, accuracy: 0.001)
        XCTAssertEqual(scale.x(for: scale.end), 220, accuracy: 0.001)
        let middle = scale.start.addingTimeInterval(scale.span / 2)
        XCTAssertEqual(scale.x(for: middle), 120, accuracy: 0.001)
        XCTAssertEqual(
            scale.date(atX: 120).timeIntervalSinceReferenceDate,
            middle.timeIntervalSinceReferenceDate, accuracy: 0.001)
    }

    func testASingleDatedMemberGetsAPlusMinusOneDayAxis() {
        let only = date("2026-07-12T14:03:00Z")
        let span = TimelineScale.fullSpan(of: [only])
        XCTAssertEqual(span?.start, only.addingTimeInterval(-86_400))
        XCTAssertEqual(span?.end, only.addingTimeInterval(86_400))

        // Same rule when every member shares one instant.
        let identical = TimelineScale.fullSpan(of: [only, only, only])
        XCTAssertEqual(identical?.start, only.addingTimeInterval(-86_400))
        XCTAssertNil(TimelineScale.fullSpan(of: []), "no dated member means no axis")
    }

    func testTheFullSpanIsPaddedSoExtremeMarkersAreNotOnTheEndCaps() {
        let oldest = date("2024-01-01T00:00:00Z")
        let newest = date("2024-01-11T00:00:00Z")
        let span = TimelineScale.fullSpan(of: [newest, oldest])!
        XCTAssertEqual(span.start, oldest.addingTimeInterval(-0.02 * 864_000))
        XCTAssertEqual(span.end, newest.addingTimeInterval(0.02 * 864_000))
    }

    func testAZoomBandIsOrderedAndClampedToTheMinimumSpan() {
        let scale = TimelineScale(
            start: date("2026-01-01T00:00:00Z"), end: date("2026-01-02T00:00:00Z"),
            minX: 0, maxX: 1_000)
        // Dragged right to left, and out past both edges.
        let wide = TimelineScale.zoomInterval(fromX: 1_400, toX: -80, in: scale)
        XCTAssertEqual(wide.start, scale.start)
        XCTAssertEqual(wide.end, scale.end)

        let degenerate = TimelineScale.zoomInterval(fromX: 500, toX: 500.4, in: scale)
        XCTAssertEqual(
            degenerate.end.timeIntervalSince(degenerate.start),
            TimelineScale.minimumSpan, accuracy: 0.001)
    }

    // MARK: - Ticks

    func testTickStepsCoarsenWithTheSpan() {
        let width: CGFloat = 800
        let spacing: CGFloat = 64
        func step(_ seconds: TimeInterval) -> TimelineTickStep {
            TimelineTicks.step(span: seconds, width: width, minimumSpacing: spacing)
        }
        XCTAssertEqual(step(6 * 3_600).component, .minute)
        XCTAssertEqual(step(6 * 86_400).component, .hour)
        XCTAssertEqual(step(40 * 86_400).component, .day)
        XCTAssertEqual(step(3 * 31_556_952).component, .month)
        XCTAssertEqual(step(40 * 31_556_952).component, .year)
        // Every chosen step must actually clear the spacing it was chosen for —
        // the bug this rule replaced picked the first step *narrower* than the
        // budget, which is exactly backwards.
        for span in [3_600.0, 86_400.0, 40 * 86_400.0, 3 * 31_556_952.0] {
            let chosen = step(span)
            XCTAssertGreaterThanOrEqual(
                chosen.approximateSeconds / (span / Double(width)), Double(spacing),
                "step \(chosen) is too dense for a \(span)s span")
        }
    }

    func testMultiYearTicksLabelJanuaryByItsYear() {
        let ticks = TimelineTicks.ticks(
            from: date("2023-01-01T00:00:00Z"), to: date("2025-12-31T00:00:00Z"),
            width: 620, calendar: utc, locale: posix)
        XCTAssertEqual(
            ticks.map(\.label), ["2023", "Jul", "2024", "Jul", "2025", "Jul"],
            "the plan's axis: January carries the year, mid-year carries the month")
    }

    func testTicksAlignToCalendarBoundariesNotToTheRangeStart() {
        let ticks = TimelineTicks.ticks(
            from: date("2026-02-17T09:40:00Z"), to: date("2026-02-17T15:10:00Z"),
            width: 700, calendar: utc, locale: posix)
        XCTAssertFalse(ticks.isEmpty)
        for tick in ticks {
            let minute = utc.component(.minute, from: tick.date)
            XCTAssertEqual(minute, 0, "an hour step lands on the hour")
        }
        XCTAssertEqual(ticks.first?.label, "10:00")
    }

    func testADegenerateRangeProducesNoTicks() {
        let instant = date("2026-07-12T14:03:00Z")
        XCTAssertTrue(TimelineTicks.ticks(
            from: instant, to: instant, width: 400, calendar: utc, locale: posix).isEmpty)
    }

    // MARK: - Stacking

    func testMarkersInTheSameBucketStackUpwardAndOverflowIsCounted() {
        let result = TimelineStacking.stack(
            xs: [10, 12, 13, 14, 15, 90], bucketWidth: 11, maxRows: 3)
        // 10…15 all land in bucket 1 (11…21 is bucket 1; 10 is bucket 0).
        let rowsAt = Dictionary(
            uniqueKeysWithValues: result.placements.map { ($0.index, $0.row) })
        XCTAssertEqual(rowsAt[0], 0, "x=10 is alone in bucket 0")
        XCTAssertEqual(rowsAt[1], 0)
        XCTAssertEqual(rowsAt[2], 1)
        XCTAssertEqual(rowsAt[3], 2)
        XCTAssertNil(rowsAt[4], "the fourth in a 3-row strip is clipped")
        XCTAssertEqual(result.overflowByBucket[1], 1)
        XCTAssertEqual(rowsAt[5], 0, "a distant marker starts its own stack")
    }

    func testStackingSurvivesADegenerateBucketWidth() {
        let result = TimelineStacking.stack(xs: [5, 5], bucketWidth: 0, maxRows: 4)
        XCTAssertEqual(result.placements.count, 2)
        XCTAssertEqual(result.placements.map(\.row), [0, 1])
    }

    // MARK: - The filter matrix (`41 §2.5`)

    func testFilterAndsAcrossPanelsAndOrsWithin() {
        let filter = TimelineFilter(
            selectedClassKeys: ["mail"], selectedParticipantKeys: ["addr:jane@example.com"])
        XCTAssertTrue(filter.isVisible(
            classKey: "mail",
            participantKeys: ["addr:bob@example.com", "addr:jane@example.com"]))
        XCTAssertFalse(filter.isVisible(
            classKey: "mail", participantKeys: ["addr:bob@example.com"]))
        XCTAssertFalse(filter.isVisible(
            classKey: "slack", participantKeys: ["addr:jane@example.com"]),
            "a deselected class hides the marker whoever is in it")
    }

    func testAParticipantLessMemberIsImmuneToThePeopleFilter() {
        let filter = TimelineFilter(
            selectedClassKeys: ["file"], selectedParticipantKeys: [])
        XCTAssertTrue(
            filter.isVisible(classKey: "file", participantKeys: []),
            "a plain file has no participants and never will; only the type panel controls it")
        XCTAssertFalse(
            TimelineFilter(selectedClassKeys: [], selectedParticipantKeys: [])
                .isVisible(classKey: "file", participantKeys: []))
    }

    // MARK: - Shapes and the type panel

    func testPinnedClassesKeepTheirShapeAndTheRestCycleDeterministically() {
        let chips = TimelineTypeIndex.chips(
            classKeys: [
                "org.wps.imap.message", "org.wps.imap.message",
                "org.wps.slack.message", "org.wps.fs.file",
                "test.event", "test.notion", TimelineClassKey.unresolved,
            ],
            displayNames: [
                "org.wps.imap.message": "Messages",
                "org.wps.slack.message": "Slack Messages",
                "org.wps.fs.file": "Data Files",
                "test.event": "Events",
                "test.notion": "Notion Rows",
            ])
        XCTAssertEqual(
            chips.map(\.displayName),
            ["Data Files", "Events", "Messages", "Notion Rows", "Slack Messages", "Unresolved"],
            "display-name order, with Unresolved pinned last (`30 §1.6`)")
        let shapes = Dictionary(
            uniqueKeysWithValues: chips.map { ($0.displayName, $0.style.shape) })
        XCTAssertEqual(shapes["Messages"], .circle)
        XCTAssertEqual(shapes["Slack Messages"], .diamond)
        XCTAssertEqual(shapes["Data Files"], .square)
        // The unpinned ones take the fixed cycle, in panel order.
        XCTAssertEqual(shapes["Events"], TimelineShapeAssignment.cycle[0])
        XCTAssertEqual(shapes["Notion Rows"], TimelineShapeAssignment.cycle[1])
        XCTAssertEqual(shapes["Unresolved"], TimelineShapeAssignment.cycle[2])
        XCTAssertEqual(chips.first { $0.displayName == "Messages" }?.memberCount, 2)

        // Same input, same answer — the assignment persists nothing.
        let again = TimelineTypeIndex.chips(
            classKeys: ["test.notion", "test.event", "org.wps.imap.message"],
            displayNames: [
                "test.notion": "Notion Rows", "test.event": "Events",
                "org.wps.imap.message": "Messages",
            ])
        XCTAssertEqual(again.map(\.style.shape), [
            TimelineShapeAssignment.cycle[0], .circle, TimelineShapeAssignment.cycle[1],
        ])
    }

    // MARK: - People chips (`41 §6`)

    private func person(_ name: String, _ path: String) -> (uri: ObjectURI, displayName: String) {
        (uri: ObjectURI(fileURL: URL(fileURLWithPath: path)), displayName: name)
    }

    func testTwoAddressesOfOneDirectoryPersonAreOneChip() {
        let robert = person("Robert Henschel", "/People/robert.person")
        let result = TimelinePeopleIndex.build(
            participantsByMember: [
                [WPParticipant(name: nil, address: "robert@iu.edu")],
                [WPParticipant(name: "R. H.", address: "Robert@Example.COM")],
                [WPParticipant(name: "Bob", address: "bob@example.com")],
            ],
            resolve: { participant in
                ["robert@iu.edu", "robert@example.com"]
                    .contains(participant.address?.lowercased() ?? "") ? robert : nil
            })
        XCTAssertEqual(result.chips.count, 2)
        let merged = result.chips[0]
        XCTAssertEqual(merged.text, "Robert Henschel")
        XCTAssertTrue(merged.resolved)
        XCTAssertEqual(merged.memberCount, 2)
        XCTAssertEqual(
            Set(merged.constituentKeys),
            ["addr:robert@iu.edu", "addr:robert@example.com"])
        XCTAssertEqual(result.keysByMember[0], result.keysByMember[1])
        XCTAssertFalse(result.chips[1].resolved)
        XCTAssertEqual(result.chips[1].text, "Bob <bob@example.com>")
    }

    func testAnUnresolvedAddressKeysCaseInsensitivelyAndANameOnlyPersonStaysSeparate() {
        let result = TimelinePeopleIndex.build(
            participantsByMember: [
                [WPParticipant(name: "Jane Doe", address: "Jane@Example.com")],
                [WPParticipant(name: nil, address: "jane@example.com")],
                // A Slack author with the same name is deliberately NOT merged
                // — plan 40 refuses to match people by name.
                [WPParticipant(name: "Jane Doe", address: nil)],
            ],
            resolve: { _ in nil })
        XCTAssertEqual(result.chips.count, 2)
        XCTAssertEqual(result.keysByMember[0], ["addr:jane@example.com"])
        XCTAssertEqual(result.keysByMember[1], ["addr:jane@example.com"])
        XCTAssertEqual(result.keysByMember[2], ["name:jane doe"])
        XCTAssertEqual(result.chips.first { $0.key.hasPrefix("name:") }?.text, "Jane Doe")
    }

    func testChipsSortByParticipationThenName() {
        let result = TimelinePeopleIndex.build(
            participantsByMember: [
                [WPParticipant(name: nil, address: "zoe@example.com"),
                 WPParticipant(name: nil, address: "amy@example.com")],
                [WPParticipant(name: nil, address: "zoe@example.com")],
                [WPParticipant(name: nil, address: "bob@example.com")],
            ],
            resolve: { _ in nil })
        XCTAssertEqual(
            result.chips.map(\.text),
            ["zoe@example.com", "amy@example.com", "bob@example.com"])
    }

    func testAMemberContributesEachPersonOnlyOnce() {
        let result = TimelinePeopleIndex.build(
            participantsByMember: [[
                WPParticipant(name: "Jane", address: "jane@example.com"),
                WPParticipant(name: nil, address: "JANE@example.com"),
            ]],
            resolve: { _ in nil })
        XCTAssertEqual(result.chips.count, 1)
        XCTAssertEqual(result.chips[0].memberCount, 1)
        XCTAssertEqual(result.keysByMember[0].count, 1)
    }

    // MARK: - Collapsing one person into one chip (`42`)

    func testADeclaredIdentityCollapsesASlackAuthorIntoTheDirectoryPerson() {
        let robert = person("Robert Henschel", "/People/Robert Henschel.person")
        let result = TimelinePeopleIndex.build(
            participantsByMember: [
                [WPParticipant(name: "Robert Henschel", address: "henschel@iu.edu")],
                // The Slack shape: a display name and no address at all.
                [WPParticipant(name: "Robert Henschel", address: nil)],
            ],
            resolve: { participant in
                if participant.resolvableAddress?.lowercased() == "henschel@iu.edu" {
                    return robert
                }
                // Stands in for the directory's declared-identity map.
                return participant.resolvableIdentity == "Robert Henschel" ? robert : nil
            })
        XCTAssertEqual(result.chips.count, 1, "the mail and the Slack author are one person")
        let chip = result.chips[0]
        XCTAssertEqual(chip.text, "Robert Henschel")
        XCTAssertTrue(chip.resolved)
        XCTAssertEqual(chip.memberCount, 2)
        XCTAssertEqual(result.keysByMember[0], result.keysByMember[1])
        // Both raw keys are recorded, so a later directory edit that splits the
        // chip back apart still carries the selected state (`41 §12`).
        XCTAssertEqual(
            Set(chip.constituentKeys), ["addr:henschel@iu.edu", "name:robert henschel"])
        XCTAssertTrue(chip.unresolvedAddresses.isEmpty)
        XCTAssertTrue(chip.unresolvedNames.isEmpty)
        XCTAssertNotNil(chip.personURI)
    }

    /// The rule that makes identities safe: an addressed participant is resolved
    /// by its address or not at all, so an alias can never contradict one.
    func testAnAliasNeverOverridesAnAddress() {
        let participant = WPParticipant(name: "Robert Henschel", address: "someone@else.com")
        XCTAssertEqual(participant.resolvableAddress, "someone@else.com")
        XCTAssertNil(
            participant.resolvableIdentity,
            "a participant that has an address must never fall through to its name")
        XCTAssertEqual(
            WPParticipant(name: " Robert Henschel ", address: "  ").resolvableIdentity,
            "Robert Henschel",
            "a blank address is no address")
    }

    func testAnUnresolvedChipCarriesWhatAMergeWouldWrite() {
        let result = TimelinePeopleIndex.build(
            participantsByMember: [
                [WPParticipant(name: "William Sjöblom", address: "wilsj@cendio.se")],
                [WPParticipant(name: "Aaron Sowry", address: nil)],
                // A header whose display name merely repeats the address says
                // nothing about who this is, so it is not offered as an identity.
                [WPParticipant(name: "noise@example.com", address: "noise@example.com")],
            ],
            resolve: { _ in nil })
        let byKey = Dictionary(uniqueKeysWithValues: result.chips.map { ($0.key, $0) })

        let william = byKey["addr:wilsj@cendio.se"]
        XCTAssertEqual(william?.unresolvedAddresses, ["wilsj@cendio.se"])
        XCTAssertEqual(william?.unresolvedNames, ["William Sjöblom"])
        let aaron = byKey["name:aaron sowry"]
        XCTAssertEqual(aaron?.unresolvedAddresses, [])
        XCTAssertEqual(aaron?.unresolvedNames, ["Aaron Sowry"])
        XCTAssertEqual(byKey["addr:noise@example.com"]?.unresolvedNames, [])
        XCTAssertNil(william?.personURI)
    }

    private func chip(
        key: String, text: String, resolved: Bool = false,
        addresses: [String] = [], names: [String] = []
    ) -> TimelinePersonChip {
        TimelinePersonChip(
            key: key, text: text, resolved: resolved, memberCount: 1, constituentKeys: [],
            personURI: resolved ? ObjectURI(fileURL: URL(fileURLWithPath: "/p.person")) : nil,
            unresolvedAddresses: addresses, unresolvedNames: names)
    }

    private func entry(
        _ name: String, _ path: String, addresses: [String] = [], identities: [String] = []
    ) -> DirectoryEntry {
        DirectoryEntry(
            uri: ObjectURI(fileURL: URL(fileURLWithPath: path)), displayName: name,
            emailAddresses: addresses, organization: nil, identities: identities)
    }

    func testANameOnlyChipWritesAnIdentityAndAnAddressedChipWritesAnAddress() {
        let slack = TimelinePersonMerge.candidate(
            for: chip(key: "name:aaron sowry", text: "Aaron Sowry", names: ["Aaron Sowry"]))
        XCTAssertEqual(slack?.identities, ["Aaron Sowry"])
        XCTAssertEqual(slack?.emailAddresses, [])
        XCTAssertEqual(slack?.displayName, "Aaron Sowry")

        let mail = TimelinePersonMerge.candidate(
            for: chip(
                key: "addr:wilsj@cendio.se", text: "William Sjöblom <wilsj@cendio.se>",
                addresses: ["wilsj@cendio.se"], names: ["William Sjöblom"]))
        XCTAssertEqual(mail?.emailAddresses, ["wilsj@cendio.se"])
        XCTAssertEqual(
            mail?.identities, [],
            "an addressed participant needs no alias — the address is the key")
        XCTAssertEqual(mail?.displayName, "William Sjöblom")

        XCTAssertNil(
            TimelinePersonMerge.candidate(for: chip(key: "person:x", text: "x", resolved: true)),
            "a resolved chip has nothing left to declare")
        XCTAssertNil(
            TimelinePersonMerge.candidate(for: chip(key: "name:x", text: "x")),
            "a chip with no address and no name would write nothing")
    }

    func testMergeSuggestionsRankExactNameThenSameMailboxThenSharedTokens() {
        let entries = [
            entry("William Sjöblom", "/People/w.person", addresses: ["wilsj@cendio.com"]),
            entry("Wilma Jones", "/People/wj.person", addresses: ["wilma@example.com"]),
            entry("Peter Sjöblom", "/People/p.person", addresses: ["peter@cendio.com"]),
        ]
        let suggestions = TimelinePersonMerge.suggestions(
            for: chip(
                key: "addr:wilsj@cendio.se", text: "William Sjöblom <wilsj@cendio.se>",
                addresses: ["wilsj@cendio.se"], names: ["William Sjöblom"]),
            entries: entries)
        XCTAssertEqual(
            suggestions.map(\.displayName), ["William Sjöblom", "Peter Sjöblom"],
            "the exact name (and same mailbox at another domain) leads; a shared "
                + "surname still qualifies; an unrelated person is not offered")
        XCTAssertGreaterThan(suggestions[0].score, suggestions[1].score)
    }

    func testAnExactNameSuggestionIsDiacriticInsensitiveAndAnAliasAlsoMatches() {
        let entries = [
            entry("William Sjoblom", "/People/w.person"),
            entry("Bob Jones", "/People/b.person", identities: ["bobby"]),
        ]
        XCTAssertEqual(
            TimelinePersonMerge.suggestions(
                for: chip(key: "name:x", text: "William Sjöblom", names: ["William Sjöblom"]),
                entries: entries).first?.displayName,
            "William Sjoblom")
        XCTAssertEqual(
            TimelinePersonMerge.suggestions(
                for: chip(key: "name:bobby", text: "bobby", names: ["bobby"]),
                entries: entries).first?.displayName,
            "Bob Jones",
            "an identity someone already declared is itself an exact match")
    }

    func testAResolvedChipIsOfferedNoMergeAndAnUnknownNameNoSuggestions() {
        XCTAssertTrue(
            TimelinePersonMerge.suggestions(
                for: chip(key: "person:x", text: "Robert Henschel", resolved: true),
                entries: [entry("Robert Henschel", "/People/r.person")]).isEmpty)
        XCTAssertTrue(
            TimelinePersonMerge.suggestions(
                for: chip(key: "name:zzz", text: "Zzz Qqq", names: ["Zzz Qqq"]),
                entries: [entry("Robert Henschel", "/People/r.person")]).isEmpty,
            "nothing in common must produce an empty menu, not a random person")
    }

    // MARK: - Chip selected-state across a rebuild (`41 §12`)

    func testANewChipComesUpSelectedAndASurvivorKeepsItsState() {
        let chips = [(key: "addr:a", constituents: [String]()),
                     (key: "addr:new", constituents: [String]())]
        let carried = TimelineChipSelection.carriedDeselection(
            chips: chips, previousDeselected: ["addr:a"], previousKeys: ["addr:a"])
        XCTAssertEqual(carried, ["addr:a"])
    }

    func testAMergedChipIsSelectedIfAnyConstituentWas() {
        let merged = [(key: "person:file:///People/r.person",
                       constituents: ["addr:robert@iu.edu", "addr:robert@example.com"])]
        let previousKeys: Set<String> = ["addr:robert@iu.edu", "addr:robert@example.com"]

        XCTAssertTrue(
            TimelineChipSelection.carriedDeselection(
                chips: merged, previousDeselected: ["addr:robert@iu.edu"],
                previousKeys: previousKeys).isEmpty,
            "one constituent was still selected, so the merged chip is selected")
        XCTAssertEqual(
            TimelineChipSelection.carriedDeselection(
                chips: merged, previousDeselected: previousKeys, previousKeys: previousKeys),
            ["person:file:///People/r.person"],
            "both were deselected, so the merged chip stays deselected")
    }

    func testKnownKeysCoverBothTheChipAndItsConstituents() {
        XCTAssertEqual(
            TimelineChipSelection.knownKeys(chips: [(key: "person:x", constituents: ["addr:y"])]),
            ["person:x", "addr:y"])
    }

    // MARK: - The panel headings' Select all / Select none (`41 §3.2`)

    func testSelectAllClearsTheDeselectionAndSelectNoneDeselectsEveryShownChip() {
        let keys = ["addr:a", "addr:b", "person:c"]
        XCTAssertEqual(
            TimelineChipSelection.bulkDeselection(.selectAll, chipKeys: keys), [])
        XCTAssertEqual(
            TimelineChipSelection.bulkDeselection(.selectNone, chipKeys: keys), Set(keys))
    }

    func testABulkGestureOnAnEmptyPanelIsANoOp() {
        XCTAssertEqual(TimelineChipSelection.bulkDeselection(.selectAll, chipKeys: []), [])
        XCTAssertEqual(TimelineChipSelection.bulkDeselection(.selectNone, chipKeys: []), [])
    }

    func testAChipArrivingAfterSelectNoneStillComesUpSelected() {
        // Select None stores the keys it could see. A member draining in later
        // must be visible, which is `carriedDeselection`'s new-chip rule — the
        // two have to compose, since Select None writes the same state.
        let shown = ["addr:a", "addr:b"]
        let deselected = TimelineChipSelection.bulkDeselection(.selectNone, chipKeys: shown)
        let carried = TimelineChipSelection.carriedDeselection(
            chips: (shown + ["addr:new"]).map { (key: $0, constituents: [String]()) },
            previousDeselected: deselected,
            previousKeys: TimelineChipSelection.knownKeys(
                chips: shown.map { (key: $0, constituents: [String]()) }))
        XCTAssertEqual(carried, Set(shown))
    }

    // MARK: - The preview card's value grid (`41 §3.1`)

    func testPreviewRowsSkipInternalAndValuelessColumnsAndKeepDeclarationOrder() {
        let values: [String: DetailsValue] = [
            "msg.hidden": .text("thread-key"),
            "msg.subject": .text("Re: 2-3 slides?"),
            "msg.date": .date(date("2026-07-12T14:03:00Z")),
            "msg.size": .none,
        ]
        let rows = TimelinePreviewRows.rows(columns: providerColumns) { values[$0] ?? .none }
        XCTAssertEqual(rows.map(\.columnID), ["msg.subject", "msg.date"])
        XCTAssertEqual(rows.map(\.title), ["Subject", "Date"])
        XCTAssertEqual(rows[1].value, .date(date("2026-07-12T14:03:00Z")))
    }

    // MARK: - Harness

    private struct Harness {
        let ini: WPINIStore
        let handles: WPHandleRegistry
        let abstracts: WPAbstractObjectService
        let snapshots: WPSnapshotStore
        let shadows: WPShadowService
        let service: WPTagService
    }

    private func makeHarness() async throws -> Harness {
        let ini = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: ini)
        let active = WPActiveObjectTable()
        let manager = WPClassManager(
            handleRegistry: handles, activeObjects: active, store: ini)
        let abstracts = WPAbstractObjectService(
            store: ini, handleRegistry: handles, classManager: manager)
        let snapshots = WPSnapshotStore(store: ini)
        let creation = WPObjectCreationService(
            classManager: manager, handleRegistry: handles,
            abstractObjects: abstracts, providerResolver: { _ in nil })
        let shadows = WPShadowService(
            classManager: manager, creation: creation,
            abstractObjects: abstracts, snapshots: snapshots)
        let runtime = WPSRuntime(
            store: ini, handleRegistry: handles, classManager: manager,
            activeObjects: active, uriProviderResolver: { _ in nil },
            objectProviderResolver: { _ in nil })
        await manager.registerBuiltInShellClasses(
            store: ini,
            snapshots: snapshots,
            shadowState: { [weak shadows] handle in await shadows?.state(for: handle) })
        await manager.register(WPClassDescriptor(
            className: ShellClassName.tag,
            parentClassName: "WPAbstractFolder",
            providerID: shellProviderID,
            defaultCapabilities: [.open, .container],
            awaken: { identity, handle in
                guard case .abstract(let recordID) = identity,
                      let record = try await ini.abstractRecord(withID: recordID)
                else { throw WPSRuntimeError.invalidStoredIdentity }
                let state = try WPAbstractStateEnvelope.decode(
                    properties: record.properties, className: record.className)
                return WPTag(
                    recordID: recordID, title: state.title, handle: handle,
                    style: state.style, presentation: state.containerPresentation,
                    payload: try WPTagPayload.decode(state.providerPayload))
            }))
        await manager.register(WPClassDescriptor(
            className: messageClass, parentClassName: "WPTransient",
            providerID: "test.provider", defaultCapabilities: [.shadowable],
            classDisplayName: "Message",
            awaken: { identity, _ in throw ProviderError.unresolvable(identity.uri) }))
        return Harness(
            ini: ini, handles: handles, abstracts: abstracts, snapshots: snapshots,
            shadows: shadows,
            service: WPTagService(
                shadows: shadows, abstractObjects: abstracts, store: ini,
                handles: handles, runtime: runtime, classManager: manager,
                snapshots: snapshots))
    }

    private func makeTag(_ harness: Harness, title: String) async throws -> WPTag {
        let created = try await harness.abstracts.create(
            className: ShellClassName.tag,
            locationHandle: nil,
            state: WPAbstractStateEnvelope(
                title: title, providerPayload: try WPTagPayload().encoded()))
        return try XCTUnwrap(created as? WPTag)
    }

    /// A member whose target has **never** been resolved in this session:
    /// the shadow record is written straight to the store, so the awakened
    /// shadow comes back `.pending` with only whatever the snapshot store
    /// holds — the offline case the whole plan is built around.
    private func makeColdMember(
        _ harness: Harness, of object: StubObject, in tag: WPTag, snapshot: Bool
    ) async throws {
        let handle = try await harness.handles.mint(for: .transient(uri: object.uri))
        if snapshot { try await harness.snapshots.capture(object, handle: handle) }
        _ = try await harness.abstracts.create(
            className: "WPShadow",
            locationHandle: try XCTUnwrap(tag.handle),
            state: WPAbstractStateEnvelope(
                title: object.title,
                providerPayload: try WPShadowPayload(targetHandle: handle).encoded()))
    }
}
