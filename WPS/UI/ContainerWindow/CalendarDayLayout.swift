import Foundation
import WPSKit

/// Everything the Calendar View computes that is not drawing
/// (`49-calendar-view.md §9`). Dependency-free on purpose — no AppKit, no
/// services, no implicit `Date()` — so the minute scale, the overlap packing, the
/// all-day band, the day clipping and the now line are all testable without a
/// window. `CalendarPane.swift` is a thin canvas over the results.

// MARK: - Routing (`49 §10`)

enum CalendarPaneRouting {
    /// Also the persisted `view.default` value (`"pane:shell.calendar"`), so the
    /// object's `defaultViewMode`, the descriptor and the controller all read one
    /// constant.
    static let paneID = "shell.calendar"
    static let paneTitle = "Calendar View"

    /// Offered for a **`WPCalendarView`** and nothing else — and never the
    /// Templates folder's own Calendar View *template*, which has no selection
    /// and could only ever show an empty grid.
    ///
    /// A named function rather than an inline `container is WPCalendarView`
    /// guard inside `ShellObjectProvider`, because that file is deliberately not
    /// compiled into `WPSTests` (it drags in the LLM stack and
    /// `WPSearchService`), and "the pane is offered exactly for a non-template
    /// Calendar View" has to be testable. This is `41 §14.3` verbatim.
    static func offersCalendarView(for container: WPObject & WPContainer) -> Bool {
        guard let view = container as? WPCalendarView else { return false }
        return !view.capabilities.contains(.template)
    }
}

// MARK: - The event a block is drawn from

/// One event, reduced to what the grid needs, with its calendar's colour already
/// resolved. Built by the pane from a `ProviderCalendarEvent` plus the payload's
/// matching selection, so the engine needs no knowledge of either.
struct CalendarDayEvent: Sendable, Hashable {
    let uri: ObjectURI?
    let title: String
    let calendarName: String
    let accountTitle: String
    let start: Date
    let end: Date
    let isAllDay: Bool
    /// `#RRGGBB`, already resolved through the palette — never nil here, so the
    /// canvas has nothing to decide.
    let colorHex: String
    /// The `(account, calendar)` pair, for a stable sort tiebreak.
    let key: CalendarSelectionKey

    init(
        uri: ObjectURI?, title: String, calendarName: String, accountTitle: String,
        start: Date, end: Date, isAllDay: Bool, colorHex: String, key: CalendarSelectionKey
    ) {
        self.uri = uri
        self.title = title
        self.calendarName = calendarName
        self.accountTitle = accountTitle
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.colorHex = colorHex
        self.key = key
    }
}

// MARK: - The layout result

/// One positioned block in the hour grid. Coordinates are **fractions**, not
/// points: `minuteStart`/`minuteEnd` are minutes from the day's start, and
/// `columnFraction`/`widthFraction` are 0…1 across the grid's width. The canvas
/// multiplies by its own geometry, so nothing here depends on a window size.
struct CalendarTimedBlock: Sendable, Hashable {
    let event: CalendarDayEvent
    let minuteStart: Int
    let minuteEnd: Int
    let columnFraction: Double
    let widthFraction: Double
    /// The event began before today — the canvas draws a flat top edge rather
    /// than dropping it (`49 §9.4`).
    let isClippedAtStart: Bool
    /// The event ends after today.
    let isClippedAtEnd: Bool
}

/// One row of the all-day band.
struct CalendarAllDayBlock: Sendable, Hashable {
    let event: CalendarDayEvent
    let row: Int
}

