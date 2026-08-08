import Foundation

/// One event on one calendar of one configured account, overlapping a requested
/// interval (`43 §6`).
///
/// A **snapshot**: the provider performs no I/O after returning it, so the shell
/// can sort, group and render freely. `uri` is the provider's own event object
/// when it has one, which is what makes a blocking row openable.
public struct ProviderCalendarEvent: Sendable, Hashable {
    public let uri: ObjectURI?
    public let title: String
    /// "Calendar", "Lena Soccer" — the calendar as the owner named it.
    public let calendarName: String
    /// The configured account object's title, so a block is attributable to the
    /// account it came from even when two accounts mirror the same meeting.
    public let accountTitle: String
    /// For an all-day event these are **local-day boundaries** — normalizing the
    /// provider's wire quirk is the provider's job, because only it knows the
    /// quirk (Google: date-only strings; Exchange: midnight-to-midnight UTC).
    /// The shell's overlap rule then needs no per-provider knowledge.
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    /// Provider-native and lowercased ("tentative", "cancelled", "oof"). The
    /// shell labels it; it never interprets it beyond display (`43 §7.1`).
    public let status: String?
    /// The provider-native calendar id, pairing with the `accountRecordID` the
    /// event was fetched for (`49 §5.1`).
    ///
    /// Required rather than cosmetic: a Calendar View colours a block by the
    /// calendar it sits on, and `calendarName` cannot key that — names collide
    /// across accounts ("Calendar" exists in both Google and Exchange), and the
    /// selection payload is keyed by id. Defaulted in the init so a provider
    /// that has not adopted it still compiles; both calendar providers pass a
    /// real id.
    public let calendarID: String

    public init(
        uri: ObjectURI?,
        title: String,
        calendarName: String,
        accountTitle: String,
        start: Date,
        end: Date,
        isAllDay: Bool,
        status: String? = nil,
        calendarID: String = ""
    ) {
        self.uri = uri
        self.title = title
        self.calendarName = calendarName
        self.accountTitle = accountTitle
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.status = status
        self.calendarID = calendarID
    }
}

/// One calendar on one configured account, for a picker (`49 §5`).
///
/// Name and id only: the colour a Calendar View paints a calendar in is the
/// **owner's** choice (`49 §2` decision 7), so neither provider has to read
/// Google's `backgroundColor` or Graph's `hexColor`, and neither has to agree
/// with the other about what those mean.
public struct ProviderCalendarListing: Sendable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// The window one calendar search fetches over (`45 §4`).
///
/// A calendar has no natural "all": Google's `events.list` expands recurrences
/// only over a bounded range, and Graph's `calendarView` *requires* start/end.
/// So every query must name a window. The owner's rule (`45 §12` decision 1) is
/// **±2 years by default, overridden from the Criteria page's own Start
/// field** — no new setting, and that criterion does double duty as the fetch
/// bound *and* as an ordinary criterion in the exact pass, which is IMAP's date
/// pattern (`37 §8.4`).
///
/// Pure, and in the kit on purpose: the two calendar providers are twins in
/// separate bundles, and a rule whose whole point is that they behave
/// identically must not be copy-pasted twice. Additive type only — no protocol
/// requirement changes, so `apiVersion` is unaffected.
public enum CalendarSearchWindow {
    /// ±2 years. Deliberately generous: the common searches ("that review
    /// meeting", "when did I see them") land well inside it.
    public static let defaultSpanDays = 730
    /// The widest span any criterion can ask for. Same magnitude as a calendar
    /// account's own `maximumDays`; without it `between 1900/01/01 and
    /// 2100/01/01` fans one weekly series into five-figure instances *per
    /// calendar*.
    public static let maximumSpanDays = 3650

    public struct Resolution: Sendable, Hashable {
        public let interval: DateInterval
        /// No group named a Start bound that could move the window, so this is
        /// purely the default span. Worth saying out loud (`45 §4.2`): an event
        /// outside it is absent although no criterion excluded it.
        public let isDefault: Bool
        /// The requested span exceeded `maximumSpanDays` and was cut to the most
        /// recent `maximumSpanDays` of it.
        public let wasClamped: Bool

        public init(interval: DateInterval, isDefault: Bool, wasClamped: Bool) {
            self.interval = interval
            self.isDefault = isDefault
            self.wasClamped = wasClamped
        }
    }

