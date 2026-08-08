import Foundation
import XCTest
@testable import WPSKit

// MARK: - Helpers

/// Fixed points in time, so nothing here depends on when the suite runs.
private enum Fixture {
    static let pacific = TimeZone(identifier: "America/Los_Angeles")!
    static let central = TimeZone(identifier: "Europe/Berlin")!
    static let utc = TimeZone(secondsFromGMT: 0)!
    static let english = Locale(identifier: "en_US")

    /// A Saturday: the motivating message's own sent date.
    static let messageDate = date("2026-08-01T09:00:00Z")

    static func date(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: iso)!
    }

    static func event(
        _ title: String, _ start: String, _ end: String, allDay: Bool = false,
        status: String? = nil, calendar: String = "Calendar",
        account: String = "Exchange Calendar", uri: String? = nil
    ) -> ProviderCalendarEvent {
        ProviderCalendarEvent(
            uri: uri.map(ObjectURI.init), title: title, calendarName: calendar,
            accountTitle: account, start: date(start), end: date(end), isAllDay: allDay,
            status: status)
    }
}

// MARK: - Slot parsing (`43 §5.2`)

final class DetectionSlotParsingTests: XCTestCase {
    private func slots(_ json: String) -> [DetectionSlot] {
        DetectionContract.parseVerdict(json, messageDate: Fixture.messageDate)?
            .events.first?.slots ?? []
    }

    func testTheEnvelopeAsksForSlotsConditionally() {
        XCTAssertTrue(DetectionContract.envelope.contains("\"slots\""))
        XCTAssertTrue(DetectionContract.envelope.contains("Never invent a date or time."))
        // The instruction lives in the *shared* default contract, so every rule
        // that has not deliberately forked inherits it (`43 §5.1`, `42 §14.6`).
        XCTAssertNil(DetectionRule.seededMeetingRequest.envelopeOverride)
        XCTAssertTrue(
            DetectionContract.effectivePrompt(rule: DetectionRule.seededMeetingRequest)
                .contains("\"slots\""))
    }