/// Everything the canvas draws for one day.
struct CalendarDayLayoutResult: Sendable, Hashable {
    var timed: [CalendarTimedBlock] = []
    var allDay: [CalendarAllDayBlock] = []
    /// Events the band had no room for, so the canvas can say "+N" rather than
    /// silently omit them.
    var allDayOverflow: Int = 0
    /// Rows the band actually needs, 0 when the day has none — the band collapses
    /// to zero height rather than reserving empty space.
    var allDayRows: Int = 0
    /// Minutes from the day's start to now, or nil when the laid-out day is not
    /// the day `now` falls in (`49 §9.5`).
    var nowMinute: Int?
    /// Where the canvas should scroll on first appearance: one hour before the
    /// day's earliest timed event, or 08:00 when there is none (`49 §9.1`).
    var suggestedScrollMinute: Int = CalendarDayLayout.defaultScrollMinute
}

// MARK: - The engine (`49 §9`)

enum CalendarDayLayout {
    /// A full 00:00–24:00 scrollable body. The reference picture's 05:00–20:00 is
    /// what fit on screen, not a rule: a fixed band would hide a 04:30 flight or
    /// a 22:00 call (`49 §9.1`).
    static let minutesPerDay = 24 * 60
    /// 08:00, the fallback scroll position for a day with no timed event.
    static let defaultScrollMinute = 8 * 60
    /// The band shows at most three rows and then counts the rest, the timeline's
    /// stack-overflow precedent (`41 §7`).
    static let maximumAllDayRows = 3
    /// Minimum block height **in points**, applied when the canvas turns minutes
    /// into a rect (`49 §9.6`) — deliberately *not* a minimum minute extent.
    ///
    /// Inflating a 09:00–09:05 event to 09:00–09:15 so it could be seen would
    /// make it overlap the 09:05 event that follows it, and back-to-back meetings
    /// must not split into columns. So the extents stay true and only the drawn
    /// rect has a floor.
    static let minimumBlockHeight: Double = 14

    /// Half-open overlap — an event ending exactly when the next starts does
    /// **not** overlap it. Back-to-back meetings are the normal case, not a
    /// collision, and splitting them into columns is what makes a calendar view
    /// look broken.
    ///
    /// This is `SchedulingVerdict.overlaps`'s rule, deliberately spelled the same
    /// way rather than re-derived: two different answers to "do these overlap?"
    /// in one codebase is a bug waiting for a Tuesday.
    static func overlaps(_ a: CalendarTimedBlock, _ b: CalendarTimedBlock) -> Bool {
        a.minuteStart < b.minuteEnd && b.minuteStart < a.minuteEnd
    }

    /// A block's vertical extent in points, measured **down from the top of the
    /// grid** (the canvas is flipped, like every other list surface here).
    ///
    /// Where the point floor is applied, and the reason it lives here rather than
    /// inline in `draw(_:)`: it is the one place minutes become geometry, so it is
    /// also the one place a 15-minute event is guaranteed to stay clickable. A
    /// block at the very bottom of the day is nudged *up* to keep its floor rather
    /// than overflowing the grid.
    static func verticalExtent(
        of block: CalendarTimedBlock, gridHeight: Double,
        minimumHeight: Double = minimumBlockHeight
    ) -> (y: Double, height: Double) {
        let scale = gridHeight / Double(minutesPerDay)
        let height = max(Double(block.minuteEnd - block.minuteStart) * scale, minimumHeight)
        let y = min(Double(block.minuteStart) * scale, max(0, gridHeight - height))
        return (y, height)
    }

