import Foundation
import WPSKit

/// The Calendar View's event store (`49 §8`): **cache-first, always
/// revalidating**.
///
/// Owned by `WorkspaceController` beside `scheduling` rather than by the pane, so
/// it survives closing and reopening the window — which is precisely where a
/// cache earns its keep. Nothing is persisted: the cache is in-memory and dies
/// with the process, so ADR-0050 ("live transients, no cache") is preserved in
/// the sense that matters — nothing on disk, and nothing can serve a stale answer
/// across a relaunch.

/// One configured, participating calendar account — with both its queries already
/// bound to the provider that can answer them.
///
/// The bound-closure shape is `SchedulingAccount`'s, and deliberately so
/// (ADR-0128 item 2): the store never sees a provider, so no provider-specific
/// behavior can grow inside it, and a test drives the whole fan-out with plain
/// closures.
struct CalendarAccount: Sendable {
    let recordID: String
    let title: String
    let providerID: String
    let providerDisplayName: String
    /// The narrowed events hook, bound. The `[String]` is an **inclusion** list of
    /// provider-native calendar ids (`49 §6`).
    let fetch: @Sendable ([String], DateInterval) async throws -> [ProviderCalendarEvent]
    /// The listing hook, bound — for the Calendars page's picker.
    let listCalendars: @Sendable () async throws -> [ProviderCalendarListing]

    init(
        recordID: String, title: String, providerID: String, providerDisplayName: String,
        fetch: @escaping @Sendable ([String], DateInterval) async throws
            -> [ProviderCalendarEvent],
        listCalendars: @escaping @Sendable () async throws -> [ProviderCalendarListing]
    ) {
        self.recordID = recordID
        self.title = title
        self.providerID = providerID
        self.providerDisplayName = providerDisplayName
        self.fetch = fetch
        self.listCalendars = listCalendars
    }

    /// What a failure row names. The account's own title when it has one, else the
    /// provider's — an untitled account must still be attributable.
    var displayName: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? providerDisplayName : title
    }
}

/// One event with the account it came from, so it can be keyed to a selection —
/// and therefore to a colour. `ProviderCalendarEvent` carries the calendar id but
/// not the account record, because the *caller* always knows which account it
/// asked; this is where the two are joined.
struct CalendarFetchedEvent: Sendable, Hashable {
    let accountRecordID: String
    let event: ProviderCalendarEvent

    init(accountRecordID: String, event: ProviderCalendarEvent) {
        self.accountRecordID = accountRecordID
        self.event = event
    }

    var key: CalendarSelectionKey {
        CalendarSelectionKey(
            accountRecordID: accountRecordID, calendarID: event.calendarID)
    }
}

/// One visible range's answer — one day in Day view, seven in Week view.
struct CalendarDayResult: Sendable, Equatable {
    /// The range this answers for — carried so a caller can drop a late callback
    /// for a range it has since navigated away from, and so an overnight rollover
    /// cannot paint yesterday (`49 §8.3`).
    var range: DateInterval
    var events: [CalendarFetchedEvent] = []
    /// Reuses `SchedulingAccountFailure` rather than declaring a second failure
    /// type: it is already exactly "which account, and what does the owner do
    /// about it".
    var failures: [SchedulingAccountFailure] = []
    /// nil until discovery has run at least once — so a first paint never claims
    /// "no calendar accounts configured" about accounts it has not looked for yet.
    var accountCount: Int?
    /// A live revalidation is still running behind this answer.
    var isStale = true
    /// Some events on screen came from the cache rather than from this fetch —
    /// which is what keeps `allAccountsFailed` from blanking a grid that still has
    /// good content in it (`49 §11`).
    var hasCachedContent = false

    init(range: DateInterval) {
        self.range = range
    }
}

@MainActor
final class CalendarEventStore {
    typealias AccountSource = @MainActor () async -> [CalendarAccount]

    private let accountSource: AccountSource
    private let timeZone: TimeZone

    /// Keyed by `(account, day)` — **per day even though a fetch covers a whole
    /// range** (`49 §20.4`). Per-account because that is the unit a fetch and a
    /// failure both operate on: a successful account replaces its entries
    /// **wholesale**, and a failed one keeps whatever it had. Per-*day* because
    /// the modes overlap: a week fetched once paints instantly when the owner
    /// switches to Day view, and stepping back to yesterday is free.
    private struct CacheKey: Hashable {
        let accountRecordID: String
        let dayStart: Date
    }

    private struct CachedAccount {
        /// Which calendars this entry was fetched for. A request for a calendar
        /// checked since is *not* covered by it — the entry is still shown, but
        /// the answer is honestly marked stale.
        var calendarIDs: Set<String>
        var events: [CalendarFetchedEvent]
    }

    private var cache: [CacheKey: CachedAccount] = [:]
    private var lastKnownAccountCount: Int?

    /// In flight by `(range, exact request)`, so two callers asking the same thing
    /// join one fetch — and two Calendar Views with *different* selections, or on
    /// *different* ranges, do not silently receive each other's answer.
    private struct RequestKey: Hashable {
        let rangeStart: Date
        let rangeEnd: Date
        /// `accountRecordID` → sorted calendar ids, flattened to a stable string.
        let signature: String
    }

