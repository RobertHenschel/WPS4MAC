import Foundation
import XCTest
@testable import WPSKit

/// The shell half of `49-calendar-view.md`: the object and its payload
/// (slice 2), the pure layout engine (slice 3), and the event store (slice 4).
/// The provider deltas are covered beside their own providers, in
/// `GCalProviderTests` / `ExchProviderTests`.

// MARK: - Slice 2: the object and its payload

final class CalendarViewObjectTests: XCTestCase {
    private func view(template: Bool, payload: WPCalendarViewPayload = .init()) -> WPCalendarView {
        WPCalendarView(
            recordID: "cal-1", title: "My Day", handle: nil,
            style: template ? [.template] : [], presentation: nil, payload: payload)
    }

    func testCapabilitiesMatchTheSavedSearchSetAndTheTemplateBranchDropsRenameAndDelete() {
        let ordinary = view(template: false)
        XCTAssertEqual(ordinary.className, "WPCalendarView")
        XCTAssertEqual(ordinary.providerID, "org.wps.shell")
        XCTAssertTrue(ordinary.capabilities.isSuperset(of: [
            .open, .container, .refresh, .rename, .delete, .shadowable, .properties,
        ]))
        XCTAssertFalse(ordinary.capabilities.contains(.template))

        let template = view(template: true)
        XCTAssertTrue(template.capabilities.contains(.template))
        XCTAssertFalse(template.capabilities.contains(.rename))
        XCTAssertFalse(template.capabilities.contains(.delete))
        // Still openable and still a container: tearing one off requires
        // dragging it, and the Templates folder lists it as a folder.
        XCTAssertTrue(template.capabilities.contains(.open))
        XCTAssertTrue(template.capabilities.contains(.container))
    }

    /// Owner decision 2: the agenda **is** the object, so the pane is the class
    /// default — and the persisted spelling is what `ContainerViewMode` round
    /// trips, since that string is what lands in `FolderEA.viewMode`.
    func testTheAgendaIsTheClassDefaultViewAndItsPersistedSpellingRoundTrips() {
        XCTAssertEqual(view(template: false).defaultViewMode, .pane("shell.calendar"))
        XCTAssertEqual(CalendarPaneRouting.paneID, "shell.calendar")
        XCTAssertEqual(
            ContainerViewMode(rawValue: ContainerViewMode.pane("shell.calendar").rawValue),
            .pane("shell.calendar"))
    }

    /// `41 §14.3`'s rule, applied: the routing decision is a pure function, so
    /// "offered for exactly a non-template Calendar View" is testable without
    /// `ShellObjectProvider`.
    func testThePaneIsOfferedForACalendarViewAndRefusedForItsTemplateAndEveryOtherContainer() {
        XCTAssertTrue(CalendarPaneRouting.offersCalendarView(for: view(template: false)))
        XCTAssertFalse(
            CalendarPaneRouting.offersCalendarView(for: view(template: true)),
            "a template has no selection and could only ever show an empty grid")

        // Every other shell container must be refused — a Calendar View pane on
        // a tag would be nonsense — and the Timeline's own rule is the mirror,
        // so the two panes can never both answer for one container.
        let tag = WPTag(
            recordID: "tag-1", title: "Purdue", handle: nil, style: [], presentation: nil,
            payload: WPTagPayload())
        let group = WPTagGroup(
            tagRecordID: "tag-1", memberClassName: "WPIMAPMessage", displayName: "Messages",
            count: 3, tag: tag)
        XCTAssertFalse(CalendarPaneRouting.offersCalendarView(for: tag))
        XCTAssertFalse(CalendarPaneRouting.offersCalendarView(for: group))
        XCTAssertFalse(TimelinePaneRouting.offersTimeline(for: view(template: false)))
    }

    func testAFreshPayloadIsEmptyAndRoundTrips() throws {
        let fresh = WPCalendarViewPayload()
        XCTAssertEqual(fresh.schemaVersion, 1)
        XCTAssertTrue(fresh.calendars.isEmpty, "a torn-off view starts curated-empty (`49 §4.1`)")
        XCTAssertEqual(try WPCalendarViewPayload.decode(try fresh.encoded()), fresh)

        var populated = fresh
        populated.select(
            providerID: "org.wps.provider.gcal", accountRecordID: "acct-1",
            calendarID: "primary", name: "Calendar")
        let decoded = try WPCalendarViewPayload.decode(try populated.encoded())
        XCTAssertEqual(decoded, populated)
        XCTAssertEqual(decoded.calendars.first?.name, "Calendar")
    }

    /// ADR-0089: this payload is reached through a lenient decode, so a blob
    /// written by an older build (no `calendars` key) and one written by a *newer*
    /// build (an extra key) must both decode.
    func testALenientDecodeToleratesAMissingKeyAnExtraKeyAndDropsAnUnaddressableRow() throws {
        let older: [String: Any] = ["schemaVersion": 1]
        let olderData = try PropertyListSerialization.data(
            fromPropertyList: older, format: .binary, options: 0)
        XCTAssertEqual(try WPCalendarViewPayload.decode(olderData).calendars, [])

        let newer: [String: Any] = [
            "schemaVersion": 1,
            "somethingAddedLater": "ignored",
            "calendars": [
                // Complete.
                [
                    "providerID": "org.wps.provider.exch", "accountRecordID": "acct-2",
                    "calendarID": "main", "name": "Calendar", "colorHex": "#123456",
                ],
                // No colour and no name: still addressable, so it survives.
                ["accountRecordID": "acct-2", "calendarID": "holidays"],
                // Names no calendar, so it addresses nothing and is dropped
                // rather than poisoning the whole selection.
                ["providerID": "org.wps.provider.exch", "name": "Orphan"],
            ],
        ]
        let newerData = try PropertyListSerialization.data(
            fromPropertyList: newer, format: .binary, options: 0)
        let decoded = try WPCalendarViewPayload.decode(newerData)
        XCTAssertEqual(decoded.calendars.map(\.calendarID), ["main", "holidays"])
        XCTAssertEqual(decoded.calendars.first?.colorHex, "#123456")
        XCTAssertNil(decoded.calendars.last?.colorHex)
        XCTAssertEqual(decoded.calendars.last?.name, "")

        // A version from the future is refused outright, not silently truncated.
        let future = try PropertyListSerialization.data(
            fromPropertyList: ["schemaVersion": 99], format: .binary, options: 0)
        XCTAssertThrowsError(try WPCalendarViewPayload.decode(future))
    }

    /// The inclusion list's write path: selecting assigns a colour immediately so
    /// the well is never empty, re-selecting refreshes the name without
    /// disturbing the colour, and deselecting removes exactly one entry.
    func testSelectingAssignsADistinctColourAndReselectingKeepsIt() {
        var payload = WPCalendarViewPayload()
        payload.select(
            providerID: "p", accountRecordID: "a", calendarID: "one", name: "One")
        payload.select(
            providerID: "p", accountRecordID: "a", calendarID: "two", name: "Two")
        let colors = payload.calendars.compactMap(\.colorHex)
        XCTAssertEqual(colors.count, 2)
        XCTAssertNotEqual(colors[0], colors[1], "two checked in a row must not collide")
        XCTAssertEqual(colors[0], CalendarViewPalette.hexes[0])
        XCTAssertEqual(colors[1], CalendarViewPalette.hexes[1])

        let key = CalendarSelectionKey(accountRecordID: "a", calendarID: "one")
        XCTAssertTrue(payload.isSelected(key))
        payload.select(providerID: "p", accountRecordID: "a", calendarID: "one", name: "Renamed")
        XCTAssertEqual(payload.calendars.count, 2, "re-selecting does not duplicate")
        XCTAssertEqual(payload.calendars.first?.name, "Renamed")
        XCTAssertEqual(payload.calendars.first?.colorHex, colors[0], "the colour survives")

        payload.setColorHex("#ABCDEF", for: key)
        XCTAssertEqual(payload.calendars.first?.colorHex, "#ABCDEF")

        payload.deselect(key)
        XCTAssertFalse(payload.isSelected(key))
        XCTAssertEqual(payload.calendars.map(\.calendarID), ["two"])
        XCTAssertEqual(payload.calendars(ofAccount: "a").map(\.calendarID), ["two"])
        XCTAssertEqual(payload.calendars(ofAccount: "other"), [])
        XCTAssertEqual(
            payload.knownColorHex(for: key), "#ABCDEF",
            "deselecting drops the entry but remembers the colour")
    }

    /// The owner-reported defect (2026-08-04): checking and unchecking a calendar
    /// in the notebook repainted it. A colour is a property of the *calendar*, not
    /// of the current selection, so a full toggle cycle — including one the owner
    /// had recoloured by hand — must be a visual no-op.
    func testCheckingAndUncheckingACalendarNeverChangesItsColour() {
        let keys = ["one", "two", "three"].map {
            CalendarSelectionKey(accountRecordID: "a", calendarID: $0)
        }
        var payload = WPCalendarViewPayload()

        // What the picker shows before anything is checked.
        let shown = CalendarViewPalette.assignedColors(for: keys, payload: payload)
        XCTAssertEqual(Set(shown.values).count, 3, "three unchecked calendars, three colours")

        // Checking stores exactly what was on screen…
        for key in keys {
            payload.select(
                providerID: "p", accountRecordID: key.accountRecordID,
                calendarID: key.calendarID, name: key.calendarID, colorHex: shown[key])
        }
        XCTAssertEqual(CalendarViewPalette.assignedColors(for: keys, payload: payload), shown)

        // …and the owner's own choice overrides it, for good.
        payload.setColorHex("#ABCDEF", for: keys[1])
        var expected = shown
        expected[keys[1]] = "#ABCDEF"
        XCTAssertEqual(CalendarViewPalette.assignedColors(for: keys, payload: payload), expected)

        // A payload written before `colorMemory` existed still keeps its colours
        // through their first uncheck: `deselect` captures what it is dropping
        // rather than trusting `select` to have recorded it.
        var legacy = WPCalendarViewPayload(calendars: payload.calendars)
        XCTAssertTrue(legacy.colorMemory.isEmpty)
        legacy.deselect(keys[1])
        XCTAssertEqual(legacy.knownColorHex(for: keys[1]), "#ABCDEF")

        // Unchecking every calendar leaves the picker looking identical…
        for key in keys { payload.deselect(key) }
        XCTAssertTrue(payload.calendars.isEmpty)
        XCTAssertEqual(CalendarViewPalette.assignedColors(for: keys, payload: payload), expected)

        // …and re-checking restores each one, hand-picked colour included.
        for key in keys {
            let hex = CalendarViewPalette.assignedColors(for: keys, payload: payload)[key]
            payload.select(
                providerID: "p", accountRecordID: key.accountRecordID,
                calendarID: key.calendarID, name: key.calendarID, colorHex: hex)
        }
        XCTAssertEqual(CalendarViewPalette.assignedColors(for: keys, payload: payload), expected)
        XCTAssertEqual(
            payload.calendars.first { $0.key == keys[1] }?.colorHex, "#ABCDEF",
            "a hand-picked colour survives the whole cycle")
    }