    /// Lays out one day.
    ///
    /// - `day`: whole local day, start inclusive, end exclusive. Everything is
    ///   measured from `day.start`, so the caller's timezone is the only one that
    ///   matters and the engine never consults `Calendar.current`.
    /// - `now`: injected, never `Date()`, so the now line is testable. A `now`
    ///   outside `day` yields no line at all instead of one pinned to an edge.
    static func layout(
        events: [CalendarDayEvent], day: DateInterval, now: Date? = nil
    ) -> CalendarDayLayoutResult {
        var result = CalendarDayLayoutResult()

        // The providers are asked for events *overlapping* this day, so an event
        // wholly outside it is a provider bug rather than something to render at
        // midnight. Half-open, the same rule as everywhere else.
        let present = events.filter { $0.start < day.end && $0.end > day.start || $0.isAllDay }

        // An all-day event, or a timed one that covers the whole day, goes in the
        // band. **Without this an all-day event becomes a full-height block that
        // swallows the column** (`49 §9.3`) — the single most likely way a
        // "minimal" version ends up unusable the first time a holiday appears.
        let banded = present.filter { $0.isAllDay || coversWholeDay($0, day: day) }
        let timed = present.filter { !($0.isAllDay || coversWholeDay($0, day: day)) }

        let sortedBanded = banded.sorted(by: ordering)
        result.allDay = sortedBanded.prefix(maximumAllDayRows).enumerated().map {
            CalendarAllDayBlock(event: $0.element, row: $0.offset)
        }
        result.allDayOverflow = max(0, sortedBanded.count - maximumAllDayRows)
        result.allDayRows = result.allDay.count

        result.timed = pack(timed.sorted(by: ordering), day: day)

        if let now, now >= day.start, now < day.end {
            result.nowMinute = clampedMinute(from: day.start, to: now)
        }
        // One hour before the earliest timed event, floored at midnight, so the
        // reference picture's framing appears without ever hiding anything.
        if let earliest = result.timed.map(\.minuteStart).min() {
            result.suggestedScrollMinute = max(0, earliest - 60)
        }
        return result
    }

    // MARK: Internals

    /// A timed event that spans the entire day is banded too: laid out in the
    /// grid it would be a 24-hour column of its own, which is the same failure
    /// mode as an all-day event.
    private static func coversWholeDay(_ event: CalendarDayEvent, day: DateInterval) -> Bool {
        event.start <= day.start && event.end >= day.end
    }

    /// Longer first at the same start, then by title, then by calendar — a total
    /// order, so two runs over the same events always produce the same columns.
    /// (`49 §9.2` step 1 asks for start-then-longer-first; the rest is the
    /// tiebreak that makes it deterministic.)
    private static func ordering(_ a: CalendarDayEvent, _ b: CalendarDayEvent) -> Bool {
        if a.start != b.start { return a.start < b.start }
        if a.end != b.end { return a.end > b.end }
        let titles = a.title.localizedStandardCompare(b.title)
        if titles != .orderedSame { return titles == .orderedAscending }
        if a.key.accountRecordID != b.key.accountRecordID {
            return a.key.accountRecordID < b.key.accountRecordID
        }
        return a.key.calendarID < b.key.calendarID
    }

    /// Minutes from `origin` to `date`, clamped into the day. Rounded down, so a
    /// block never starts a pixel earlier than the event does.
    private static func clampedMinute(from origin: Date, to date: Date) -> Int {
        let minutes = Int((date.timeIntervalSince(origin) / 60).rounded(.down))
        return min(max(minutes, 0), minutesPerDay)
    }