    func testAVerdictWithNoSlotsStillParsesAndCarriesAnEmptyList() {
        let verdict = DetectionContract.parseVerdict(
            #"{"detected": true, "events": [{"title": "T", "detail": "D"}]}"#)
        XCTAssertEqual(verdict?.events.first?.slots, [])
        // …and the pre-plan-43 signature still compiles and behaves identically.
        XCTAssertEqual(verdict, DetectionContract.parseVerdict(
            #"{"detected": true, "events": [{"title": "T", "detail": "D"}]}"#,
            messageDate: Fixture.messageDate))
    }

    func testAWellFormedSlotResolvesWithItsPhraseAndZone() {
        let parsed = slots("""
            {"detected": true, "events": [{"title": "Meeting request",
             "detail": "Khoa proposes a call.",
             "slots": [{"start": "2026-08-04T13:00", "end": "2026-08-04T18:00",
                        "timezone": "PST",
                        "phrase": "next week Tuesday any time after 1pm pst"}]}]}
            """)
        XCTAssertEqual(parsed.count, 1)
        let slot = try! XCTUnwrap(parsed.first)
        XCTAssertEqual(slot.phrase, "next week Tuesday any time after 1pm pst")
        XCTAssertTrue(slot.isResolved)
        XCTAssertFalse(slot.assumedTimeZone)
        XCTAssertFalse(slot.assumedDuration)
        XCTAssertEqual(slot.timeZoneIdentifier, "America/Los_Angeles")
        // 1 PM Pacific on 2026-08-04 is 20:00 UTC (PDT, −7).
        XCTAssertEqual(slot.interval?.start, Fixture.date("2026-08-04T20:00:00Z"))
        XCTAssertEqual(slot.interval?.end, Fixture.date("2026-08-05T01:00:00Z"))
    }

    func testMalformedSlotsNeverFailTheVerdictOrDropTheCard() {
        for malformed in [
            #""slots": "tuesday""#,
            #""slots": 7"#,
            #""slots": [1, 2, 3]"#,
            #""slots": [[]]"#,
            #""slots": [{}]"#,
            #""slots": null"#,
        ] {
            let json = """
                {"detected": true, "events": [{"title": "T", "detail": "D", \(malformed)}]}
                """
            let verdict = DetectionContract.parseVerdict(json, messageDate: Fixture.messageDate)
            XCTAssertEqual(
                verdict?.events.count, 1, "a malformed slots value dropped the card: \(malformed)")
            XCTAssertEqual(verdict?.events.first?.title, "T")
            XCTAssertEqual(verdict?.events.first?.slots, [], "\(malformed)")
        }
    }

    func testAnElementWithAPhraseButNoReadableDateSurvivesAsUnresolved() {
        let parsed = slots("""
            {"detected": true, "events": [{"title": "T", "detail": "D",
             "slots": [{"start": "sometime soon", "phrase": "sometime soon"}]}]}
            """)
        let slot = try! XCTUnwrap(parsed.first)
        XCTAssertFalse(slot.isResolved)
        XCTAssertEqual(slot.phrase, "sometime soon")
        XCTAssertNotNil(slot.unresolvedReason)
        XCTAssertNil(slot.interval)
    }

    func testAnElementWithNeitherAStartNorAPhraseIsDropped() {
        // A zone with no time, and an end with no start and no phrase: neither
        // says anything a slot can be built from or a window can show.
        XCTAssertEqual(
            slots("""
                {"detected": true, "events": [{"title": "T",
                 "slots": [{"timezone": "PST"}, {"end": "2026-08-04T18:00"}]}]}
                """),
            [])
        // A phrase alone survives, because the window can still say *why*.
        XCTAssertEqual(
            slots("""
                {"detected": true, "events": [{"title": "T",
                 "slots": [{"phrase": "some time next week"}]}]}
                """).count,
            1)
    }

    func testSlotsAreCappedPerEvent() {
        let elements = (0..<20)
            .map { #"{"start": "2026-08-0\#($0 % 5 + 1)T09:00", "phrase": "p\#($0)"}"# }
            .joined(separator: ",")
        XCTAssertEqual(
            slots(#"{"detected": true, "events": [{"title": "T", "slots": [\#(elements)]}]}"#).count,
            DetectionContract.maximumSlotsPerEvent)
    }

    func testTheCamelCaseTimeZoneKeyIsAcceptedToo() {
        let raw = DetectionContract.rawSlots(
            [["start": "2026-08-04T13:00", "timeZone": "CET"]] as [Any])
        XCTAssertEqual(raw.first?.timeZone, "CET")
    }
}

// MARK: - Slot resolution (`43 §5.3`)

final class DetectionSlotResolverTests: XCTestCase {
    private func resolve(
        start: String, end: String = "", zone: String = "",
        phrase: String = "as written", messageDate: Date? = Fixture.messageDate
    ) -> DetectionSlot? {
        DetectionSlotResolver.resolve(
            DetectionRawSlot(phrase: phrase, start: start, end: end, timeZone: zone),
            messageDate: messageDate)
    }

    func testEveryAcceptedDateForm() {
        let expected = Fixture.date("2026-08-04T20:00:00Z")  // 13:00 Pacific
        for form in [
            "2026-08-04T13:00",
            "2026-08-04T13:00:00",
            "2026-08-04T13:00:00.000",
            "2026-08-04 13:00",
            "2026-08-04T13:00 PDT",
        ] {
            XCTAssertEqual(
                resolve(start: form, zone: "PT")?.interval?.start, expected,
                "form \(form) did not resolve")
        }
        // An explicit offset fixes the instant regardless of any token.
        for form in ["2026-08-04T13:00-07:00", "2026-08-04T13:00:00-0700", "2026-08-04T20:00:00Z"] {
            XCTAssertEqual(resolve(start: form)?.interval?.start, expected, "form \(form)")
        }
    }

    func testTheTimeZoneTable() {
        XCTAssertEqual(
            DetectionSlotResolver.timeZone(for: "PST")?.identifier, "America/Los_Angeles")
        XCTAssertEqual(DetectionSlotResolver.timeZone(for: "pt")?.identifier, "America/Los_Angeles")
        XCTAssertEqual(DetectionSlotResolver.timeZone(for: "CET")?.identifier, "Europe/Berlin")
        XCTAssertEqual(DetectionSlotResolver.timeZone(for: "UTC")?.identifier, "GMT")
        XCTAssertEqual(
            DetectionSlotResolver.timeZone(for: "America/Denver")?.identifier, "America/Denver")
        XCTAssertEqual(DetectionSlotResolver.timeZone(for: "+02:00")?.secondsFromGMT(), 7200)
        XCTAssertEqual(DetectionSlotResolver.timeZone(for: "-0530")?.secondsFromGMT(), -19_800)
        XCTAssertEqual(DetectionSlotResolver.timeZone(for: "GMT+2")?.secondsFromGMT(), 7200)
        XCTAssertNil(DetectionSlotResolver.timeZone(for: ""))
        XCTAssertNil(DetectionSlotResolver.timeZone(for: "Narnia Standard Time"))
    }

    /// The reason the table is consulted **before** `TimeZone(identifier:)`
    /// (`43 §16`): "EST" is a real tz-database zone at a *fixed* −5 with no
    /// daylight rule, so an August "1pm EST" would land an hour off the
    /// America/New_York time every sender means.
    func testESTMeansNewYorkNotTheFixedMinusFiveZone() {
        let zone = try! XCTUnwrap(DetectionSlotResolver.timeZone(for: "EST"))
        XCTAssertEqual(zone.identifier, "America/New_York")
        XCTAssertEqual(
            resolve(start: "2026-08-04T13:00", zone: "EST")?.interval?.start,
            Fixture.date("2026-08-04T17:00:00Z"))
        XCTAssertEqual(
            TimeZone(identifier: "EST")?.secondsFromGMT(for: Fixture.date("2026-08-04T13:00:00Z")),
            -18_000, "the trap this test exists for")
    }

    func testNoTimeZoneTokenMeansLocalAndSaysSo() {
        let slot = try! XCTUnwrap(resolve(start: "2026-08-04T13:00"))
        XCTAssertTrue(slot.assumedTimeZone)
        XCTAssertEqual(slot.timeZoneIdentifier, TimeZone.current.identifier)
        XCTAssertEqual(
            slot.interval?.start,
            DetectionSlotResolver.moment("2026-08-04T13:00", in: .current)?.date)
    }

    func testAnExplicitOffsetWithNoTokenAssumesNothing() {
        let slot = try! XCTUnwrap(resolve(start: "2026-08-04T13:00-07:00"))
        XCTAssertFalse(slot.assumedTimeZone)
        XCTAssertNil(slot.timeZoneIdentifier)
    }

    func testAMissingEndGetsAnHourAndIsMarkedAssumed() {
        let slot = try! XCTUnwrap(resolve(start: "2026-08-04T13:00", zone: "PT"))
        XCTAssertTrue(slot.assumedDuration)
        XCTAssertEqual(slot.interval?.duration, DetectionSlotResolver.assumedDurationSeconds)
    }

    func testASwappedPairIsRepairedRatherThanRejected() {
        let slot = try! XCTUnwrap(
            resolve(start: "2026-08-04T18:00", end: "2026-08-04T13:00", zone: "PT"))
        XCTAssertTrue(slot.isResolved)
        XCTAssertEqual(slot.interval?.start, Fixture.date("2026-08-04T20:00:00Z"))
        XCTAssertEqual(slot.interval?.end, Fixture.date("2026-08-05T01:00:00Z"))
    }

    func testAZeroLengthProposalIsASingleProposedTime() {
        let slot = try! XCTUnwrap(
            resolve(start: "2026-08-04T13:00", end: "2026-08-04T13:00", zone: "PT"))
        XCTAssertTrue(slot.assumedDuration)
        XCTAssertEqual(slot.interval?.duration, DetectionSlotResolver.assumedDurationSeconds)
    }

    func testADateOnlyProposalBecomesTheWholeLocalDayRatherThanAnInventedTime() {
        let slot = try! XCTUnwrap(resolve(start: "2026-08-04", zone: "PT"))
        XCTAssertTrue(slot.isResolved)
        XCTAssertTrue(slot.assumedDuration)
        XCTAssertEqual(slot.interval?.start, Fixture.date("2026-08-04T07:00:00Z"))
        XCTAssertEqual(slot.interval?.end, Fixture.date("2026-08-05T07:00:00Z"))
    }

    func testADateOnlyEndMeansTheEndOfThatDay() {
        let slot = try! XCTUnwrap(
            resolve(start: "2026-08-04T13:00", end: "2026-08-05", zone: "PT"))
        XCTAssertEqual(slot.interval?.end, Fixture.date("2026-08-06T07:00:00Z"))
    }

    func testTheSanityWindowRejectsFarOffDatesAsUnresolvedRatherThanCheckingThem() {
        for garbage in ["2015-08-04T13:00", "2035-08-04T13:00", "2026-07-20T13:00"] {
            let slot = try! XCTUnwrap(resolve(start: garbage, zone: "PT"))
            XCTAssertFalse(slot.isResolved, "\(garbage) should not resolve")
            XCTAssertEqual(slot.phrase, "as written", "the phrase is never lost")
            XCTAssertNotNil(slot.unresolvedReason)
        }
        // Just inside each edge.
        XCTAssertTrue(try XCTUnwrap(resolve(start: "2026-07-31T13:00", zone: "PT")).isResolved)
        XCTAssertTrue(try XCTUnwrap(resolve(start: "2027-08-04T13:00", zone: "PT")).isResolved)
    }

    func testWithNoMessageDateTheSanityWindowIsSkippedRatherThanFailing() {
        let slot = try! XCTUnwrap(
            resolve(start: "2015-08-04T13:00", zone: "PT", messageDate: nil))
        XCTAssertTrue(slot.isResolved)
    }

    func testAnElementSayingNothingAtAllIsNil() {
        XCTAssertNil(resolve(start: "", phrase: ""))
    }
}

// MARK: - The message's own date (`43 §5.3`)

final class DetectionMessageDateTests: XCTestCase {
    func testTheISOHeaderIMAPRendersIsRead() {
        let content = """
            IMAP MESSAGE
            From: khoa@example.test
            Subject: 2-3 slides?
            Date: 2026-08-01T09:00:00Z
            Body:
            Can we target next week Tuesday any time after 1pm pst.
            """
        XCTAssertEqual(DetectionContract.messageDate(from: content), Fixture.messageDate)
    }

    func testRFC2822AndOutlookFormsAreRead() {
        for value in [
            "Sat, 1 Aug 2026 09:00:00 +0000",
            "Sat, 1 Aug 2026 09:00:00 +0000 (UTC)",
            "1 Aug 2026 09:00:00 +0000",
        ] {
            XCTAssertEqual(
                DetectionContract.messageDate(from: "From: a\nDate: \(value)\nBody:\nhi"),
                Fixture.messageDate, value)
        }
        XCTAssertNotNil(
            DetectionContract.messageDate(
                from: "From: a\nSent: Saturday, August 1, 2026 9:00 AM\nTo: b\nBody:\nhi"))
    }

    func testNoParseableHeaderIsNilNotACrash() {
        XCTAssertNil(DetectionContract.messageDate(from: "Body:\njust text"))
        XCTAssertNil(DetectionContract.messageDate(from: ""))
        XCTAssertNil(DetectionContract.messageDate(from: "From: a\nDate: —\nBody:\nhi"))
    }

    func testABodyLineCannotOutrankTheHeaderBlock() {
        let content = """
            From: khoa@example.test
            Date: 2026-08-01T09:00:00Z
            Body:
            Date: 1999-01-01T00:00:00Z
            """
        XCTAssertEqual(DetectionContract.messageDate(from: content), Fixture.messageDate)
    }
}

// MARK: - The defaulted kit hook (`43 §6`)

/// A provider that implements only what `ObjectProvider` genuinely requires, so
/// the *defaulted* half of the availability hook is asserted rather than assumed.
private struct SchedulingInertProvider: ObjectProvider {
    let providerID = "org.wps.test.scheduling.inert"
    let uriSchemes = ["schedtest"]
    func providerClasses() -> [WPClassDescriptor] { [] }
    func awaken(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject {
        throw ProviderError.unresolvable(identity.uri)
    }
    func children(of container: WPObject & WPContainer) async throws -> [WPObject] { [] }
    func open(_ object: WPObject) async throws -> OpenBehavior { .notebook }
}

final class CalendarAvailabilityHookTests: XCTestCase {
    func testAProviderThatKnowsNothingAboutCalendarsNeedsNoCode() async throws {
        let provider = SchedulingInertProvider()
        XCTAssertFalse(provider.providesCalendarAvailability)
        let events = try await provider.calendarEvents(
            accountRecordID: "anything",
            overlapping: DateInterval(start: Fixture.messageDate, duration: 3600))
        XCTAssertTrue(events.isEmpty)
        // Plan 49's narrowed twin is defaulted for the same reason, and forwards
        // to the unnarrowed hook — so an inert provider still answers nothing
        // rather than failing to compile.
        let narrowed = try await provider.calendarEvents(
            accountRecordID: "anything", calendarIDs: ["a"],
            overlapping: DateInterval(start: Fixture.messageDate, duration: 3600))
        let listings = try await provider.calendars(accountRecordID: "anything")
        XCTAssertTrue(narrowed.isEmpty)
        XCTAssertTrue(listings.isEmpty)
        // All four hooks are additive and defaulted, so *they* never moved the
        // handshake. 8 is plan 49's deliberate bump, and for an unrelated
        // reason: `ProviderCalendarEvent` gained a stored property, which is a
        // struct-layout change across the bundle boundary (`49 §5.1`).
        XCTAssertEqual(WPSKitInfo.apiVersion, 9)
    }
}

// MARK: - Account discovery (`43 §8.1`)

final class SchedulingAccountDiscoveryTests: XCTestCase {
    func testTemplateRecordsAreSkippedAndRecordIDsAreUnique() {
        let candidates = [
            SchedulingAccountDiscovery.Candidate(
                recordID: "a", title: "Exchange Calendar", isTemplate: false),
            SchedulingAccountDiscovery.Candidate(
                recordID: "template", title: "Exchange Calendar", isTemplate: true),
            SchedulingAccountDiscovery.Candidate(
                recordID: "a", title: "Exchange Calendar", isTemplate: false),
        ]
        XCTAssertEqual(
            SchedulingAccountDiscovery.participating(candidates).map(\.recordID), ["a"])
        XCTAssertTrue(SchedulingAccountDiscovery.participating([]).isEmpty)
    }

    func testAnUntitledAccountIsStillAttributable() {
        let account = SchedulingAccount(
            recordID: "a", title: "  ", providerDisplayName: "Google Calendar", fetch: { _ in [] })
        XCTAssertEqual(account.displayName, "Google Calendar")
    }
}

// MARK: - Covering interval, overlap, verdict (`43 §8.1`–`§8.3`)

final class SchedulingRuleTests: XCTestCase {
    private func slot(_ start: String, _ end: String) -> DetectionSlot {
        DetectionSlot(
            phrase: "p",
            interval: DateInterval(start: Fixture.date(start), end: Fixture.date(end)),
            timeZoneIdentifier: "America/Los_Angeles")
    }

    func testTheCoveringIntervalIsWholeLocalDaysAcrossEverySlot() {
        let outcome = SchedulingCovering.interval(
            for: [
                slot("2026-08-04T20:00:00Z", "2026-08-05T01:00:00Z"),
                slot("2026-08-06T17:00:00Z", "2026-08-06T18:00:00Z"),
            ],
            timeZone: Fixture.pacific)
        guard case .interval(let interval) = outcome else {
            return XCTFail("expected an interval, got \(outcome)")
        }
        XCTAssertEqual(interval.start, Fixture.date("2026-08-04T07:00:00Z"))
        XCTAssertEqual(interval.end, Fixture.date("2026-08-07T07:00:00Z"))
    }

    func testNothingResolvedIsItsOwnOutcome() {
        XCTAssertEqual(SchedulingCovering.interval(for: []), .nothingResolved)
        XCTAssertEqual(
            SchedulingCovering.interval(
                for: [DetectionSlot(phrase: "p", unresolvedReason: "no date")]),
            .nothingResolved)
    }

    func testAGarbageSpanIsRefusedRatherThanWalked() {
        let outcome = SchedulingCovering.interval(
            for: [slot("2026-08-04T20:00:00Z", "2028-08-05T01:00:00Z")],
            timeZone: Fixture.pacific)
        guard case .tooLong(let days) = outcome else {
            return XCTFail("expected tooLong, got \(outcome)")
        }
        XCTAssertGreaterThan(days, SchedulingCovering.maximumDays)
    }

    func testASingleDaySlotCoversExactlyOneDay() {
        let outcome = SchedulingCovering.interval(
            for: [slot("2026-08-04T07:00:00Z", "2026-08-05T07:00:00Z")],
            timeZone: Fixture.pacific)
        XCTAssertEqual(
            outcome,
            .interval(DateInterval(
                start: Fixture.date("2026-08-04T07:00:00Z"),
                end: Fixture.date("2026-08-05T07:00:00Z"))))
    }

    /// The half-open rule, which is the whole reason back-to-back meetings do not
    /// block (`43 §8.2`, acceptance step 9).
    func testBackToBackIsFree() {
        let proposal = DateInterval(
            start: Fixture.date("2026-08-04T20:00:00Z"),
            end: Fixture.date("2026-08-04T21:00:00Z"))
        let before = Fixture.event("Ends at the start", "2026-08-04T19:00:00Z", "2026-08-04T20:00:00Z")
        let after = Fixture.event("Starts at the end", "2026-08-04T21:00:00Z", "2026-08-04T22:00:00Z")
        let inside = Fixture.event("Overlaps", "2026-08-04T20:30:00Z", "2026-08-04T20:45:00Z")
        let straddling = Fixture.event("Straddles", "2026-08-04T19:00:00Z", "2026-08-04T23:00:00Z")
        XCTAssertFalse(SchedulingVerdict.overlaps(slot: proposal, event: before))
        XCTAssertFalse(SchedulingVerdict.overlaps(slot: proposal, event: after))
        XCTAssertTrue(SchedulingVerdict.overlaps(slot: proposal, event: inside))
        XCTAssertTrue(SchedulingVerdict.overlaps(slot: proposal, event: straddling))
    }

    func testEverythingOverlappingBlocksAndBlockersAreSortedByStart() {
        let proposed = slot("2026-08-04T20:00:00Z", "2026-08-05T01:00:00Z")
        let events = [
            Fixture.event("Later", "2026-08-04T23:00:00Z", "2026-08-05T00:00:00Z"),
            Fixture.event("Holiday", "2026-08-04T07:00:00Z", "2026-08-05T07:00:00Z", allDay: true),
            Fixture.event("Elsewhere", "2026-08-09T20:00:00Z", "2026-08-09T21:00:00Z"),
        ]
        let blocking = SchedulingVerdict.blockingEvents(for: proposed, in: events)
        XCTAssertEqual(blocking.map(\.title), ["Holiday", "Later"])
        XCTAssertTrue(SchedulingVerdict.isBlocked(blocking))
        XCTAssertFalse(SchedulingVerdict.isBlocked([]))
    }

    func testAnUnresolvedSlotIsNeverBlockedByAnything() {
        XCTAssertTrue(SchedulingVerdict.blockingEvents(
            for: DetectionSlot(phrase: "p", unresolvedReason: "no date"),
            in: [Fixture.event("Anything", "2026-08-04T20:00:00Z", "2026-08-04T21:00:00Z")]
        ).isEmpty)
    }

    /// Decision 4's other half: a questionable block is always attributable, and
    /// an unknown provider status is shown rather than swallowed.
    func testLabels() {
        XCTAssertEqual(
            SchedulingVerdict.labels(for: Fixture.event(
                "T", "2026-08-04T07:00:00Z", "2026-08-05T07:00:00Z", allDay: true,
                status: "tentative")),
            ["All day", "Tentative"])
        XCTAssertEqual(
            SchedulingVerdict.labels(for: Fixture.event(
                "T", "2026-08-04T20:00:00Z", "2026-08-04T21:00:00Z", status: "cancelled")),
            ["Cancelled"])
        XCTAssertEqual(
            SchedulingVerdict.labels(for: Fixture.event(
                "T", "2026-08-04T20:00:00Z", "2026-08-04T21:00:00Z", status: "oof")),
            ["Out of office"])
        for quiet in ["confirmed", "accepted", "organizer", "busy", nil] {
            XCTAssertEqual(
                SchedulingVerdict.labels(for: Fixture.event(
                    "T", "2026-08-04T20:00:00Z", "2026-08-04T21:00:00Z", status: quiet)),
                [], "status \(quiet ?? "nil") should not be labelled")
        }
        XCTAssertEqual(
            SchedulingVerdict.labels(for: Fixture.event(
                "T", "2026-08-04T20:00:00Z", "2026-08-04T21:00:00Z", status: "somethingnew")),
            ["Somethingnew"])
    }
}

// MARK: - The service's fan-out (`43 §8.1`)

@MainActor
final class SchedulingAvailabilityServiceTests: XCTestCase {
    private struct SignedOut: Error, LocalizedError {
        var errorDescription: String? { "Sign in again in Properties." }
    }

    private func slot(_ start: String, _ end: String) -> DetectionSlot {
        DetectionSlot(
            phrase: "next week Tuesday any time after 1pm pst",
            interval: DateInterval(start: Fixture.date(start), end: Fixture.date(end)),
            timeZoneIdentifier: "America/Los_Angeles")
    }

    func testEachAccountIsAskedOnceForTheCoveringIntervalAndTheirEventsAreMerged() async {
        let asked = OSAllocatedUnfairLockBox<[DateInterval]>([])
        let service = SchedulingAvailabilityService(accounts: {
            [
                SchedulingAccount(
                    recordID: "g", title: "Google Calendar",
                    providerDisplayName: "Google Calendar",
                    fetch: { interval in
                        asked.mutate { $0.append(interval) }
                        return [Fixture.event(
                            "Google block", "2026-08-04T22:00:00Z", "2026-08-04T23:00:00Z",
                            account: "Google Calendar")]
                    }),
                SchedulingAccount(
                    recordID: "e", title: "Exchange Calendar",
                    providerDisplayName: "Exchange Calendar",
                    fetch: { interval in
                        asked.mutate { $0.append(interval) }
                        return [Fixture.event(
                            "REI Team Meeting", "2026-08-04T23:30:00Z", "2026-08-05T00:30:00Z")]
                    }),
            ]
        })
        var reportedAccounts = 0
        let report = await service.checkAvailability(
            slots: [slot("2026-08-04T20:00:00Z", "2026-08-05T01:00:00Z")],
            progress: { reportedAccounts = $0 })

        XCTAssertEqual(reportedAccounts, 2)
        XCTAssertEqual(report.accountCount, 2)
        XCTAssertEqual(asked.value.count, 2, "one hook call per account, not per slot")
        XCTAssertEqual(Set(asked.value).count, 1, "every account is asked the same interval")
        XCTAssertNil(report.note)
        XCTAssertEqual(report.slots.count, 1)
        XCTAssertTrue(report.slots[0].isBlocked)
        XCTAssertEqual(
            report.slots[0].events.map(\.title), ["Google block", "REI Team Meeting"])
        XCTAssertTrue(report.failures.isEmpty)
    }

    func testOneDeadAccountIsAnAttributableRowAndTheOtherStillAnswers() async {
        let service = SchedulingAvailabilityService(accounts: {
            [
                SchedulingAccount(
                    recordID: "e", title: "Exchange Calendar",
                    providerDisplayName: "Exchange Calendar",
                    fetch: { _ in throw SignedOut() }),
                SchedulingAccount(
                    recordID: "g", title: "Google Calendar",
                    providerDisplayName: "Google Calendar", fetch: { _ in [] }),
            ]
        })
        let report = await service.checkAvailability(
            slots: [slot("2026-08-04T20:00:00Z", "2026-08-05T01:00:00Z")])
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertEqual(report.failures.first?.accountTitle, "Exchange Calendar")
        XCTAssertEqual(report.failures.first?.message, "Sign in again in Properties.")
        XCTAssertFalse(report.slots[0].isBlocked, "the healthy account still answered FREE")
    }

    func testNoAccountsConfiguredIsStated() async {
        let service = SchedulingAvailabilityService(accounts: { [] })
        let report = await service.checkAvailability(
            slots: [slot("2026-08-04T20:00:00Z", "2026-08-05T01:00:00Z")])
        XCTAssertEqual(report.note, "No calendar accounts configured.")
        XCTAssertTrue(report.failures.isEmpty)
    }

    func testAnAllUnresolvedCardIsExplainedAndNoAccountIsEverAsked() async {
        let asked = OSAllocatedUnfairLockBox<Int>(0)
        let service = SchedulingAvailabilityService(accounts: {
            [SchedulingAccount(
                recordID: "g", title: "G", providerDisplayName: "G",
                fetch: { _ in asked.mutate { $0 += 1 }; return [] })]
        })
        let report = await service.checkAvailability(
            slots: [DetectionSlot(phrase: "sometime soon", unresolvedReason: "no date")])
        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(report.slots.count, 1, "the unresolved slot is still a visible row")
        XCTAssertNotNil(report.note)
        XCTAssertNil(report.queried)
    }

    func testTheQueriedWindowIsReportedSoTheOwnerCanSeeWhichDaysWereWalked() async {
        let service = SchedulingAvailabilityService(accounts: {
            [SchedulingAccount(
                recordID: "g", title: "G", providerDisplayName: "G", fetch: { _ in [] })]
        })
        let report = await service.checkAvailability(
            slots: [slot("2026-08-04T20:00:00Z", "2026-08-05T01:00:00Z")])
        XCTAssertNotNil(report.queried)
        XCTAssertTrue(report.hasResolvedSlots)
    }
}

/// A tiny lock box, because the fan-out's closures are `@Sendable` and a test
/// still needs to record what they were handed.
private final class OSAllocatedUnfairLockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value { lock.withLock { storage } }

    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&storage) } }
}