    /// The assignment spans every account at once — two calendars on different
    /// accounts colliding is exactly what the palette exists to prevent — and a
    /// calendar that is selected but *unlisted* (its account is signed out) keeps
    /// its colour rather than having it handed to a listed one behind its back.
    func testTheAssignmentSpansAccountsAndAnUnlistedSelectionKeepsItsColour() {
        let listed = [
            CalendarSelectionKey(accountRecordID: "a", calendarID: "one"),
            CalendarSelectionKey(accountRecordID: "b", calendarID: "one"),
        ]
        var payload = WPCalendarViewPayload()
        // Selected, but its account's listing failed, so it is not among `listed`.
        payload.select(
            providerID: "p", accountRecordID: "c", calendarID: "hidden", name: "Hidden",
            colorHex: CalendarViewPalette.hexes[0])

        let colors = CalendarViewPalette.assignedColors(for: listed, payload: payload)
        XCTAssertEqual(Set(colors.values).count, 2, "same calendar id, different accounts")
        XCTAssertFalse(
            colors.values.contains(CalendarViewPalette.hexes[0]),
            "the unlisted selection's colour is still taken")

        // Beyond the palette it wraps — visibly, which is the honest failure.
        let many = (0..<12).map { CalendarSelectionKey(accountRecordID: "a", calendarID: "c\($0)") }
        let wrapped = CalendarViewPalette.assignedColors(for: many, payload: WPCalendarViewPayload())
        XCTAssertEqual(wrapped.count, 12)
        XCTAssertEqual(Set(wrapped.values).count, CalendarViewPalette.hexes.count)
    }

    /// A selection whose colour is a hole must still paint, and must paint the
    /// **same** colour on every launch — which is why the fallback is a
    /// hand-rolled FNV-1a and not `hashValue` (Swift seeds `Hasher` per process).
    func testTheFallbackColourIsStableAndGarbageHexFallsBackRatherThanPaintingBlack() {
        let key = CalendarSelectionKey(accountRecordID: "acct-1", calendarID: "primary")
        let first = CalendarViewPalette.fallbackColorHex(for: key)
        XCTAssertEqual(first, CalendarViewPalette.fallbackColorHex(for: key))
        XCTAssertTrue(CalendarViewPalette.hexes.contains(first))
        // A different calendar on the same account is a different key.
        XCTAssertNotEqual(
            key,
            CalendarSelectionKey(accountRecordID: "acct-1", calendarID: "other"))
        // The separator matters: without it ("a"+"bc") and ("ab"+"c") collide.
        XCTAssertNotEqual(
            CalendarViewPalette.fallbackColorHex(
                for: CalendarSelectionKey(accountRecordID: "a", calendarID: "bc")),
            CalendarViewPalette.fallbackColorHex(
                for: CalendarSelectionKey(accountRecordID: "ab", calendarID: "c")))

        var selection = WPCalendarViewPayload.SelectedCalendar(
            providerID: "p", accountRecordID: "acct-1", calendarID: "primary", name: "Calendar")
        XCTAssertNil(selection.colorHex)
        XCTAssertEqual(
            CalendarViewPalette.hex(CalendarViewPalette.color(for: selection)), first,
            "a nil colour resolves to the deterministic palette entry")
        selection.colorHex = "not a colour"
        XCTAssertEqual(
            CalendarViewPalette.hex(CalendarViewPalette.color(for: selection)), first,
            "garbage falls back rather than painting black")
    }

    func testHexParsingAndFormattingRoundTripAndAcceptBothSpellings() {
        XCTAssertEqual(CalendarViewPalette.hex(WPSColor(hex: 0x28_69_C8)), "#2869C8")
        XCTAssertEqual(CalendarViewPalette.parse("#2869C8"), WPSColor(hex: 0x28_69_C8))
        XCTAssertEqual(CalendarViewPalette.parse("2869c8"), WPSColor(hex: 0x28_69_C8))
        XCTAssertEqual(CalendarViewPalette.parse("  #2869C8 "), WPSColor(hex: 0x28_69_C8))
        for hex in [nil, "", "#12345", "#1234567", "#GGGGGG", "blue"] as [String?] {
            XCTAssertNil(CalendarViewPalette.parse(hex), "\(hex ?? "nil") is not a colour")
        }
        // Every palette entry must itself parse — a typo here would silently
        // hand a calendar the fallback instead of the colour it was assigned.
        for hex in CalendarViewPalette.hexes {
            XCTAssertNotNil(CalendarViewPalette.parse(hex), hex)
        }
        XCTAssertEqual(
            Set(CalendarViewPalette.hexes).count, CalendarViewPalette.hexes.count,
            "a duplicated palette entry would make two calendars collide")
    }

    /// The label colour is **computed**, not chosen (`49 §7.2`), and every palette
    /// entry must clear WCAG 4.5:1 against whichever of black/white it picks —
    /// otherwise events are unreadable rather than merely ugly.
    func testLabelContrastPicksWhiteOnSaturatedBlackOnPaleAndClears45ForEveryPaletteEntry() {
        let blue = try! XCTUnwrap(CalendarViewPalette.parse("#2869C8"))
        let lime = try! XCTUnwrap(CalendarViewPalette.parse("#8FBF3F"))
        XCTAssertEqual(CalendarViewPalette.labelColor(on: blue), WPSColor(red: 1, green: 1, blue: 1))
        XCTAssertEqual(CalendarViewPalette.labelColor(on: lime), WPSColor(red: 0, green: 0, blue: 0))

        for hex in CalendarViewPalette.hexes {
            let fill = try! XCTUnwrap(CalendarViewPalette.parse(hex))
            let label = CalendarViewPalette.labelColor(on: fill)
            let a = fill.relativeLuminance
            let b = label.relativeLuminance
            let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            XCTAssertGreaterThan(ratio, 4.5, "\(hex) is unreadable at \(ratio)")
        }
    }
}

// MARK: - Slice 3: the layout engine

/// A fixed day in a fixed zone, so nothing here depends on when or where the
/// suite runs. `private` at file scope per the `nilIfBlank` collision lesson —
/// `WPSTests` is one module.
private enum CalendarFixture {
    static let zone = TimeZone(identifier: "America/New_York")!

    /// Midnight local on 2026-08-04 (the reference picture's Tuesday).
    static var dayStart: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(
            timeZone: zone, year: 2026, month: 8, day: 4, hour: 0, minute: 0))!
    }

    static var day: DateInterval {
        DateInterval(start: dayStart, end: dayStart.addingTimeInterval(86_400))
    }

    /// Minutes after local midnight.
    static func at(_ hour: Int, _ minute: Int = 0) -> Date {
        dayStart.addingTimeInterval(Double(hour * 60 + minute) * 60)
    }

    static func event(
        _ title: String, from: Date, to: Date, allDay: Bool = false,
        calendar: String = "Calendar", account: String = "Google",
        calendarID: String = "primary", accountRecordID: String = "acct-1"
    ) -> CalendarDayEvent {
        CalendarDayEvent(
            uri: ObjectURI("gcal://acct-1/primary/event/\(title)"),
            title: title, calendarName: calendar, accountTitle: account,
            start: from, end: to, isAllDay: allDay, colorHex: "#2869C8",
            key: CalendarSelectionKey(
                accountRecordID: accountRecordID, calendarID: calendarID))
    }
}

final class CalendarDayLayoutTests: XCTestCase {
    private func layout(
        _ events: [CalendarDayEvent], now: Date? = nil
    ) -> CalendarDayLayoutResult {
        CalendarDayLayout.layout(events: events, day: CalendarFixture.day, now: now)
    }

    private func block(
        _ result: CalendarDayLayoutResult, _ title: String
    ) -> CalendarTimedBlock? {
        result.timed.first { $0.event.title == title }
    }

    // MARK: The scale

    func testMinutesAreMeasuredFromTheDaysStartOverAFull24HourBody() {
        let result = layout([
            CalendarFixture.event("Early", from: CalendarFixture.at(4, 30), to: CalendarFixture.at(5)),
            CalendarFixture.event("Late", from: CalendarFixture.at(22), to: CalendarFixture.at(23)),
        ])
        XCTAssertEqual(CalendarDayLayout.minutesPerDay, 1440)
        XCTAssertEqual(block(result, "Early")?.minuteStart, 4 * 60 + 30)
        XCTAssertEqual(block(result, "Early")?.minuteEnd, 5 * 60)
        XCTAssertEqual(block(result, "Late")?.minuteStart, 22 * 60)
        // A 04:30 flight and a 22:00 call both exist: the body is the whole day,
        // not the reference picture's 05:00–20:00 window.
        XCTAssertEqual(result.timed.count, 2)
    }