    /// The overlap packing (`49 §9.2`), and the visible signature of the owner's
    /// reference picture.
    private static func pack(
        _ events: [CalendarDayEvent], day: DateInterval
    ) -> [CalendarTimedBlock] {
        // Step 0: to minutes, clipped to the day. A block is never dropped for
        // starting yesterday or ending tomorrow, and never laid out off-grid
        // (`49 §9.4`).
        //
        // Real extents are kept **true**: a 09:00–09:05 event stays five minutes,
        // because inflating it to the block minimum would make it overlap the
        // 09:05 event after it and back-to-back must not split into columns. Its
        // *drawn* height gets a floor instead, in `verticalExtent`.
        //
        // A **zero-length** event is the one exception, and it is degenerate data
        // rather than a real duration: "does a zero-width instant overlap the
        // meeting it sits inside?" has no good answer, and answering "no" makes
        // the two draw on top of each other. One minute gives it a real extent so
        // it packs into a column beside that meeting. One minute, not the block
        // minimum, so the guarantee above still holds for everything real.
        var blocks: [CalendarTimedBlock] = events.map { event in
            let start = min(
                clampedMinute(from: day.start, to: event.start), minutesPerDay - 1)
            let end = min(
                max(clampedMinute(from: day.start, to: event.end), start + 1), minutesPerDay)
            return CalendarTimedBlock(
                event: event, minuteStart: start, minuteEnd: end,
                columnFraction: 0, widthFraction: 1,
                isClippedAtStart: event.start < day.start,
                isClippedAtEnd: event.end > day.end)
        }

        // Step 2: cluster into maximal runs where each event overlaps at least
        // one other already in the cluster. A running high-water mark is what
        // makes this transitive: A–B and B–C put A, B and C in one cluster even
        // though A and C do not touch, which is what keeps them from being
        // assigned the same column.
        var index = 0
        while index < blocks.count {
            var clusterEnd = index + 1
            var high = blocks[index].minuteEnd
            while clusterEnd < blocks.count, blocks[clusterEnd].minuteStart < high {
                high = max(high, blocks[clusterEnd].minuteEnd)
                clusterEnd += 1
            }
            layOutCluster(&blocks, range: index..<clusterEnd)
            index = clusterEnd
        }
        return blocks
    }

    /// Steps 3 and 4 for one cluster: lowest free column, then expand right.
    private static func layOutCluster(
        _ blocks: inout [CalendarTimedBlock], range: Range<Int>
    ) {
        guard range.count > 1 else {
            // A lone event owns the full width — no cluster, no division.
            return
        }
        // Step 3: the lowest column index whose current occupant has already
        // ended. Half-open, so a 10:00 event takes the column a 09:00–10:00 one
        // just vacated.
        var columnEnds: [Int] = []
        var columnOf: [Int: Int] = [:]
        for i in range {
            let block = blocks[i]
            if let free = columnEnds.firstIndex(where: { $0 <= block.minuteStart }) {
                columnEnds[free] = block.minuteEnd
                columnOf[i] = free
            } else {
                columnEnds.append(block.minuteEnd)
                columnOf[i] = columnEnds.count - 1
            }
        }
        let columns = columnEnds.count
        guard columns > 1 else { return }

        // Step 4: expand right into columns that are free for this event's whole
        // extent, so a lone event beside a pair does not render at one-third
        // width. Checked against the *other* events' real columns rather than the
        // running high-water marks, which is the only way to know a column is
        // free for the entire span rather than merely at the start.
        for i in range {
            let block = blocks[i]
            let mine = columnOf[i] ?? 0
            var span = 1
            var candidate = mine + 1
            while candidate < columns {
                let blocked = range.contains { other in
                    other != i && columnOf[other] == candidate
                        && overlaps(blocks[other], block)
                }
                if blocked { break }
                span += 1
                candidate += 1
            }
            let width = 1.0 / Double(columns)
            blocks[i] = CalendarTimedBlock(
                event: block.event, minuteStart: block.minuteStart, minuteEnd: block.minuteEnd,
                columnFraction: Double(mine) * width,
                widthFraction: Double(span) * width,
                isClippedAtStart: block.isClippedAtStart,
                isClippedAtEnd: block.isClippedAtEnd)
        }
    }
}

// MARK: - The strings (`49 §11`)

/// Every state the view can be in, stated — never silent. An empty grid because
/// nothing is selected, an empty grid because there are no events, and an empty
/// grid because every account failed are **three different answers**, and
/// showing the same blank thing for all three is the bug this enum exists to
/// prevent.
enum CalendarDayStatus: Sendable, Equatable {
    /// Nothing checked yet — the state a freshly torn-off view is in.
    case nothingSelected
    /// No calendar provider has a configured account at all.
    case noAccounts
    /// Selected calendars, and a real answer: this many events over the visible
    /// days. `dayCount` only chooses the wording of an *empty* answer — "today"
    /// is wrong on a week, and "in this period" is stilted on a day.
    case events(count: Int, dayCount: Int)
    /// Every account that could have answered failed, and there was nothing
    /// cached to fall back on.
    case allAccountsFailed