// MARK: - Window wording (`43 §9.2`)

final class SchedulingSlotTextTests: XCTestCase {
    func testAProposalInAForeignZoneShowsBothItsOwnTimesAndTheOwners() {
        let slot = DetectionSlot(
            phrase: "any time after 1pm pst",
            interval: DateInterval(
                start: Fixture.date("2026-08-04T20:00:00Z"),
                end: Fixture.date("2026-08-05T01:00:00Z")),
            timeZoneIdentifier: "America/Los_Angeles")
        let text = SchedulingSlotText.interval(
            slot, localZone: Fixture.central, locale: Fixture.english)
        XCTAssertTrue(text.contains("Tue, Aug 4, 2026"), text)
        XCTAssertTrue(text.contains("1:00 PM – 6:00 PM"), text)
        XCTAssertTrue(text.contains("PDT"), text)
        XCTAssertTrue(text.contains("local"), text)
        XCTAssertTrue(text.contains("10:00 PM – 3:00 AM"), text)
    }

    func testAProposalInTheOwnersOwnZoneDoesNotRepeatItself() {
        let slot = DetectionSlot(
            phrase: "p",
            interval: DateInterval(
                start: Fixture.date("2026-08-04T20:00:00Z"),
                end: Fixture.date("2026-08-04T21:00:00Z")),
            timeZoneIdentifier: "America/Los_Angeles")
        let text = SchedulingSlotText.interval(
            slot, localZone: Fixture.pacific, locale: Fixture.english)
        XCTAssertFalse(text.contains("local"), text)
    }