    // MARK: Overlap — the half-open rule

    /// The rule that decides whether the view looks broken: back-to-back meetings
    /// are the normal case, so they stack, they do not split into columns.
    func testBackToBackMeetingsDoNotOverlapAndBothKeepTheFullWidth() {
        let result = layout([
            CalendarFixture.event("First", from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
            CalendarFixture.event("Second", from: CalendarFixture.at(10), to: CalendarFixture.at(11)),
        ])
        XCTAssertEqual(result.timed.map(\.widthFraction), [1, 1])
        XCTAssertEqual(result.timed.map(\.columnFraction), [0, 0])
    }

    func testTwoConcurrentMeetingsSplitInHalfSideBySide() {
        let result = layout([
            CalendarFixture.event("Follow up", from: CalendarFixture.at(8), to: CalendarFixture.at(9)),
            CalendarFixture.event("Azure Cu", from: CalendarFixture.at(8, 30), to: CalendarFixture.at(9, 30)),
        ])
        XCTAssertEqual(block(result, "Follow up")?.widthFraction, 0.5)
        XCTAssertEqual(block(result, "Follow up")?.columnFraction, 0)
        XCTAssertEqual(block(result, "Azure Cu")?.widthFraction, 0.5)
        XCTAssertEqual(block(result, "Azure Cu")?.columnFraction, 0.5)
    }

    /// Three genuinely concurrent events take three columns.
    func testThreeConcurrentEventsEachTakeAThirdOfTheWidth() {
        let result = layout([
            CalendarFixture.event("A", from: CalendarFixture.at(9), to: CalendarFixture.at(11)),
            CalendarFixture.event("B", from: CalendarFixture.at(9, 30), to: CalendarFixture.at(10, 30)),
            CalendarFixture.event("C", from: CalendarFixture.at(10), to: CalendarFixture.at(10, 15)),
        ])
        XCTAssertEqual(Set(result.timed.map(\.columnFraction)).count, 3)
        for laid in result.timed {
            XCTAssertEqual(laid.widthFraction, 1.0 / 3.0, accuracy: 0.0001, laid.event.title)
        }
    }

    /// A chain where A–B overlap and B–C overlap but A–C do not: the cluster is
    /// transitive (so B never shares a column with either), yet A and C **do**
    /// share one, because a column is reusable the moment its occupant has ended.
    /// Two concurrent events at any instant means two columns, not three — which
    /// is what a real calendar does with a 9–10, a 9:30–10:30 and a 10:15–11.
    func testATransitiveChainStaysOneClusterButReusesTheColumnAFinishedEventVacated() {
        let result = layout([
            CalendarFixture.event("A", from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
            CalendarFixture.event("B", from: CalendarFixture.at(9, 30), to: CalendarFixture.at(10, 30)),
            CalendarFixture.event("C", from: CalendarFixture.at(10, 15), to: CalendarFixture.at(11)),
        ])
        let a = try! XCTUnwrap(block(result, "A"))
        let b = try! XCTUnwrap(block(result, "B"))
        let c = try! XCTUnwrap(block(result, "C"))
        XCTAssertEqual(Set(result.timed.map(\.columnFraction)).count, 2, "two at once, two columns")
        XCTAssertFalse(CalendarDayLayout.overlaps(a, c))
        XCTAssertEqual(a.columnFraction, c.columnFraction, "C reuses the column A vacated")
        XCTAssertNotEqual(b.columnFraction, a.columnFraction)
        XCTAssertEqual(a.widthFraction, 0.5)
        XCTAssertEqual(b.widthFraction, 0.5)
    }

    /// `49 §9.2` step 4: a lone event beside a pair must take the freed width
    /// back rather than render at one-third.
    func testALoneEventInsideAClusterExpandsRightIntoTheColumnsItCanReach() {
        // A and B are concurrent; C runs long past both; D starts after A/B end
        // and is only blocked by C. D must expand across A/B's freed column.
        let result = layout([
            CalendarFixture.event("A", from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
            CalendarFixture.event("B", from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
            CalendarFixture.event("C", from: CalendarFixture.at(9, 30), to: CalendarFixture.at(12)),
            CalendarFixture.event("D", from: CalendarFixture.at(11), to: CalendarFixture.at(12)),
        ])
        let d = try! XCTUnwrap(block(result, "D"))
        XCTAssertEqual(d.widthFraction, 2.0 / 3.0, accuracy: 0.0001,
                       "D expands into the column A/B vacated, and stops at C")
        XCTAssertEqual(d.columnFraction, 0, accuracy: 0.0001)
        // C is still one third and must not have been widened over D.
        let c = try! XCTUnwrap(block(result, "C"))
        XCTAssertEqual(c.widthFraction, 1.0 / 3.0, accuracy: 0.0001)
        // No two overlapping blocks may share horizontal space.
        for first in result.timed {
            for second in result.timed where first.event.title < second.event.title {
                guard CalendarDayLayout.overlaps(first, second) else { continue }
                let firstEnd = first.columnFraction + first.widthFraction
                let secondEnd = second.columnFraction + second.widthFraction
                XCTAssertTrue(
                    firstEnd <= second.columnFraction + 0.0001
                        || secondEnd <= first.columnFraction + 0.0001,
                    "\(first.event.title) and \(second.event.title) overlap in both axes")
            }
        }
    }

    func testALoneEventOutsideAnyClusterKeepsTheWholeWidth() {
        let result = layout([
            CalendarFixture.event("Pair A", from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
            CalendarFixture.event("Pair B", from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
            CalendarFixture.event("Alone", from: CalendarFixture.at(13), to: CalendarFixture.at(14)),
        ])
        XCTAssertEqual(block(result, "Alone")?.widthFraction, 1)
        XCTAssertEqual(block(result, "Alone")?.columnFraction, 0)
        XCTAssertEqual(block(result, "Pair A")?.widthFraction, 0.5)
    }

    /// The layout must be a pure function of its input, or the blocks would
    /// shuffle columns between two refreshes of the same day.
    func testTheSameEventsInAnyOrderProduceTheSameLayout() {
        let events = [
            CalendarFixture.event("A", from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
            CalendarFixture.event("B", from: CalendarFixture.at(9), to: CalendarFixture.at(11)),
            CalendarFixture.event("C", from: CalendarFixture.at(9, 30), to: CalendarFixture.at(10)),
        ]
        let forward = layout(events)
        let backward = layout(events.reversed())
        XCTAssertEqual(forward, backward)
    }

    // MARK: The all-day band (`49 §9.3`)

    /// The make-or-break detail: an all-day event must never enter the grid,
    /// where it would be a 24-hour block that swallows the whole column.
    func testAnAllDayEventGoesInTheBandAndNeverIntoTheGrid() {
        let result = layout([
            CalendarFixture.event(
                "Lena Soccer Camp", from: CalendarFixture.dayStart,
                to: CalendarFixture.dayStart.addingTimeInterval(86_400), allDay: true),
            CalendarFixture.event("Standup", from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
        ])
        XCTAssertEqual(result.allDay.map(\.event.title), ["Lena Soccer Camp"])
        XCTAssertEqual(result.allDayRows, 1)
        XCTAssertEqual(result.timed.map(\.event.title), ["Standup"],
                       "the band's event is absent from the grid")
    }

    /// A *timed* event that happens to span the whole day is the same failure
    /// mode, so it is banded too.
    func testATimedEventCoveringTheWholeDayIsBandedRatherThanDrawnFullHeight() {
        let result = layout([
            CalendarFixture.event(
                "On call", from: CalendarFixture.dayStart,
                to: CalendarFixture.dayStart.addingTimeInterval(86_400)),
        ])
        XCTAssertEqual(result.allDay.map(\.event.title), ["On call"])
        XCTAssertTrue(result.timed.isEmpty)
    }

    func testTheBandCollapsesToZeroRowsOnADayWithNoneAndCountsItsOverflow() {
        let bare = layout([
            CalendarFixture.event("Standup", from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
        ])
        XCTAssertEqual(bare.allDayRows, 0)
        XCTAssertEqual(bare.allDayOverflow, 0)
        XCTAssertTrue(bare.allDay.isEmpty)

        let many = (1...6).map { index in
            CalendarFixture.event(
                "Holiday \(index)", from: CalendarFixture.dayStart,
                to: CalendarFixture.dayStart.addingTimeInterval(86_400), allDay: true)
        }
        let crowded = layout(many)
        XCTAssertEqual(crowded.allDayRows, CalendarDayLayout.maximumAllDayRows)
        XCTAssertEqual(crowded.allDay.map(\.row), [0, 1, 2])
        XCTAssertEqual(crowded.allDayOverflow, 3, "the rest are counted, never dropped silently")
    }

    // MARK: Clipping (`49 §9.4`)

    func testAnEventSpanningMidnightIsClippedToTheDayOnEitherSideAndNeverDropped() {
        let result = layout([
            CalendarFixture.event(
                "Overnight flight", from: CalendarFixture.at(-3), to: CalendarFixture.at(6)),
            CalendarFixture.event(
                "Late call", from: CalendarFixture.at(23), to: CalendarFixture.at(25)),
        ])
        let flight = try! XCTUnwrap(block(result, "Overnight flight"))
        XCTAssertEqual(flight.minuteStart, 0, "clipped to the day's start, not negative")
        XCTAssertEqual(flight.minuteEnd, 6 * 60)
        XCTAssertTrue(flight.isClippedAtStart)
        XCTAssertFalse(flight.isClippedAtEnd)

        let call = try! XCTUnwrap(block(result, "Late call"))
        XCTAssertEqual(call.minuteStart, 23 * 60)
        XCTAssertEqual(call.minuteEnd, CalendarDayLayout.minutesPerDay,
                       "clipped to midnight, not past the grid")
        XCTAssertFalse(call.isClippedAtStart)
        XCTAssertTrue(call.isClippedAtEnd)
    }

    func testAnEventWhollyOutsideTheDayIsNotLaidOutAtMidnight() {
        let result = layout([
            CalendarFixture.event(
                "Yesterday", from: CalendarFixture.at(-5), to: CalendarFixture.at(-4)),
            CalendarFixture.event(
                "Tomorrow", from: CalendarFixture.at(26), to: CalendarFixture.at(27)),
        ])
        XCTAssertTrue(result.timed.isEmpty, "a non-overlapping event is not a midnight sliver")
        XCTAssertTrue(result.allDay.isEmpty)
    }

    // MARK: Degenerate input

    /// A zero-length event is degenerate data: it gets a one-minute extent so it
    /// sits *beside* the meeting containing it rather than on top of it, and its
    /// visibility comes from the drawn rect's point floor.
    func testAZeroLengthEventGetsAOneMinuteExtentAndPacksBesideTheMeetingItSitsIn() {
        let result = layout([
            CalendarFixture.event("Reminder", from: CalendarFixture.at(10), to: CalendarFixture.at(10)),
            CalendarFixture.event("Next", from: CalendarFixture.at(10), to: CalendarFixture.at(11)),
        ])
        let reminder = try! XCTUnwrap(block(result, "Reminder"))
        XCTAssertEqual(reminder.minuteStart, 600)
        XCTAssertEqual(reminder.minuteEnd, 601, "one minute, not the 15-minute block floor")
        XCTAssertEqual(reminder.widthFraction, 0.5, "beside the meeting, never over it")
        XCTAssertEqual(block(result, "Next")?.widthFraction, 0.5)

        let extent = CalendarDayLayout.verticalExtent(of: reminder, gridHeight: 1440)
        XCTAssertEqual(extent.height, CalendarDayLayout.minimumBlockHeight)
        XCTAssertEqual(extent.y, 600)
    }

    /// The guarantee the one-minute normalization must not have weakened: a real
    /// short event keeps its real extent, so it does not falsely overlap the event
    /// that begins the moment it ends.
    func testAFiveMinuteEventKeepsFiveMinutesAndDoesNotCollideWithWhatFollowsIt() {
        let result = layout([
            CalendarFixture.event("Standup", from: CalendarFixture.at(9), to: CalendarFixture.at(9, 5)),
            CalendarFixture.event("Review", from: CalendarFixture.at(9, 5), to: CalendarFixture.at(10)),
        ])
        XCTAssertEqual(block(result, "Standup")?.minuteEnd, 9 * 60 + 5)
        XCTAssertEqual(result.timed.map(\.widthFraction), [1, 1], "back-to-back, so no split")
    }

    func testAnInvertedEventDoesNotProduceANegativeExtent() {
        let result = layout([
            CalendarFixture.event("Backwards", from: CalendarFixture.at(11), to: CalendarFixture.at(10)),
        ])
        let block = try! XCTUnwrap(block(result, "Backwards"))
        XCTAssertGreaterThanOrEqual(block.minuteEnd, block.minuteStart)
        let extent = CalendarDayLayout.verticalExtent(of: block, gridHeight: 1440)
        XCTAssertGreaterThan(extent.height, 0)
    }

    /// A 15-minute event must stay clickable, and a block at the very bottom of
    /// the day must keep its floor without overflowing the grid.
    func testTheVerticalExtentAppliesAPointFloorAndKeepsTheLastBlockInsideTheGrid() {
        let short = layout([
            CalendarFixture.event("Quarter", from: CalendarFixture.at(9), to: CalendarFixture.at(9, 15)),
        ])
        // 200 pt for a whole day makes 15 minutes about 2 pt without the floor.
        let extent = CalendarDayLayout.verticalExtent(
            of: try! XCTUnwrap(short.timed.first), gridHeight: 200)
        XCTAssertEqual(extent.height, CalendarDayLayout.minimumBlockHeight)

        let last = layout([
            CalendarFixture.event("Midnight", from: CalendarFixture.at(23, 55), to: CalendarFixture.at(24)),
        ])
        let bottom = CalendarDayLayout.verticalExtent(
            of: try! XCTUnwrap(last.timed.first), gridHeight: 200)
        XCTAssertLessThanOrEqual(bottom.y + bottom.height, 200.0001,
                                 "nudged up rather than overflowing the grid")

        // A tall block is measured, not floored.
        let tall = layout([
            CalendarFixture.event("All morning", from: CalendarFixture.at(8), to: CalendarFixture.at(12)),
        ])
        let measured = CalendarDayLayout.verticalExtent(
            of: try! XCTUnwrap(tall.timed.first), gridHeight: 1440)
        XCTAssertEqual(measured.y, 480)
        XCTAssertEqual(measured.height, 240)
    }

    // MARK: The now line and auto-scroll

    func testTheNowLineSitsAtTheCurrentMinuteAndIsAbsentOnAnyOtherDay() {
        let today = layout([], now: CalendarFixture.at(7, 42))
        XCTAssertEqual(today.nowMinute, 7 * 60 + 42)

        XCTAssertNil(layout([], now: CalendarFixture.at(-1)).nowMinute)
        XCTAssertNil(layout([], now: CalendarFixture.at(25)).nowMinute)
        XCTAssertNil(layout([]).nowMinute, "no instant, no line — never one pinned to an edge")
        // Exactly midnight is inside the day; exactly the next midnight is not.
        XCTAssertEqual(layout([], now: CalendarFixture.dayStart).nowMinute, 0)
        XCTAssertNil(layout([], now: CalendarFixture.at(24)).nowMinute)
    }

    func testTheViewScrollsToOneHourBeforeTheFirstEventOrEightOClockWhenThereIsNone() {
        let morning = layout([
            CalendarFixture.event("Sync", from: CalendarFixture.at(7), to: CalendarFixture.at(8)),
            CalendarFixture.event("Later", from: CalendarFixture.at(15), to: CalendarFixture.at(16)),
        ])
        XCTAssertEqual(morning.suggestedScrollMinute, 6 * 60)

        XCTAssertEqual(layout([]).suggestedScrollMinute, CalendarDayLayout.defaultScrollMinute)
        XCTAssertEqual(CalendarDayLayout.defaultScrollMinute, 8 * 60)

        // An all-day-only day has no timed event to anchor on.
        let bandOnly = layout([
            CalendarFixture.event(
                "Holiday", from: CalendarFixture.dayStart,
                to: CalendarFixture.dayStart.addingTimeInterval(86_400), allDay: true),
        ])
        XCTAssertEqual(bandOnly.suggestedScrollMinute, CalendarDayLayout.defaultScrollMinute)

        // A 00:30 event cannot scroll to -30.
        let earlyBird = layout([
            CalendarFixture.event("Red eye", from: CalendarFixture.at(0, 30), to: CalendarFixture.at(1)),
        ])
        XCTAssertEqual(earlyBird.suggestedScrollMinute, 0)
    }

    // MARK: The four states (`49 §11`)

    /// Three different empty grids are three different strings. Silence is the bug.
    func testEveryEmptyStateHasItsOwnAnswerAndNoneIsSilent() {
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 0, accountCount: 0, eventCount: 0,
                failureCount: 0, hasCachedContent: false),
            .noAccounts)
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 0, accountCount: 2, eventCount: 0,
                failureCount: 0, hasCachedContent: false),
            .nothingSelected)
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 3, accountCount: 2, eventCount: 0,
                failureCount: 0, hasCachedContent: false),
            .events(count: 0, dayCount: 1))
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 3, accountCount: 2, eventCount: 2,
                failureCount: 1, hasCachedContent: false),
            .events(count: 2, dayCount: 1), "one failed account never hides the one that answered")
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 3, accountCount: 2, eventCount: 0,
                failureCount: 2, hasCachedContent: false),
            .allAccountsFailed)
        // With cached events on screen the honest answer is the events plus the
        // footer rows, not a blanked grid.
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 3, accountCount: 2, eventCount: 4,
                failureCount: 2, hasCachedContent: true),
            .events(count: 4, dayCount: 1))

        XCTAssertNotNil(CalendarDayStatus.nothingSelected.message)
        XCTAssertNotNil(CalendarDayStatus.noAccounts.message)
        XCTAssertNotNil(CalendarDayStatus.allAccountsFailed.message)
        XCTAssertNotNil(CalendarDayStatus.events(count: 0, dayCount: 1).message)
        XCTAssertNil(
            CalendarDayStatus.events(count: 3, dayCount: 1).message,
            "a day with events says nothing — the blocks are the answer")
        // A week that is empty does not claim it is empty *today*.
        XCTAssertEqual(
            CalendarDayStatus.events(count: 0, dayCount: 7).message, "Nothing scheduled.")
        // The three empty-grid strings must actually differ.
        let strings = Set([
            CalendarDayStatus.nothingSelected.message,
            CalendarDayStatus.noAccounts.message,
            CalendarDayStatus.allAccountsFailed.message,
            CalendarDayStatus.events(count: 0, dayCount: 1).message,
        ].compactMap { $0 })
        XCTAssertEqual(strings.count, 4)
    }

    func testTheHeaderAndTooltipWordingIsStableAndNamesTheCalendarAndAccount() {
        let zone = CalendarFixture.zone
        XCTAssertEqual(CalendarDayText.weekday(CalendarFixture.dayStart, timeZone: zone), "Tue")
        XCTAssertEqual(CalendarDayText.dayNumber(CalendarFixture.dayStart, timeZone: zone), "4")
        XCTAssertEqual(
            CalendarDayText.fullDate(CalendarFixture.dayStart, timeZone: zone),
            "Tuesday, August 4, 2026")

        let event = CalendarFixture.event(
            "Sync Omniverse", from: CalendarFixture.at(7), to: CalendarFixture.at(8),
            calendar: "Lena Soccer", account: "Robert's Google")
        let tooltip = CalendarDayText.tooltip(event, timeZone: zone)
        XCTAssertTrue(tooltip.hasPrefix("Sync Omniverse\n"))
        XCTAssertTrue(tooltip.hasSuffix("Lena Soccer — Robert's Google"))
        XCTAssertEqual(tooltip.split(separator: "\n").count, 3)

        let allDay = CalendarFixture.event(
            "Holiday", from: CalendarFixture.dayStart,
            to: CalendarFixture.dayStart.addingTimeInterval(86_400), allDay: true)
        XCTAssertEqual(CalendarDayText.timeRange(allDay, timeZone: zone), "All day")
    }
}