    private var inFlight: [RequestKey: Task<Void, Never>] = [:]
    private var waiting: [RequestKey: [(CalendarDayResult) -> Void]] = [:]

    init(accounts: @escaping AccountSource, timeZone: TimeZone = .current) {
        accountSource = accounts
        self.timeZone = timeZone
    }

    /// Returns the cached answer **immediately** and starts (or joins) a live
    /// revalidation. `onUpdate` fires exactly once, when that revalidation lands.
    ///
    /// Owner decision 5: the cache never answers *instead* of revalidating. There
    /// is deliberately no "cached is fresh enough" branch — a view that painted
    /// from cache and never checked would be indistinguishable from a working one.
    @discardableResult
    func events(
        for selections: [WPCalendarViewPayload.SelectedCalendar],
        on range: DateInterval,
        onUpdate: @MainActor @escaping (CalendarDayResult) -> Void
    ) -> CalendarDayResult {
        let requested = requestedIDsByAccount(selections)
        let key = RequestKey(
            rangeStart: range.start, rangeEnd: range.end, signature: signature(of: requested))
        let days = localDays(covering: range)

        var cached = CalendarDayResult(range: range)
        cached.accountCount = lastKnownAccountCount
        for (accountRecordID, calendarIDs) in requested {
            cached.events += cachedEvents(
                accountRecordID: accountRecordID, calendarIDs: calendarIDs, days: days)
        }
        cached.events.sort(by: Self.ordering)
        cached.hasCachedContent = !cached.events.isEmpty

        // Nothing selected is not a fetch. Answering it live would ask every
        // account for no calendars, once per open, forever.
        guard !requested.isEmpty else {
            var empty = cached
            empty.isStale = false
            Task { [weak self] in
                // Still discover, so "no calendars selected" and "no accounts
                // configured" can be told apart (`49 §11`).
                let accounts = await self?.accountSource() ?? []
                self?.lastKnownAccountCount = accounts.count
                var answer = empty
                answer.accountCount = accounts.count
                onUpdate(answer)
            }
            return empty
        }

        waiting[key, default: []].append(onUpdate)
        if inFlight[key] == nil {
            inFlight[key] = Task { [weak self] in
                guard let self else { return }
                let live = await self.revalidate(requested: requested, range: range)
                self.inFlight[key] = nil
                let callbacks = self.waiting.removeValue(forKey: key) ?? []
                for callback in callbacks { callback(live) }
            }
        }
        return cached
    }

    /// Drops every cached day, so ⌘R after a payload edit cannot paint a
    /// pre-edit answer. Cheap — the cache is one day per account in practice.
    func invalidate() {
        cache.removeAll()
    }

    // MARK: - Internals

    private func requestedIDsByAccount(
        _ selections: [WPCalendarViewPayload.SelectedCalendar]
    ) -> [String: Set<String>] {
        var requested: [String: Set<String>] = [:]
        for selection in selections where selection.isAddressable {
            requested[selection.accountRecordID, default: []].insert(selection.calendarID)
        }
        return requested
    }

    private func signature(of requested: [String: Set<String>]) -> String {
        requested.keys.sorted().map { account in
            account + ":" + (requested[account] ?? []).sorted().joined(separator: ",")
        }.joined(separator: "|")
    }

