import Foundation
import WPSKit

/// One configured, participating calendar account — with its query already bound
/// to the provider that can answer it (`43 §8.1`).
///
/// The bound-closure shape is deliberate and copied from `DetectionSubject`
/// (ADR-0128 item 2): the service never sees a provider, so no provider-specific
/// behavior can grow inside it, and a test drives the whole fan-out with plain
/// closures.
struct SchedulingAccount: Sendable {
    let recordID: String
    let title: String
    let providerDisplayName: String
    let fetch: @Sendable (DateInterval) async throws -> [ProviderCalendarEvent]

    init(
        recordID: String, title: String, providerDisplayName: String,
        fetch: @escaping @Sendable (DateInterval) async throws -> [ProviderCalendarEvent]
    ) {
        self.recordID = recordID
        self.title = title
        self.providerDisplayName = providerDisplayName
        self.fetch = fetch
    }

    /// What a failure row names. The account's own title when it has one, else
    /// the provider's — an untitled account must still be attributable.
    var displayName: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? providerDisplayName : title
    }
}

/// Which of a provider's abstract records are askable (`43 §8.1` step 2).
///
/// Pure, because the interesting part is a rule rather than the SQL: a
/// **template** record is a tear-off source sitting in the Templates folder, not
/// a configured account, and asking it would produce a guaranteed
/// not-configured failure row on every single check.
enum SchedulingAccountDiscovery {
    struct Candidate: Sendable, Hashable {
        let recordID: String
        let title: String
        let isTemplate: Bool

        init(recordID: String, title: String, isTemplate: Bool) {
            self.recordID = recordID
            self.title = title
            self.isTemplate = isTemplate
        }
    }

    static func participating(_ candidates: [Candidate]) -> [Candidate] {
        var seen = Set<String>()
        return candidates.filter { candidate in
            guard !candidate.isTemplate else { return false }
            return seen.insert(candidate.recordID).inserted
        }
    }
}

/// The one covering interval every account is asked for (`43 §4`, `§8.1`).
enum SchedulingCovering {
    /// A garbage slot must not trigger a year-long walk across every calendar of
    /// every account. Reported as a service-level note, never silently clamped —
    /// a clamped answer would say "Free" about days it never looked at.
    static let maximumDays = 366

    enum Outcome: Sendable, Equatable {
        case nothingResolved
        case interval(DateInterval)
        case tooLong(days: Int)
    }

    /// The union of the resolved slots' intervals, expanded to **whole local
    /// days** — so an all-day event on a slot's day is always inside the queried
    /// window, whatever the provider's own day boundaries look like.
    static func interval(
        for slots: [DetectionSlot], timeZone: TimeZone = .current
    ) -> Outcome {
        let intervals = slots.compactMap { $0.isResolved ? $0.interval : nil }
        guard let earliest = intervals.map(\.start).min(),
              let latest = intervals.map(\.end).max()
        else { return .nothingResolved }
        let start = DetectionSlotResolver.dayStart(of: earliest, in: timeZone)
        // The end is exclusive, so the last day is covered by taking the *next*
        // midnight after it. An interval ending exactly at midnight therefore
        // does not drag in a whole extra day.
        var end = DetectionSlotResolver.dayStart(of: latest, in: timeZone)
        if end < latest || end == start {
            end = DetectionSlotResolver.dayStart(of: latest, in: timeZone, addingDays: 1)
        }
        let days = Int((end.timeIntervalSince(start) / 86_400).rounded(.up))
        guard days <= maximumDays else { return .tooLong(days: days) }
        return .interval(DateInterval(start: start, end: end))
    }
}

/// The blocked/free rules (`43 §8.2`, `§8.3`). One pure type, on purpose: owner
/// decision 4 is "everything overlapping blocks", and the named first refinement
/// (demoting cancelled or declined events to non-blocking) is a one-line change
/// **here** and nowhere else.
enum SchedulingVerdict {
    /// Half-open intersection. An event ending exactly at the slot's start — or
    /// starting exactly at its end — does **not** overlap: back-to-back meetings
    /// are the normal case, not a block.
    static func overlaps(slot: DateInterval, event: ProviderCalendarEvent) -> Bool {
        event.start < slot.end && event.end > slot.start
    }