// MARK: - Slice 4: the event store

/// A scripted account: the store never sees a provider, so the whole fan-out is
/// driven by plain closures (`SchedulingAccount`'s shape, ADR-0128 item 2).
private actor CalendarFakeAccount {
    private(set) var fetchCalls: [[String]] = []
    private var events: [ProviderCalendarEvent]
    private var failure: (any Error)?
    /// Held open so a test can observe the *cached* answer before the live one
    /// lands, which is the entire point of cache-first.
    private var gate: CheckedContinuation<Void, Never>?
    private var isGated = false

    init(events: [ProviderCalendarEvent] = [], failure: (any Error)? = nil) {
        self.events = events
        self.failure = failure
    }

    func setEvents(_ events: [ProviderCalendarEvent]) { self.events = events }
    func setFailure(_ failure: (any Error)?) { self.failure = failure }
    func gateNextFetch() { isGated = true }

    func release() {
        isGated = false
        gate?.resume()
        gate = nil
    }

    /// Records the interval too, so a test can assert a whole week is **one**
    /// call per account rather than seven (`49 §20.4`).
    private(set) var fetchIntervals: [DateInterval] = []

    func fetch(
        _ calendarIDs: [String], _ interval: DateInterval? = nil
    ) async throws -> [ProviderCalendarEvent] {
        fetchCalls.append(calendarIDs)
        if let interval { fetchIntervals.append(interval) }
        if isGated {
            await withCheckedContinuation { continuation in gate = continuation }
        }
        if let failure { throw failure }
        return events.filter { calendarIDs.contains($0.calendarID) }
    }
}