    func testAssumptionsAreAlwaysStated() {
        let assumed = DetectionSlot(
            phrase: "p",
            interval: DateInterval(
                start: Fixture.date("2026-08-04T20:00:00Z"), duration: 3600),
            assumedTimeZone: true, assumedDuration: true)
        XCTAssertEqual(SchedulingSlotText.assumptions(assumed), "timezone assumed · 1 h assumed")
        XCTAssertEqual(
            SchedulingSlotText.assumptions(DetectionSlot(
                phrase: "p",
                interval: DateInterval(
                    start: Fixture.date("2026-08-04T20:00:00Z"), duration: 3600))),
            "")
    }

    func testVerdictWording() {
        let slot = DetectionSlot(
            phrase: "p",
            interval: DateInterval(
                start: Fixture.date("2026-08-04T20:00:00Z"), duration: 3600))
        XCTAssertEqual(
            SchedulingSlotText.verdict(
                SchedulingSlotAvailability(slot: slot, events: [])),
            "FREE")
        XCTAssertEqual(
            SchedulingSlotText.verdict(SchedulingSlotAvailability(
                slot: slot,
                events: [Fixture.event("A", "2026-08-04T20:00:00Z", "2026-08-04T21:00:00Z")])),
            "BLOCKED — 1 event")
        XCTAssertEqual(
            SchedulingSlotText.verdict(SchedulingSlotAvailability(
                slot: DetectionSlot(phrase: "p", unresolvedReason: "no date"), events: [])),
            "", "an unresolved slot gets no verdict at all")
    }