    static func blockingEvents(
        for slot: DetectionSlot, in events: [ProviderCalendarEvent]
    ) -> [ProviderCalendarEvent] {
        guard slot.isResolved, let interval = slot.interval else { return [] }
        return events
            .filter { overlaps(slot: interval, event: $0) }
            .sorted {
                $0.start == $1.start
                    ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                    : $0.start < $1.start
            }
    }

    /// Owner decision 4: everything overlapping blocks, including all-day events
    /// and tentative or cancelled invitations. The per-account calendar checklist
    /// is what makes that livable — unchecking "United States holidays" beats
    /// special-casing all-day events in code.
    static func isBlocked(_ events: [ProviderCalendarEvent]) -> Bool { !events.isEmpty }

    /// Statuses that are simply "this is a normal meeting on your calendar".
    /// Labeling them would turn every row into noise; the point of a label is
    /// that a *questionable* block is attributable.
    private static let unremarkableStatuses: Set<String> = [
        "confirmed", "accepted", "organizer", "busy", "none", "notresponded",
        "not_responded", "notresponse",
    ]

    /// Display labels for one row, so a block the owner disagrees with is always
    /// explained. Unknown provider statuses pass through capitalized rather than
    /// being swallowed — the shell labels, it never interprets (`43 §7.1`).
    static func labels(for event: ProviderCalendarEvent) -> [String] {
        var labels: [String] = []
        if event.isAllDay { labels.append("All day") }
        let status = (event.status ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !status.isEmpty, !unremarkableStatuses.contains(status) else { return labels }
        switch status {
        case "tentative", "tentativelyaccepted", "tentatively_accepted":
            labels.append("Tentative")
        case "cancelled", "canceled":
            labels.append("Cancelled")
        case "declined":
            labels.append("Declined")
        case "oof":
            labels.append("Out of office")
        case "workingelsewhere", "working_elsewhere":
            labels.append("Working elsewhere")
        default:
            labels.append(status.prefix(1).uppercased() + status.dropFirst())
        }
        return labels
    }
}

/// One proposed slot and what every participating calendar said about it.
struct SchedulingSlotAvailability: Sendable, Equatable {
    let slot: DetectionSlot
    let events: [ProviderCalendarEvent]

    var isBlocked: Bool { SchedulingVerdict.isBlocked(events) }
}

struct SchedulingAccountFailure: Sendable, Hashable {
    let accountTitle: String
    let message: String
}

/// The whole answer for one card. Live-only: nothing here is cached or persisted,
/// and Refresh re-runs the entire query (`43 §8.1` step 4).
struct SchedulingReport: Sendable, Equatable {
    var slots: [SchedulingSlotAvailability] = []
    var failures: [SchedulingAccountFailure] = []
    /// The covering interval actually asked for, when one was.
    var queried: DateInterval?
    var accountCount = 0
    /// A service-level statement the window shows instead of verdicts: no
    /// accounts configured, nothing resolvable, or a span too wide to walk.
    var note: String?

    var hasResolvedSlots: Bool { slots.contains { $0.slot.isResolved } }
}

/// Every string the Scheduling Window renders (`43 §9.2`), kept pure and beside
/// the rules it describes so the wording is pinned by tests rather than read off
/// a screenshot.
///
/// Formatters are constructed **fresh per call** throughout — never a cached
/// `static let` (`DateFormatter` is not `Sendable`; the People/URL/RT precedent).
enum SchedulingSlotText {
    /// "Tue, Aug 4, 2026 · 1:00 – 6:00 PM PDT · 4:00 – 9:00 PM local".
    ///
    /// The source zone leads, because that is how the message worded it; the
    /// owner's own times follow only when the two zones actually differ that day.
    static func interval(
        _ slot: DetectionSlot, localZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        guard let interval = slot.interval else { return "" }
        let zone = slot.timeZoneIdentifier.flatMap { TimeZone(identifier: $0) } ?? localZone
        var text = describe(interval, in: zone, locale: locale, includingDate: true)
        if let abbreviation = zone.abbreviation(for: interval.start) {
            text += " " + abbreviation
        }
        if zone.secondsFromGMT(for: interval.start) != localZone.secondsFromGMT(for: interval.start) {
            text += " · "
                + describe(interval, in: localZone, locale: locale, includingDate: false)
                + " local"
        }
        return text
    }