private struct CalendarFakeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func calendarProviderEvent(
    _ title: String, calendarID: String, from: Date, to: Date, allDay: Bool = false
) -> ProviderCalendarEvent {
    ProviderCalendarEvent(
        uri: ObjectURI("gcal://acct/\(calendarID)/event/\(title)"),
        title: title, calendarName: calendarID, accountTitle: "Account",
        start: from, end: to, isAllDay: allDay, status: nil, calendarID: calendarID)
}

private func calendarSelection(
    account: String, calendar: String, name: String = "Calendar"
) -> WPCalendarViewPayload.SelectedCalendar {
    WPCalendarViewPayload.SelectedCalendar(
        providerID: "p", accountRecordID: account, calendarID: calendar, name: name)
}

@MainActor
final class CalendarEventStoreTests: XCTestCase {
    private func account(
        _ fake: CalendarFakeAccount, recordID: String, title: String = "Robert's Google",
        listings: [ProviderCalendarListing] = []
    ) -> CalendarAccount {
        CalendarAccount(
            recordID: recordID, title: title, providerID: "p",
            providerDisplayName: "Google Calendar",
            fetch: { calendarIDs, interval in try await fake.fetch(calendarIDs, interval) },
            listCalendars: { listings })
    }

    /// The defining behaviour: the first call returns before the live fetch has
    /// resolved (empty, marked stale), and the callback delivers the live answer.
    func testAColdCallReturnsStaleAndEmptyImmediatelyThenCallsBackOnceWithLiveEvents() async {
        let fake = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "Standup", calendarID: "primary",
                from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
        ])
        await fake.gateNextFetch()
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)

        var updates: [CalendarDayResult] = []
        let expectation = expectation(description: "live answer")
        let immediate = store.events(
            for: [calendarSelection(account: "acct-1", calendar: "primary")],
            on: CalendarFixture.day
        ) { result in
            updates.append(result)
            expectation.fulfill()
        }

        XCTAssertTrue(immediate.events.isEmpty, "a miss returns empty, not a spinner")
        XCTAssertTrue(immediate.isStale)
        XCTAssertNil(immediate.accountCount, "discovery has not run, so it claims nothing")
        XCTAssertTrue(updates.isEmpty, "the live answer has not landed yet")

        await fake.release()
        await fulfillment(of: [expectation], timeout: 5)
        XCTAssertEqual(updates.count, 1, "the update callback fires exactly once")
        XCTAssertEqual(updates[0].events.map(\.event.title), ["Standup"])
        XCTAssertEqual(updates[0].events.map(\.accountRecordID), ["acct-1"])
        XCTAssertEqual(updates[0].accountCount, 1)
        XCTAssertFalse(updates[0].isStale)
        XCTAssertTrue(updates[0].failures.isEmpty)
        // The event is keyed to its selection, which is what makes it colourable.
        XCTAssertEqual(
            updates[0].events.first?.key,
            CalendarSelectionKey(accountRecordID: "acct-1", calendarID: "primary"))
    }

    /// Cache-first, and the "always" half of always-revalidate: a second call
    /// paints instantly from the cache **and still refetches**.
    func testASecondCallPaintsFromCacheAndStillRevalidates() async {
        let fake = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "Standup", calendarID: "primary",
                from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
        ])
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let selections = [calendarSelection(account: "acct-1", calendar: "primary")]

        let first = expectation(description: "first")
        store.events(for: selections, on: CalendarFixture.day) { _ in first.fulfill() }
        await fulfillment(of: [first], timeout: 5)

        await fake.gateNextFetch()
        let second = expectation(description: "second")
        let cached = store.events(for: selections, on: CalendarFixture.day) { _ in
            second.fulfill()
        }
        XCTAssertEqual(cached.events.map(\.event.title), ["Standup"], "painted from cache")
        XCTAssertTrue(cached.hasCachedContent)
        await fake.release()
        await fulfillment(of: [second], timeout: 5)

        let calls = await fake.fetchCalls
        XCTAssertEqual(calls.count, 2, "the cache never answers instead of revalidating")
        XCTAssertEqual(calls, [["primary"], ["primary"]])
    }

    /// `49 §8` step 3, and the rule the footer exists for: a failed account keeps
    /// its previous events **and** names itself, and every other account still
    /// renders.
    func testAFailedAccountKeepsItsCachedEventsAndContributesAFailureRow() async {
        let google = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "Sync", calendarID: "primary",
                from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
        ])
        let exchange = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "IU Meeting", calendarID: "main",
                from: CalendarFixture.at(11), to: CalendarFixture.at(12)),
        ])
        let store = CalendarEventStore(accounts: { [
            self.account(google, recordID: "acct-1"),
            CalendarAccount(
                recordID: "acct-2", title: "Robert's Exchange", providerID: "p",
                providerDisplayName: "Exchange Calendar",
                fetch: { ids, _ in try await exchange.fetch(ids) },
                listCalendars: { [] }),
        ] }, timeZone: CalendarFixture.zone)
        let selections = [
            calendarSelection(account: "acct-1", calendar: "primary"),
            calendarSelection(account: "acct-2", calendar: "main"),
        ]

        let warm = expectation(description: "warm")
        store.events(for: selections, on: CalendarFixture.day) { _ in warm.fulfill() }
        await fulfillment(of: [warm], timeout: 5)

        // Now Exchange signs out.
        await exchange.setFailure(
            CalendarFakeError(message: "Sign in again in Properties."))
        let degraded = expectation(description: "degraded")
        var live: CalendarDayResult?
        store.events(for: selections, on: CalendarFixture.day) { result in
            live = result
            degraded.fulfill()
        }
        await fulfillment(of: [degraded], timeout: 5)

        let answer = try! XCTUnwrap(live)
        XCTAssertEqual(
            answer.events.map(\.event.title), ["Sync", "IU Meeting"],
            "Google is fresh and Exchange keeps its cached event")
        XCTAssertEqual(answer.failures.map(\.accountTitle), ["Robert's Exchange"])
        XCTAssertEqual(answer.failures.first?.message, "Sign in again in Properties.")
        XCTAssertTrue(answer.hasCachedContent, "so the grid is not blanked (`49 §11`)")
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: selections.count, accountCount: answer.accountCount,
                eventCount: answer.events.count, failureCount: answer.failures.count,
                hasCachedContent: answer.hasCachedContent),
            .events(count: 2, dayCount: 1), "one dead account never hides the one that answered")
    }

    /// Two callers asking for the same day and the same calendars join one fetch;
    /// both still get their callback.
    func testConcurrentCallersForTheSameRequestCoalesceIntoOneFetch() async {
        let fake = CalendarFakeAccount(events: [])
        await fake.gateNextFetch()
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let selections = [calendarSelection(account: "acct-1", calendar: "primary")]

        let first = expectation(description: "first")
        let second = expectation(description: "second")
        store.events(for: selections, on: CalendarFixture.day) { _ in first.fulfill() }
        store.events(for: selections, on: CalendarFixture.day) { _ in second.fulfill() }
        await fake.release()
        await fulfillment(of: [first, second], timeout: 5)

        let calls = await fake.fetchCalls
        XCTAssertEqual(calls.count, 1, "a second caller joins the first")
    }

    /// Coalescing must key on the *request*, not just the day: two Calendar Views
    /// with different selections must not receive each other's narrower answer.
    func testTwoViewsWithDifferentSelectionsDoNotShareOneFetch() async {
        let fake = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "On primary", calendarID: "primary",
                from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
            calendarProviderEvent(
                "On holidays", calendarID: "holidays",
                from: CalendarFixture.at(11), to: CalendarFixture.at(12)),
        ])
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)

        let narrow = expectation(description: "narrow")
        let wide = expectation(description: "wide")
        var narrowResult: CalendarDayResult?
        var wideResult: CalendarDayResult?
        store.events(
            for: [calendarSelection(account: "acct-1", calendar: "primary")],
            on: CalendarFixture.day
        ) { narrowResult = $0; narrow.fulfill() }
        store.events(
            for: [
                calendarSelection(account: "acct-1", calendar: "primary"),
                calendarSelection(account: "acct-1", calendar: "holidays"),
            ],
            on: CalendarFixture.day
        ) { wideResult = $0; wide.fulfill() }
        await fulfillment(of: [narrow, wide], timeout: 5)

        XCTAssertEqual(try! XCTUnwrap(narrowResult).events.map(\.event.title), ["On primary"])
        XCTAssertEqual(
            try! XCTUnwrap(wideResult).events.map(\.event.title), ["On primary", "On holidays"])
        let calls = await fake.fetchCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(Set(calls.map { Set($0) }), [["primary"], ["primary", "holidays"]])
    }

    /// Unchecking a calendar must take effect on the very next paint, not only once
    /// the refetch lands — otherwise the owner unchecks something and it stays.
    func testAnUncheckedCalendarDisappearsFromTheCachedAnswerImmediately() async {
        let fake = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "On primary", calendarID: "primary",
                from: CalendarFixture.at(9), to: CalendarFixture.at(10)),
            calendarProviderEvent(
                "On holidays", calendarID: "holidays",
                from: CalendarFixture.at(11), to: CalendarFixture.at(12)),
        ])
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let both = [
            calendarSelection(account: "acct-1", calendar: "primary"),
            calendarSelection(account: "acct-1", calendar: "holidays"),
        ]
        let warm = expectation(description: "warm")
        store.events(for: both, on: CalendarFixture.day) { _ in warm.fulfill() }
        await fulfillment(of: [warm], timeout: 5)

        await fake.gateNextFetch()
        let after = expectation(description: "after")
        let cached = store.events(
            for: [calendarSelection(account: "acct-1", calendar: "primary")],
            on: CalendarFixture.day
        ) { _ in after.fulfill() }
        XCTAssertEqual(cached.events.map(\.event.title), ["On primary"])
        await fake.release()
        await fulfillment(of: [after], timeout: 5)
    }

    /// A week is **one** call per account over the whole range, and it fills the
    /// per-day cache — so switching to Day view paints instantly instead of
    /// re-fetching a day the week already answered for (`49 §20.4`).
    func testAWeekIsOneFetchPerAccountAndFillsThePerDayCache() async {
        let wednesday = CalendarFixture.dayStart.addingTimeInterval(86_400)
        let fake = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "Tuesday standup", calendarID: "primary",
                from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
            calendarProviderEvent(
                "Wednesday review", calendarID: "primary",
                from: wednesday.addingTimeInterval(10 * 3_600),
                to: wednesday.addingTimeInterval(11 * 3_600)),
        ])
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let selections = [calendarSelection(account: "acct-1", calendar: "primary")]
        let week = CalendarRange.interval(
            mode: .week, anchor: CalendarFixture.dayStart, timeZone: CalendarFixture.zone)

        let loaded = expectation(description: "week")
        store.events(for: selections, on: week) { _ in loaded.fulfill() }
        await fulfillment(of: [loaded], timeout: 5)

        let intervals = await fake.fetchIntervals
        XCTAssertEqual(intervals, [week], "seven columns, one round trip")

        // Now the same store is asked for one of those days.
        await fake.gateNextFetch()
        let day = CalendarRange.interval(
            mode: .day, anchor: wednesday, timeZone: CalendarFixture.zone)
        let switched = expectation(description: "day")
        let cached = store.events(for: selections, on: day) { _ in switched.fulfill() }
        XCTAssertEqual(
            cached.events.map(\.event.title), ["Wednesday review"],
            "the week already answered for this day, and only for this day")
        XCTAssertTrue(cached.hasCachedContent)
        await fake.release()
        await fulfillment(of: [switched], timeout: 5)
    }

    /// A meeting spanning two days is stored in **both** days' buckets — it has to
    /// be, or asking for either day alone would miss it — so reading a range that
    /// contains both must not draw it twice, packed beside itself.
    func testAnEventSpanningTwoDaysIsNotDuplicatedWhenReadBackFromTheCache() async {
        let fake = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "Red eye", calendarID: "primary",
                from: CalendarFixture.at(22), to: CalendarFixture.at(26)),
        ])
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let selections = [calendarSelection(account: "acct-1", calendar: "primary")]
        let week = CalendarRange.interval(
            mode: .week, anchor: CalendarFixture.dayStart, timeZone: CalendarFixture.zone)

        let warm = expectation(description: "warm")
        store.events(for: selections, on: week) { _ in warm.fulfill() }
        await fulfillment(of: [warm], timeout: 5)

        await fake.gateNextFetch()
        let again = expectation(description: "again")
        let cached = store.events(for: selections, on: week) { _ in again.fulfill() }
        XCTAssertEqual(cached.events.map(\.event.title), ["Red eye"], "once, not twice")
        await fake.release()
        await fulfillment(of: [again], timeout: 5)
    }

    /// Nothing selected is not a fetch — but it still has to discover accounts, or
    /// "no calendars selected" and "no calendar accounts configured" could not be
    /// told apart (`49 §11`).
    func testAnEmptySelectionNeverFetchesButStillLearnsWhetherAnyAccountExists() async {
        let fake = CalendarFakeAccount(events: [])
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let discovered = expectation(description: "discovered")
        var live: CalendarDayResult?
        let immediate = store.events(for: [], on: CalendarFixture.day) { result in
            live = result
            discovered.fulfill()
        }
        XCTAssertFalse(immediate.isStale, "there is nothing to wait for")
        await fulfillment(of: [discovered], timeout: 5)

        XCTAssertEqual(try! XCTUnwrap(live).accountCount, 1)
        let calls = await fake.fetchCalls
        XCTAssertTrue(calls.isEmpty, "an empty selection asks no account for no calendars")
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 0, accountCount: 1, eventCount: 0, failureCount: 0,
                hasCachedContent: false),
            .nothingSelected)
    }

    /// An account with nothing checked is not asked, and is not a failure either.
    func testAnAccountWithNothingCheckedIsNeverAsked() async {
        let asked = CalendarFakeAccount(events: [])
        let ignored = CalendarFakeAccount(events: [])
        let store = CalendarEventStore(accounts: { [
            self.account(asked, recordID: "acct-1"),
            self.account(ignored, recordID: "acct-2", title: "Unused"),
        ] }, timeZone: CalendarFixture.zone)
        let done = expectation(description: "done")
        var live: CalendarDayResult?
        store.events(
            for: [calendarSelection(account: "acct-1", calendar: "primary")],
            on: CalendarFixture.day
        ) { live = $0; done.fulfill() }
        await fulfillment(of: [done], timeout: 5)

        let ignoredCalls = await ignored.fetchCalls
        XCTAssertTrue(ignoredCalls.isEmpty)
        XCTAssertTrue(try! XCTUnwrap(live).failures.isEmpty)
        XCTAssertEqual(try! XCTUnwrap(live).accountCount, 2)
    }

    /// Every account failing with nothing cached is its own state, not a silently
    /// empty grid.
    func testEveryAccountFailingWithNothingCachedIsItsOwnAnswer() async {
        let fake = CalendarFakeAccount(
            failure: CalendarFakeError(message: "Sign in again in Properties."))
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let done = expectation(description: "done")
        var live: CalendarDayResult?
        store.events(
            for: [calendarSelection(account: "acct-1", calendar: "primary")],
            on: CalendarFixture.day
        ) { live = $0; done.fulfill() }
        await fulfillment(of: [done], timeout: 5)

        let answer = try! XCTUnwrap(live)
        XCTAssertTrue(answer.events.isEmpty)
        XCTAssertEqual(answer.failures.count, 1)
        XCTAssertFalse(answer.hasCachedContent)
        XCTAssertEqual(
            CalendarDayStatus.resolve(
                selectedCount: 1, accountCount: answer.accountCount,
                eventCount: 0, failureCount: answer.failures.count,
                hasCachedContent: false),
            .allAccountsFailed)
    }

    /// `invalidate()` is what makes a payload edit take effect: after it, the next
    /// paint cannot come from a pre-edit cache.
    func testInvalidateDropsTheCacheSoTheNextPaintIsNotAPreEditAnswer() async {
        let fake = CalendarFakeAccount(events: [
            calendarProviderEvent(
                "Standup", calendarID: "primary",
                from: CalendarFixture.at(9), to: CalendarFixture.at(9, 30)),
        ])
        let store = CalendarEventStore(
            accounts: { [self.account(fake, recordID: "acct-1")] },
            timeZone: CalendarFixture.zone)
        let selections = [calendarSelection(account: "acct-1", calendar: "primary")]
        let warm = expectation(description: "warm")
        store.events(for: selections, on: CalendarFixture.day) { _ in warm.fulfill() }
        await fulfillment(of: [warm], timeout: 5)

        store.invalidate()
        await fake.gateNextFetch()
        let after = expectation(description: "after")
        let cached = store.events(for: selections, on: CalendarFixture.day) { _ in
            after.fulfill()
        }
        XCTAssertTrue(cached.events.isEmpty)
        XCTAssertFalse(cached.hasCachedContent)
        await fake.release()
        await fulfillment(of: [after], timeout: 5)
    }

    /// "Always today" is recomputed, not stored: the day is a parameter, so a
    /// window left open overnight is correct by construction on its next refresh
    /// (`49 §8.3`). No timer, no midnight scheduling.
    func testTheDayIsAWholeLocalDayAndRollsOverByBeingRecomputed() {
        let zone = CalendarFixture.zone
        let evening = CalendarFixture.at(23, 30)
        let today = CalendarToday.day(containing: evening, timeZone: zone)
        XCTAssertEqual(today.start, CalendarFixture.dayStart)
        XCTAssertEqual(today.end, CalendarFixture.dayStart.addingTimeInterval(86_400))
        XCTAssertEqual(today.duration, 86_400)

        // Half an hour later it is a different day, with no state to update.
        let afterMidnight = CalendarFixture.at(24, 30)
        let tomorrow = CalendarToday.day(containing: afterMidnight, timeZone: zone)
        XCTAssertEqual(tomorrow.start, today.end)
        XCTAssertNotEqual(tomorrow, today)

        // Whole local days are also what make the providers' local-day-normalized
        // all-day events fall inside the queried window (`43 §6`).
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        XCTAssertEqual(calendar.dateComponents([.hour, .minute], from: today.start).hour, 0)
        XCTAssertEqual(calendar.dateComponents([.hour, .minute], from: today.start).minute, 0)
    }
}