    var message: String? {
        switch self {
        case .nothingSelected:
            return "No calendars selected. Choose calendars in Properties."
        case .noAccounts:
            return "No calendar accounts configured."
        case .allAccountsFailed:
            return "No calendar could be reached."
        case .events(let count, let dayCount):
            // An empty day is a real answer, not an error: the grid and the now
            // line say "you have nothing today", which is information.
            guard count == 0 else { return nil }
            return dayCount <= 1 ? "Nothing scheduled today." : "Nothing scheduled."
        }
    }

    /// Which of the four states applies. One function, so the pane cannot invent
    /// a fifth or pick the wrong one.
    ///
    /// `accountCount` is **optional**: nil means discovery has not run yet, and a
    /// first paint must not claim "no calendar accounts configured" about accounts
    /// it has not looked for. `nil == 0` is false, which is exactly that.
    static func resolve(
        selectedCount: Int, accountCount: Int?, eventCount: Int,
        failureCount: Int, hasCachedContent: Bool, dayCount: Int = 1
    ) -> CalendarDayStatus {
        if accountCount == 0 { return .noAccounts }
        if selectedCount == 0 { return .nothingSelected }
        // "Every account failed" only when nothing survived to show. With cached
        // events on screen the honest answer is the events plus the footer rows
        // naming what failed — blanking the grid would throw away good content.
        if let accountCount, failureCount >= accountCount, failureCount > 0,
           eventCount == 0, !hasCachedContent {
            return .allAccountsFailed
        }
        return .events(count: eventCount, dayCount: dayCount)
    }
}

/// The header and tooltip wording. Formatters constructed **fresh per call** —
/// never a cached `static let` (`DateFormatter` is not `Sendable`; the
/// People/URL/RT precedent).
enum CalendarDayText {
    /// "Tue" / "4" for the reference picture's stacked header.
    static func weekday(
        _ day: Date, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        formatter("EEE", timeZone, locale).string(from: day)
    }

    static func dayNumber(
        _ day: Date, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        formatter("d", timeZone, locale).string(from: day)
    }

    /// "Tuesday, August 4, 2026" — the visible answer to "which day am I looking
    /// at?", which is what makes the overnight rollover self-evident (`49 §8.3`).
    static func fullDate(
        _ day: Date, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        formatter("EEEE, MMMM d, yyyy", timeZone, locale).string(from: day)
    }

    /// "07:00 – 08:30", or "All day".
    static func timeRange(
        _ event: CalendarDayEvent, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        guard !event.isAllDay else { return "All day" }
        let clock = formatter("h:mm a", timeZone, locale)
        return clock.string(from: event.start) + " – " + clock.string(from: event.end)
    }

    /// The block tooltip: title, time range, then calendar — account (`49 §10`).
    static func tooltip(
        _ event: CalendarDayEvent, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        [
            event.title,
            timeRange(event, timeZone: timeZone, locale: locale),
            "\(event.calendarName) — \(event.accountTitle)",
        ].joined(separator: "\n")
    }

    /// The hour-gutter label, "13:00" or "1 PM" per locale.
    static func hourLabel(
        hour: Int, day: Date, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = calendar.date(byAdding: .hour, value: hour, to: day)
            ?? day.addingTimeInterval(Double(hour) * 3600)
        return formatter("j:mm", timeZone, locale).string(from: date)
    }

    private static func formatter(
        _ format: String, _ zone: TimeZone, _ locale: Locale
    ) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        // `j` is a skeleton, not a pattern: it resolves to the locale's own
        // 12/24-hour hour field, which is why the gutter needs `dateFormat` for
        // fixed formats and a template for the clock.
        if format.contains("j") {
            formatter.setLocalizedDateFormatFromTemplate(format)
        } else {
            formatter.dateFormat = format
        }
        return formatter
    }
}