    /// What had to be assumed to get an interval at all — always shown, so a
    /// resolution the message never actually stated is never presented as
    /// certain.
    static func assumptions(_ slot: DetectionSlot) -> String {
        var notes: [String] = []
        if slot.assumedTimeZone { notes.append("timezone assumed") }
        if slot.assumedDuration, let interval = slot.interval {
            notes.append(duration(interval) + " assumed")
        }
        return notes.joined(separator: " · ")
    }

    static func verdict(_ availability: SchedulingSlotAvailability) -> String {
        guard availability.slot.isResolved else { return "" }
        guard availability.isBlocked else { return "FREE" }
        let count = availability.events.count
        return "BLOCKED — \(count) event\(count == 1 ? "" : "s")"
    }

    /// One blocking event's time, rendered in the **slot's** zone so it lines up
    /// with the proposal directly above it.
    static func eventTime(
        _ event: ProviderCalendarEvent, in zone: TimeZone, locale: Locale = .current
    ) -> String {
        guard !event.isAllDay else {
            let days = Int((event.end.timeIntervalSince(event.start) / 86_400).rounded())
            guard days > 1 else { return "All day" }
            return "All day, \(days) days"
        }
        return describe(
            DateInterval(start: event.start, end: max(event.end, event.start)),
            in: zone, locale: locale, includingDate: false)
    }

    static func eventSource(_ event: ProviderCalendarEvent) -> String {
        "\(event.calendarName) — \(event.accountTitle)"
    }

    /// The queried window, for the window's own footer: the owner should be able
    /// to see exactly which days were walked.
    static func queried(
        _ interval: DateInterval, localZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let day = formatter("MMM d, yyyy", localZone, locale)
        let last = interval.end.addingTimeInterval(-1)
        let from = day.string(from: interval.start)
        let to = day.string(from: last)
        return from == to ? "Checked \(from)" : "Checked \(from) – \(to)"
    }

    static func duration(_ interval: DateInterval) -> String {
        let seconds = interval.duration
        if seconds >= 86_400 {
            let days = Int((seconds / 86_400).rounded())
            return days == 1 ? "all day" : "\(days) days"
        }
        let minutes = Int((seconds / 60).rounded())
        if minutes % 60 == 0 { return "\(minutes / 60) h" }
        guard minutes > 60 else { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }

    private static func describe(
        _ interval: DateInterval, in zone: TimeZone, locale: Locale, includingDate: Bool
    ) -> String {
        let dayFormat = formatter("EEE, MMM d, yyyy", zone, locale)
        let clock = formatter("h:mm a", zone, locale)
        let startDay = DetectionSlotResolver.dayStart(of: interval.start, in: zone)
        let endDay = DetectionSlotResolver.dayStart(of: interval.end, in: zone)
        let isWholeDays = interval.start == startDay && interval.end == endDay
        if isWholeDays {
            guard includingDate else { return "all day" }
            let last = DetectionSlotResolver.dayStart(of: interval.end, in: zone, addingDays: -1)
            return startDay == last
                ? dayFormat.string(from: startDay) + " · all day"
                : dayFormat.string(from: startDay) + " – " + dayFormat.string(from: last)
                    + " · all day"
        }
        let sameDay = startDay == endDay
            || interval.end == DetectionSlotResolver.dayStart(
                of: interval.start, in: zone, addingDays: 1)
        let times = clock.string(from: interval.start) + " – " + clock.string(from: interval.end)
        guard includingDate else {
            return sameDay
                ? times
                : times + " (" + dayFormat.string(from: interval.end) + ")"
        }
        guard sameDay else {
            return dayFormat.string(from: interval.start) + " "
                + clock.string(from: interval.start) + " – "
                + dayFormat.string(from: interval.end) + " " + clock.string(from: interval.end)
        }
        return dayFormat.string(from: startDay) + " · " + times
    }

    private static func formatter(
        _ format: String, _ zone: TimeZone, _ locale: Locale
    ) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter
    }
}

/// Asks every configured calendar account about one card's slots (`43 §8.1`).
///
/// `@MainActor`, owned by `WorkspaceController` beside the detection engine. One
/// hook call per account record, concurrently, each `catch`ed **individually** —
/// one dead account can never take down another's answer, not even inside the
/// same provider.
@MainActor
final class SchedulingAvailabilityService {
    typealias AccountSource = @MainActor () async -> [SchedulingAccount]