// MARK: - Follow-on: navigation, multi-day ranges and the mini month (`49 §20`)

/// The pure rules behind the arrows, the four modes, the sidebar month and the
/// column geometry three views have to agree on.
final class CalendarRangeTests: XCTestCase {
    private let zone = CalendarFixture.zone

    /// 2026-08-04 is a **Tuesday**, so the week it is in runs Mon 3 – Sun 9.
    private var tuesday: Date { CalendarFixture.dayStart }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(
            timeZone: zone, year: year, month: month, day: day, hour: 12))!
    }

    private func numbers(_ days: [DateInterval]) -> [String] {
        days.map { CalendarDayText.dayNumber($0.start, timeZone: zone) }
    }

    // MARK: The four modes

    func testEachModeShowsItsOwnDaysAndBothWeekModesStartOnMonday() {
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .day, anchor: tuesday, timeZone: zone)), ["4"])
        // "3 day starting today" — anchored on the day itself, not on a week.
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .threeDay, anchor: tuesday, timeZone: zone)),
            ["4", "5", "6"])
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .workWeek, anchor: tuesday, timeZone: zone)),
            ["3", "4", "5", "6", "7"], "Mon–Fri of the week the anchor is in")
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .week, anchor: tuesday, timeZone: zone)),
            ["3", "4", "5", "6", "7", "8", "9"], "Mon–Sun")

        for mode in CalendarViewMode.allCases {
            XCTAssertEqual(
                CalendarRange.days(mode: mode, anchor: tuesday, timeZone: zone).count,
                mode.dayCount, "\(mode) draws \(mode.dayCount) columns")
        }
    }

    /// The Monday-first rule is fixed rather than taken from the locale: a
    /// **Sunday** belongs to the week that started the Monday *before* it, which is
    /// the opposite of what an en_US `Calendar` answers.
    func testASundayBelongsToTheWeekThatStartedTheMondayBeforeIt() {
        let sunday = date(2026, 8, 9)
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .week, anchor: sunday, timeZone: zone)),
            ["3", "4", "5", "6", "7", "8", "9"])
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .workWeek, anchor: sunday, timeZone: zone)),
            ["3", "4", "5", "6", "7"],
            "a weekend anchor still shows *its* work week, not the next one")
        XCTAssertEqual(CalendarRange.firstWeekday, 2)
        // Every day of one week answers with the same week — which is what makes
        // the mini month's highlight mean something.
        let fromWednesday = CalendarRange.days(mode: .week, anchor: date(2026, 8, 5), timeZone: zone)
        XCTAssertEqual(
            fromWednesday, CalendarRange.days(mode: .week, anchor: sunday, timeZone: zone))
    }

    // MARK: The arrows

    func testAnArrowMovesOneWholePageAndAWeekArrowMovesAWholeWeek() {
        for (mode, expected) in [
            (CalendarViewMode.day, 1), (.threeDay, 3), (.workWeek, 7), (.week, 7),
        ] as [(CalendarViewMode, Int)] {
            XCTAssertEqual(mode.strideDays, expected)
        }

        let backOneDay = CalendarRange.stepped(mode: .day, anchor: tuesday, pages: -1, timeZone: zone)
        XCTAssertEqual(numbers(CalendarRange.days(mode: .day, anchor: backOneDay, timeZone: zone)), ["3"])

        let nextThree = CalendarRange.stepped(
            mode: .threeDay, anchor: tuesday, pages: 1, timeZone: zone)
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .threeDay, anchor: nextThree, timeZone: zone)),
            ["7", "8", "9"], "a page, not a day — 3 Days moves by three")

        // Paging a week from mid-week lands on the *next whole week*, not on the
        // same weekday seven days later dragging a half-week with it.
        let nextWeek = CalendarRange.stepped(mode: .week, anchor: tuesday, pages: 1, timeZone: zone)
        XCTAssertEqual(
            numbers(CalendarRange.days(mode: .week, anchor: nextWeek, timeZone: zone)),
            ["10", "11", "12", "13", "14", "15", "16"])
        let backAgain = CalendarRange.stepped(mode: .week, anchor: nextWeek, pages: -1, timeZone: zone)
        XCTAssertEqual(
            CalendarRange.days(mode: .week, anchor: backAgain, timeZone: zone),
            CalendarRange.days(mode: .week, anchor: tuesday, timeZone: zone),
            "forward then back is where you started")
    }

    func testTheFetchIntervalIsExactlyTheVisibleDaysAndSurvivesADaylightSavingChange() {
        let week = CalendarRange.interval(mode: .week, anchor: tuesday, timeZone: zone)
        let days = CalendarRange.days(mode: .week, anchor: tuesday, timeZone: zone)
        XCTAssertEqual(week.start, days.first?.start)
        XCTAssertEqual(week.end, days.last?.end)
        XCTAssertEqual(week.duration, 7 * 86_400)

        // 2026-03-08 is the spring-forward Sunday in America/New_York: a **whole
        // local day** there is 23 hours, and the range must still be contiguous.
        // Adding 86,400 seconds per column instead of one calendar day would push
        // every later column an hour off its own hour grid.
        let springForward = CalendarRange.days(mode: .day, anchor: date(2026, 3, 8), timeZone: zone)
        XCTAssertEqual(springForward.first?.duration, 23 * 3_600)
        let acrossIt = CalendarRange.days(mode: .week, anchor: date(2026, 3, 4), timeZone: zone)
        XCTAssertEqual(acrossIt.count, 7)
        for (earlier, later) in zip(acrossIt, acrossIt.dropFirst()) {
            XCTAssertEqual(earlier.end, later.start, "no gap and no overlap between columns")
        }
        XCTAssertEqual(
            CalendarRange.interval(mode: .week, anchor: date(2026, 3, 4), timeZone: zone).duration,
            7 * 86_400 - 3_600, "the week that loses an hour is an hour shorter")
    }

    func testWhereNowFallsDecidesTheTodayColumnAndTheTodayButton() {
        let week = CalendarRange.days(mode: .week, anchor: tuesday, timeZone: zone)
        XCTAssertTrue(CalendarRange.contains(CalendarFixture.at(9), days: week))
        XCTAssertEqual(CalendarRange.column(of: CalendarFixture.at(9), days: week), 1)
        XCTAssertEqual(CalendarRange.column(of: CalendarFixture.at(-5), days: week), 0)
        XCTAssertFalse(CalendarRange.contains(date(2026, 9, 1), days: week))
        XCTAssertNil(CalendarRange.column(of: date(2026, 9, 1), days: week))
        XCTAssertFalse(CalendarRange.contains(tuesday, days: []))
    }

    // MARK: The remembered mode (`49 §20.5`)

    func testTheModeIsRememberedOnTheObjectAndAnUnknownSpellingCostsOnlyTheMode() throws {
        var payload = WPCalendarViewPayload()
        XCTAssertEqual(payload.viewMode, .day, "a fresh view opens as a single day")
        payload.select(
            providerID: "p", accountRecordID: "a", calendarID: "one", name: "One")
        payload.viewMode = .workWeek
        let decoded = try WPCalendarViewPayload.decode(try payload.encoded())
        XCTAssertEqual(decoded.viewMode, .workWeek)
        XCTAssertEqual(decoded, payload)

        // A payload written by a build that knows a mode this one does not must
        // still keep its **selection** — the valuable half.
        let future: [String: Any] = [
            "schemaVersion": 1,
            "viewMode": "fortnight",
            "calendars": [["accountRecordID": "a", "calendarID": "one", "name": "One"]],
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: future, format: .binary, options: 0)
        let tolerant = try WPCalendarViewPayload.decode(data)
        XCTAssertEqual(tolerant.viewMode, .day)
        XCTAssertEqual(tolerant.calendars.map(\.calendarID), ["one"])
        XCTAssertEqual(CalendarViewMode.named(nil), .day)

        // The persisted spellings are contract: changing one silently resets
        // every existing Calendar View to Day.
        XCTAssertEqual(
            CalendarViewMode.allCases.map(\.rawValue),
            ["day", "threeDay", "workWeek", "week"])
    }

    // MARK: The title

    func testTheRangeTitleNamesTheYearOnceWithinOneAndTwiceAcrossTwo() {
        XCTAssertEqual(
            CalendarDayText.rangeTitle(
                days: CalendarRange.days(mode: .day, anchor: tuesday, timeZone: zone),
                timeZone: zone),
            "Tuesday, August 4, 2026")
        XCTAssertEqual(
            CalendarDayText.rangeTitle(
                days: CalendarRange.days(mode: .week, anchor: tuesday, timeZone: zone),
                timeZone: zone),
            "Aug 3 – 9, 2026")
        XCTAssertEqual(
            CalendarDayText.rangeTitle(
                days: CalendarRange.days(mode: .week, anchor: date(2026, 9, 2), timeZone: zone),
                timeZone: zone),
            "Aug 31 – Sep 6, 2026")
        // The one case where stating the year twice is the point.
        XCTAssertEqual(
            CalendarDayText.rangeTitle(
                days: CalendarRange.days(mode: .week, anchor: date(2025, 12, 31), timeZone: zone),
                timeZone: zone),
            "Dec 29, 2025 – Jan 4, 2026")
        XCTAssertEqual(CalendarDayText.rangeTitle(days: [], timeZone: zone), "")
    }

    // MARK: The sidebar month

    func testTheMiniMonthIsSixMondayFirstWeeksThatAlwaysContainTheWholeMonth() {
        let days = CalendarMonthGrid.days(inMonthOf: tuesday, timeZone: zone)
        XCTAssertEqual(days.count, 42, "a fixed height — a picker that jumps by a row is unusable")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        XCTAssertEqual(
            calendar.component(.weekday, from: days[0]), 2, "the first cell is a Monday")
        // August 2026 starts on a Saturday, so the grid leads with July.
        XCTAssertEqual(numbers(days.prefix(3).map { DateInterval(start: $0, duration: 60) }),
                       ["27", "28", "29"])
        XCTAssertFalse(CalendarMonthGrid.isInMonth(days[0], monthOf: tuesday, timeZone: zone))
        XCTAssertTrue(CalendarMonthGrid.isInMonth(tuesday, monthOf: tuesday, timeZone: zone))
        // Every day of the month is reachable.
        for day in 1...31 {
            XCTAssertTrue(
                days.contains(calendar.startOfDay(for: date(2026, 8, day))),
                "August \(day) is missing from its own month grid")
        }

        XCTAssertEqual(CalendarMonthGrid.title(tuesday, timeZone: zone), "August 2026")
        let previous = CalendarMonthGrid.month(tuesday, offsetBy: -1, timeZone: zone)
        XCTAssertEqual(CalendarMonthGrid.title(previous, timeZone: zone), "July 2026")
        let initials = CalendarMonthGrid.weekdayInitials(locale: Locale(identifier: "en_US"))
        XCTAssertEqual(initials, ["M", "T", "W", "T", "F", "S", "S"])
    }

    // MARK: The shared column geometry

    func testColumnRectsTileTheBodyAndHitTestingIsTheirExactInverse() {
        let bounds = CGRect(x: 0, y: 0, width: 754, height: 100)
        let gutter = CalendarColumnGeometry.gutterWidth
        let body = CalendarColumnGeometry.body(in: bounds)
        XCTAssertEqual(body.minX, gutter)
        XCTAssertEqual(body.width, bounds.width - gutter)

        for count in [1, 3, 5, 7] {
            var previous: CGRect?
            for index in 0..<count {
                let rect = CalendarColumnGeometry.rect(column: index, of: count, in: bounds)
                XCTAssertEqual(rect.width, body.width / CGFloat(count), accuracy: 0.001)
                if let previous {
                    XCTAssertEqual(rect.minX, previous.maxX, accuracy: 0.001, "no gap")
                }
                previous = rect
                // Drawing and hit-testing must never disagree about a column.
                XCTAssertEqual(
                    CalendarColumnGeometry.column(at: rect.midX, of: count, in: bounds), index)
                XCTAssertEqual(
                    CalendarColumnGeometry.column(at: rect.minX + 0.5, of: count, in: bounds),
                    index)
            }
            XCTAssertEqual(previous?.maxX ?? 0, body.maxX, accuracy: 0.001)
        }
        // The gutter is not a column, and neither is anything past the last one.
        XCTAssertNil(CalendarColumnGeometry.column(at: 10, of: 7, in: bounds))
        XCTAssertNil(CalendarColumnGeometry.column(at: bounds.maxX + 1, of: 7, in: bounds))
        XCTAssertNil(CalendarColumnGeometry.column(at: 100, of: 0, in: bounds))
    }
}