    /// The whole local days a range touches — the cache's buckets. A range the
    /// pane built is always whole local days already; this also copes with one
    /// that is not, by covering it.
    private func localDays(covering range: DateInterval) -> [DateInterval] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var days: [DateInterval] = []
        var start = calendar.startOfDay(for: range.start)
        // Bounded: a caller asking for a decade would otherwise loop for one.
        while start < range.end, days.count < 400 {
            guard let next = calendar.date(byAdding: .day, value: 1, to: start) else { break }
            days.append(DateInterval(start: start, end: next))
            start = next
        }
        return days
    }

    /// One account's cached events over several days, **deduplicated**.
    ///
    /// A meeting that spans two days is stored in both days' buckets — it has to
    /// be, or a request for either day alone would miss it — so reading a range
    /// would otherwise return it twice and pack it beside itself. Dedup is by the
    /// whole snapshot, so two events collapse only when every field including the
    /// URI matches, and even then only on the *cached* paint: the live answer that
    /// always follows is built from one fetch and never deduplicates.
    private func cachedEvents(
        accountRecordID: String, calendarIDs: Set<String>, days: [DateInterval]
    ) -> [CalendarFetchedEvent] {
        var seen: Set<CalendarFetchedEvent> = []
        var events: [CalendarFetchedEvent] = []
        for day in days {
            guard let entry = cache[
                CacheKey(accountRecordID: accountRecordID, dayStart: day.start)]
            else { continue }
            // Filtered to what is *currently* selected, so unchecking a calendar
            // takes effect on the next paint instead of lingering until the
            // refetch lands.
            for event in entry.events
            where calendarIDs.contains(event.event.calendarID) && seen.insert(event).inserted {
                events.append(event)
            }
        }
        return events
    }

    /// Splits one range fetch into the per-day buckets it covers. A day the range
    /// covers only **partly** is not cached at all: a partial answer that later
    /// paints as if it were the whole day is the one way this cache could lie.
    private func store(
        _ events: [CalendarFetchedEvent], accountRecordID: String,
        calendarIDs: Set<String>, range: DateInterval
    ) {
        for day in localDays(covering: range) where day.start >= range.start && day.end <= range.end {
            cache[CacheKey(accountRecordID: accountRecordID, dayStart: day.start)] =
                CachedAccount(
                    calendarIDs: calendarIDs,
                    events: events.filter { $0.event.start < day.end && $0.event.end > day.start })
        }
    }

    /// One hook call per account, concurrently, each `catch`ed **individually** —
    /// `SchedulingAvailabilityService.fetch` with the slot logic removed. One dead
    /// account can never take down another's answer, not even inside the same
    /// provider.
    private func revalidate(
        requested: [String: Set<String>], range: DateInterval
    ) async -> CalendarDayResult {
        var result = CalendarDayResult(range: range)
        result.isStale = false

        let accounts = await accountSource()
        lastKnownAccountCount = accounts.count
        result.accountCount = accounts.count

        // Only accounts this request actually names. An account with nothing
        // checked is not asked, and is not a failure either.
        let asked = accounts.filter { requested[$0.recordID] != nil }

        enum Answer: Sendable {
            case events(accountRecordID: String, calendarIDs: [String], [ProviderCalendarEvent])
            case failure(accountRecordID: String, SchedulingAccountFailure)
        }

        let answers = await withTaskGroup(of: Answer.self) { group in
            for account in asked {
                let calendarIDs = (requested[account.recordID] ?? []).sorted()
                group.addTask {
                    do {
                        // **One call per account for the whole visible range** —
                        // the hook takes an arbitrary interval, so a week costs
                        // one round trip per account, not seven (`49 §20.4`).
                        let events = try await account.fetch(calendarIDs, range)
                        return .events(
                            accountRecordID: account.recordID, calendarIDs: calendarIDs, events)
                    } catch {
                        // The hook's contract says the message names the fix
                        // ("Sign in again in Properties"), so it is shown as-is.
                        return .failure(
                            accountRecordID: account.recordID,
                            SchedulingAccountFailure(
                                accountTitle: account.displayName,
                                message: error.localizedDescription))
                    }
                }
            }
            var collected: [Answer] = []
            for await answer in group { collected.append(answer) }
            return collected
        }

        for answer in answers {
            switch answer {
            case .events(let accountRecordID, let calendarIDs, let events):
                let fetched = events.map {
                    CalendarFetchedEvent(accountRecordID: accountRecordID, event: $0)
                }
                // Wholesale replacement, day by day: an event deleted at the
                // server has to disappear, which merging would prevent.
                store(
                    fetched, accountRecordID: accountRecordID,
                    calendarIDs: Set(calendarIDs), range: range)
                result.events += fetched
            case .failure(let accountRecordID, let failure):
                result.failures.append(failure)
                // A failed account **keeps its previous cache entries** and
                // contributes a failure row. Showing this morning's known-good
                // events with a visible "this account failed" line beats blanking
                // the column (`49 §8` step 3).
                let retained = cachedEvents(
                    accountRecordID: accountRecordID,
                    calendarIDs: requested[accountRecordID] ?? [],
                    days: localDays(covering: range))
                result.events += retained
                result.hasCachedContent = result.hasCachedContent || !retained.isEmpty
            }
        }

        result.events.sort(by: Self.ordering)
        // A task group finishes in completion order; sorting keeps the footer
        // rows stable across refreshes.
        result.failures.sort {
            $0.accountTitle == $1.accountTitle
                ? $0.message < $1.message
                : $0.accountTitle.localizedStandardCompare($1.accountTitle) == .orderedAscending
        }
        return result
    }

    /// A total order, so two refreshes of the same day never reshuffle the grid.
    private static func ordering(_ a: CalendarFetchedEvent, _ b: CalendarFetchedEvent) -> Bool {
        if a.event.start != b.event.start { return a.event.start < b.event.start }
        if a.event.end != b.event.end { return a.event.end > b.event.end }
        let titles = a.event.title.localizedStandardCompare(b.event.title)
        if titles != .orderedSame { return titles == .orderedAscending }
        if a.accountRecordID != b.accountRecordID { return a.accountRecordID < b.accountRecordID }
        return a.event.calendarID < b.event.calendarID
    }
}

/// The local day to render (`49 §8.2`).
///
/// Recomputed on **every** revalidation, which is the whole answer to the
/// overnight-rollover trap: a window left open past midnight redraws the new day
/// on its next refresh because the day is a parameter, not stored state. No timer,
/// no midnight scheduling (`49 §8.3`).
enum CalendarToday {
    static func day(containing instant: Date, timeZone: TimeZone = .current) -> DateInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: instant)
        let end = calendar.date(byAdding: .day, value: 1, to: start)
            ?? start.addingTimeInterval(86_400)
        return DateInterval(start: start, end: end)
    }
}