    private let accountSource: AccountSource

    init(accounts: @escaping AccountSource) {
        accountSource = accounts
    }

    func checkAvailability(
        slots: [DetectionSlot],
        progress: (@MainActor (Int) -> Void)? = nil
    ) async -> SchedulingReport {
        var report = SchedulingReport()
        // Unresolved slots are rows too: the window states *why* nothing could be
        // checked, which beats a silently missing section (`43 §9.2`).
        report.slots = slots.map { SchedulingSlotAvailability(slot: $0, events: []) }

        switch SchedulingCovering.interval(for: slots) {
        case .nothingResolved:
            report.note = slots.isEmpty
                ? "This detection proposed no times."
                : "None of the proposed times could be resolved to a date, so nothing was checked."
            return report
        case .tooLong(let days):
            report.note = "The proposed times span \(days) days — too wide to check "
                + "(the limit is \(SchedulingCovering.maximumDays))."
            return report
        case .interval(let covering):
            report.queried = covering
            let accounts = await accountSource()
            report.accountCount = accounts.count
            progress?(accounts.count)
            guard !accounts.isEmpty else {
                report.note = "No calendar accounts configured."
                return report
            }
            let answers = await fetch(covering, from: accounts)
            report.failures = answers.failures
            report.slots = slots.map {
                SchedulingSlotAvailability(
                    slot: $0,
                    events: SchedulingVerdict.blockingEvents(for: $0, in: answers.events))
            }
            return report
        }
    }

    private struct Answers {
        var events: [ProviderCalendarEvent] = []
        var failures: [SchedulingAccountFailure] = []
    }

    private func fetch(
        _ interval: DateInterval, from accounts: [SchedulingAccount]
    ) async -> Answers {
        enum AccountAnswer: Sendable {
            case events([ProviderCalendarEvent])
            case failure(SchedulingAccountFailure)
        }
        let results = await withTaskGroup(of: AccountAnswer.self) { group in
            for account in accounts {
                group.addTask {
                    do {
                        return .events(try await account.fetch(interval))
                    } catch {
                        // The hook's contract says the message names the fix
                        // ("Sign in again in Properties"), so it is shown as-is.
                        return .failure(SchedulingAccountFailure(
                            accountTitle: account.displayName,
                            message: error.localizedDescription))
                    }
                }
            }
            var collected: [AccountAnswer] = []
            for await result in group { collected.append(result) }
            return collected
        }
        var answers = Answers()
        for result in results {
            switch result {
            case .events(let events): answers.events += events
            case .failure(let failure): answers.failures.append(failure)
            }
        }
        // A task group finishes in completion order; sorting keeps the window
        // stable across refreshes.
        answers.failures.sort {
            $0.accountTitle == $1.accountTitle
                ? $0.message < $1.message
                : $0.accountTitle.localizedStandardCompare($1.accountTitle) == .orderedAscending
        }
        return answers
    }
}