/// The range layout: one column per visible day, each laid out by the **existing**
/// single-day engine, which is what keeps packing, clipping and the band behaving
/// exactly as they already do (and already tested).
final class CalendarRangeLayoutTests: XCTestCase {
    private let zone = CalendarFixture.zone

    private var week: [DateInterval] {
        CalendarRange.days(mode: .week, anchor: CalendarFixture.dayStart, timeZone: zone)
    }

    /// Tuesday is column 1 of a Mon-first week.
    private let tuesdayColumn = 1

    func testAnAllDayEventLandsInItsOwnColumnsBandAndNowhereElse() {
        // The single-day engine keeps every `isAllDay` event it is handed
        // *regardless of the day*, so handing it a whole week unfiltered would put
        // Tuesday's holiday in all seven bands. Filtering per day is what prevents
        // that, and this is the test that would catch it coming back.
        let result = CalendarRangeLayout.layout(
            events: [
                CalendarFixture.event(
                    "Lena Soccer Camp", from: CalendarFixture.dayStart,
                    to: CalendarFixture.dayStart.addingTimeInterval(86_400), allDay: true),
            ],
            days: week)
        XCTAssertEqual(result.columns.count, 7)
        for column in result.columns {
            XCTAssertEqual(
                column.layout.allDay.count, column.index == tuesdayColumn ? 1 : 0,
                "column \(column.index)")
            XCTAssertTrue(column.layout.timed.isEmpty, "an all-day event never enters the grid")
        }
        XCTAssertEqual(result.allDayRows, 1)
        XCTAssertFalse(result.hasAllDayOverflow)
    }