    func testEventRowWording() {
        let timed = Fixture.event(
            "REI Team Meeting", "2026-08-04T23:30:00Z", "2026-08-05T00:30:00Z",
            calendar: "Calendar", account: "Exchange Calendar")
        XCTAssertEqual(
            SchedulingSlotText.eventTime(timed, in: Fixture.pacific, locale: Fixture.english),
            "4:30 PM – 5:30 PM")
        XCTAssertEqual(
            SchedulingSlotText.eventSource(timed), "Calendar — Exchange Calendar")
        let allDay = Fixture.event(
            "Lena Soccer Camp", "2026-08-04T07:00:00Z", "2026-08-05T07:00:00Z", allDay: true)
        XCTAssertEqual(
            SchedulingSlotText.eventTime(allDay, in: Fixture.pacific, locale: Fixture.english),
            "All day")
        let multiDay = Fixture.event(
            "Camp", "2026-08-04T07:00:00Z", "2026-08-07T07:00:00Z", allDay: true)
        XCTAssertEqual(
            SchedulingSlotText.eventTime(multiDay, in: Fixture.pacific, locale: Fixture.english),
            "All day, 3 days")
    }

    func testDurationWording() {
        let start = Fixture.date("2026-08-04T20:00:00Z")
        XCTAssertEqual(
            SchedulingSlotText.duration(DateInterval(start: start, duration: 3600)), "1 h")
        XCTAssertEqual(
            SchedulingSlotText.duration(DateInterval(start: start, duration: 1800)), "30 min")
        XCTAssertEqual(
            SchedulingSlotText.duration(DateInterval(start: start, duration: 5400)), "1 h 30 min")
        XCTAssertEqual(
            SchedulingSlotText.duration(DateInterval(start: start, duration: 86_400)), "all day")
    }

    func testTheQueriedFooterNamesTheDaysThatWereWalked() {
        let interval = DateInterval(
            start: Fixture.date("2026-08-04T07:00:00Z"),
            end: Fixture.date("2026-08-05T07:00:00Z"))
        XCTAssertEqual(
            SchedulingSlotText.queried(
                interval, localZone: Fixture.pacific, locale: Fixture.english),
            "Checked Aug 4, 2026")
        let wider = DateInterval(
            start: Fixture.date("2026-08-04T07:00:00Z"),
            end: Fixture.date("2026-08-07T07:00:00Z"))
        XCTAssertEqual(
            SchedulingSlotText.queried(wider, localZone: Fixture.pacific, locale: Fixture.english),
            "Checked Aug 4, 2026 – Aug 6, 2026")
    }
}