    /// `groups` are the query's groups for **this provider's event class**;
    /// `startFieldID` is that class's Start field. `now` is injectable so the
    /// whole rule is testable against a fixed instant.
    public static func resolve(
        groups: [SearchCriteriaGroup],
        startFieldID: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Resolution {
        let defaultLower = shift(now, days: -defaultSpanDays, calendar: calendar)
        let defaultUpper = shift(now, days: defaultSpanDays, calendar: calendar)

        var lowers: [Date] = []
        var uppers: [Date] = []
        var sawExplicit = false

        for group in groups {
            let bounds = self.bounds(
                of: group, startFieldID: startFieldID, now: now, calendar: calendar)
            if bounds.isExplicit { sawExplicit = true }
            // nil = an inverted explicit range, which matches nothing anyway;
            // it contributes no window rather than widening one.
            guard let interval = materialize(
                bounds, defaultLower: defaultLower, defaultUpper: defaultUpper,
                calendar: calendar)
            else { continue }
            lowers.append(interval.start)
            uppers.append(interval.end)
        }

        // Groups are a union (`37 §5.2`), so the window is the union too.
        var lower = lowers.min() ?? defaultLower
        let upper = max(uppers.max() ?? defaultUpper, lower)

        var wasClamped = false
        let earliest = shift(upper, days: -maximumSpanDays, calendar: calendar)
        if lower < earliest {
            // Anchored at the upper bound, so the most recent decade wins.
            lower = earliest
            wasClamped = true
        }

        return Resolution(
            interval: DateInterval(start: lower, end: upper),
            isDefault: !sawExplicit,
            wasClamped: wasClamped)
    }

    /// A human phrase for the resolved window, for the activity line that keeps
    /// it from ever being silent (`45 §4.2`).
    public static func description(
        of resolution: Resolution, calendar: Calendar = .current
    ) -> String {
        let from = FindDateBounds.text(for: resolution.interval.start, calendar: calendar)
        let to = FindDateBounds.text(for: resolution.interval.end, calendar: calendar)
        var text = "\(from) – \(to)"
        if resolution.wasClamped {
            text += ", capped at \(maximumSpanDays / 365) years"
        } else if resolution.isDefault {
            text += "; add a Start criterion to widen"
        }
        return text
    }

    // MARK: - Internals

    private struct Bounds {
        var lower: Date?
        var upper: Date?
        var isExplicit: Bool { lower != nil || upper != nil }
    }

    private static func bounds(
        of group: SearchCriteriaGroup, startFieldID: String, now: Date, calendar: Calendar
    ) -> Bounds {
        // A date criterion cannot narrow a **Match Any** group: a sibling
        // criterion can match an event outside it, so the group stays
        // unbounded and contributes the default window.
        guard group.conjunction == .all else { return Bounds() }
        var bounds = Bounds()
        for criterion in group.criteria where criterion.fieldID == startFieldID {
            switch criterion.op {
            case .dateRange:
                // Several Start criteria in one Match-All group intersect.
                if let lower = FindDateBounds.parseDay(criterion.value, calendar: calendar) {
                    bounds.lower = bounds.lower.map { Swift.max($0, lower) } ?? lower
                }
                if let day = FindDateBounds.parseDay(
                    criterion.secondValue ?? "", calendar: calendar),
                    let until = FindDateBounds.exclusiveUpper(ofDay: day, calendar: calendar)
                {
                    bounds.upper = bounds.upper.map { Swift.min($0, until) } ?? until
                }
            case .withinLast:
                guard let hours = Double(
                    criterion.value.trimmingCharacters(in: .whitespaces)), hours > 0
                else { continue }
                // `withinLast` bounds only the past: the evaluator tests
                // `date >= now - hours`, so future events satisfy it too.
                let lower = now.addingTimeInterval(-hours * 3600)
                bounds.lower = bounds.lower.map { Swift.max($0, lower) } ?? lower
            default:
                continue
            }
        }
        return bounds
    }

    /// An **open** side fills from the default window's corresponding edge —
    /// unless that would invert the range, in which case the defaulted edge
    /// moves to the explicit bound's own default span. So
    /// `between <empty> and 2010/12/31` is the two years *before* that date
    /// rather than an empty range, and `between 2005/01/01 and <empty>` sweeps
    /// 2005 → now + 2 years.
    private static func materialize(
        _ bounds: Bounds, defaultLower: Date, defaultUpper: Date, calendar: Calendar
    ) -> DateInterval? {
        switch (bounds.lower, bounds.upper) {
        case (nil, nil):
            return DateInterval(start: defaultLower, end: defaultUpper)
        case (.some(let lower), nil):
            return DateInterval(
                start: lower,
                end: Swift.max(defaultUpper, shift(lower, days: defaultSpanDays, calendar: calendar)))
        case (nil, .some(let upper)):
            return DateInterval(
                start: Swift.min(
                    defaultLower, shift(upper, days: -defaultSpanDays, calendar: calendar)),
                end: upper)
        case (.some(let lower), .some(let upper)):
            return lower <= upper ? DateInterval(start: lower, end: upper) : nil
        }
    }

    private static func shift(_ date: Date, days: Int, calendar: Calendar) -> Date {
        calendar.date(byAdding: .day, value: days, to: date)
            ?? date.addingTimeInterval(Double(days) * 86_400)
    }
}