    func testTheBandIsAsTallAsItsBusiestDayNotTheirSum() {
        var events: [CalendarDayEvent] = []
        for index in 0..<2 {
            events.append(CalendarFixture.event(
                "Tue holiday \(index)", from: CalendarFixture.dayStart,
                to: CalendarFixture.dayStart.addingTimeInterval(86_400), allDay: true))
        }
        let wednesday = CalendarFixture.dayStart.addingTimeInterval(86_400)
        events.append(CalendarFixture.event(
            "Wed holiday", from: wednesday, to: wednesday.addingTimeInterval(86_400),
            allDay: true))

        let result = CalendarRangeLayout.layout(events: events, days: week)
        XCTAssertEqual(result.allDayRows, 2, "the maximum, not 3")
        XCTAssertEqual(result.columns[tuesdayColumn].layout.allDay.count, 2)
        XCTAssertEqual(result.columns[tuesdayColumn + 1].layout.allDay.count, 1)
    }

    func testAnEventCrossingMidnightIsClippedIntoBothColumnsAndDroppedFromTheRest() {
        // 22:00 Tuesday → 02:00 Wednesday.
        let result = CalendarRangeLayout.layout(
            events: [
                CalendarFixture.event(
                    "Red eye", from: CalendarFixture.at(22), to: CalendarFixture.at(26)),
            ],
            days: week)
        let tuesday = result.columns[tuesdayColumn].layout
        let wednesday = result.columns[tuesdayColumn + 1].layout
        XCTAssertEqual(tuesday.timed.first?.minuteStart, 22 * 60)
        XCTAssertEqual(tuesday.timed.first?.minuteEnd, 24 * 60)
        XCTAssertTrue(tuesday.timed.first?.isClippedAtEnd == true)
        XCTAssertEqual(wednesday.timed.first?.minuteStart, 0)
        XCTAssertEqual(wednesday.timed.first?.minuteEnd, 2 * 60)
        XCTAssertTrue(wednesday.timed.first?.isClippedAtStart == true)
        XCTAssertEqual(result.timedBlockCount, 2, "in two columns, and only two")
    }

    func testTheNowLineBelongsToExactlyOneColumn() {
        let result = CalendarRangeLayout.layout(
            events: [], days: week, now: CalendarFixture.at(7, 42))
        XCTAssertEqual(result.nowColumn, tuesdayColumn)
        XCTAssertEqual(result.nowMinute, 7 * 60 + 42)
        XCTAssertEqual(result.columns.filter { $0.layout.nowMinute != nil }.count, 1)

        let away = CalendarRangeLayout.layout(
            events: [], days: week, now: CalendarFixture.dayStart.addingTimeInterval(30 * 86_400))
        XCTAssertNil(away.nowColumn)
        XCTAssertNil(away.nowMinute)
    }

    func testTheRangeFramesTheEarliestEventOfAnyDayAndFallsBackToEight() {
        let empty = CalendarRangeLayout.layout(events: [], days: week)
        XCTAssertEqual(empty.suggestedScrollMinute, CalendarDayLayout.defaultScrollMinute)
        XCTAssertEqual(empty.timedBlockCount, 0)

        let wednesday = CalendarFixture.dayStart.addingTimeInterval(86_400)
        let result = CalendarRangeLayout.layout(
            events: [
                CalendarFixture.event(
                    "Tuesday late", from: CalendarFixture.at(15), to: CalendarFixture.at(16)),
                CalendarFixture.event(
                    "Wednesday early", from: wednesday.addingTimeInterval(6 * 3_600),
                    to: wednesday.addingTimeInterval(7 * 3_600)),
            ],
            days: week)
        XCTAssertEqual(
            result.suggestedScrollMinute, 5 * 60,
            "one hour before the earliest event *anywhere* in the range")
    }

    func testASingleDayRangeIsTheSameAnswerTheDayEngineAlreadyGave() {
        let events = [
            CalendarFixture.event(
                "Follow up", from: CalendarFixture.at(8), to: CalendarFixture.at(9)),
            CalendarFixture.event(
                "Azure Cu", from: CalendarFixture.at(8, 30), to: CalendarFixture.at(9, 30)),
        ]
        let day = CalendarRange.days(mode: .day, anchor: CalendarFixture.dayStart, timeZone: zone)
        let range = CalendarRangeLayout.layout(events: events, days: day, now: nil)
        let single = CalendarDayLayout.layout(events: events, day: day[0], now: nil)
        XCTAssertEqual(range.columns.count, 1)
        XCTAssertEqual(range.columns[0].layout, single, "Day view is the old view, unchanged")
    }
}
