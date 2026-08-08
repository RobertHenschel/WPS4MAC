import CoreGraphics
import Foundation

/// The multi-day half of the Calendar View (`49 §20`): which days a mode shows,
/// how an arrow moves, how the visible days map to grid columns, and the little
/// month grid in the sidebar.
///
/// Dependency-free like `CalendarDayLayout.swift` — no AppKit, no services, and
/// never an implicit `Date()` or `Calendar.current` — so every rule here is
/// testable without a window. `CalendarPane.swift` is the canvas over it.

// MARK: - Which days a mode shows (`49 §20.1`)

enum CalendarRange {
    /// **Monday**, always, in every mode and in the sidebar month — the owner
    /// asked for "work week Mo to Fr" and "full week Monday to Sunday", and
    /// `Calendar.current`'s own `firstWeekday` is Sunday in en_US. Deriving it
    /// from the locale would silently give an American install a Sunday-first
    /// week, so it is fixed rather than inferred.
    static let firstWeekday = 2

    /// The one calendar every calculation here uses: Gregorian, the caller's
    /// zone, Monday-first.
    static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = firstWeekday
        return calendar
    }

    /// The whole local days a mode shows for an anchor date, in order.
    ///
    /// Day and 3 Days start **on the anchor's own day** (the owner's "3 day
    /// starting today"); Work Week and Week start on the Monday of the anchor's
    /// week, so the same week answers for every day inside it — a Wednesday and
    /// the Friday after it show the *same* five columns, which is what makes the
    /// mini month's highlight meaningful.
    static func days(
        mode: CalendarViewMode, anchor: Date, timeZone: TimeZone = .current
    ) -> [DateInterval] {
        let calendar = calendar(timeZone)
        let start = mode.startsOnWeekBoundary
            ? weekStart(of: anchor, timeZone: timeZone)
            : calendar.startOfDay(for: anchor)
        return (0..<mode.dayCount).compactMap { offset in
            guard let dayStart = calendar.date(byAdding: .day, value: offset, to: start),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)
            else { return nil }
            return DateInterval(start: dayStart, end: dayEnd)
        }
    }

    /// The Monday of the anchor's week. A **Sunday belongs to the week that
    /// started the Monday before it** (the ISO rule), which is what "Monday to
    /// Sunday" means and the opposite of what a Sunday-first calendar answers.
    static func weekStart(of anchor: Date, timeZone: TimeZone = .current) -> Date {
        let calendar = calendar(timeZone)
        return calendar.dateInterval(of: .weekOfYear, for: anchor)?.start
            ?? calendar.startOfDay(for: anchor)
    }

    /// The single interval the store fetches over — first day's start to last
    /// day's end, so one round trip per account covers the whole visible range.
    static func interval(
        mode: CalendarViewMode, anchor: Date, timeZone: TimeZone = .current
    ) -> DateInterval {
        let days = days(mode: mode, anchor: anchor, timeZone: timeZone)
        guard let first = days.first, let last = days.last else {
            return DateInterval(start: anchor, duration: 0)
        }
        return DateInterval(start: first.start, end: last.end)
    }

    /// Where an arrow lands: one **page** back or forward (`CalendarViewMode
    /// .strideDays`). Returns the new anchor, at the start of its day.
    static func stepped(
        mode: CalendarViewMode, anchor: Date, pages: Int, timeZone: TimeZone = .current
    ) -> Date {
        let calendar = calendar(timeZone)
        let base = mode.startsOnWeekBoundary
            ? weekStart(of: anchor, timeZone: timeZone)
            : calendar.startOfDay(for: anchor)
        return calendar.date(byAdding: .day, value: pages * mode.strideDays, to: base) ?? base
    }

    /// True when `instant` falls inside the visible days — what lights the Today
    /// button and the now line.
    static func contains(_ instant: Date, days: [DateInterval]) -> Bool {
        guard let first = days.first, let last = days.last else { return false }
        return instant >= first.start && instant < last.end
    }

    /// The index of the column `instant` falls in, or nil.
    static func column(of instant: Date, days: [DateInterval]) -> Int? {
        days.firstIndex { instant >= $0.start && instant < $0.end }
    }
}

// MARK: - The title over the grid

extension CalendarDayText {
    /// "Tuesday, August 4, 2026" for one day; "Aug 3 – 9, 2026",
    /// "Aug 31 – Sep 6, 2026" or "Dec 29, 2025 – Jan 4, 2026" for a range.
    ///
    /// The year is stated **once** when both ends share it and twice when they do
    /// not, because a range straddling New Year is exactly when the owner needs to
    /// be told which year each end is in.
    static func rangeTitle(
        days: [DateInterval], timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        guard let first = days.first, let last = days.last else { return "" }
        guard days.count > 1 else {
            return fullDate(first.start, timeZone: timeZone, locale: locale)
        }
        let calendar = CalendarRange.calendar(timeZone)
        let start = first.start
        // The range's last *day*, not its exclusive end instant — an end of
        // midnight would name the day after the one on screen.
        let end = last.start
        let sameYear = calendar.component(.year, from: start)
            == calendar.component(.year, from: end)
        let sameMonth = sameYear
            && calendar.component(.month, from: start) == calendar.component(.month, from: end)

        if sameMonth {
            return part("MMM d", start, timeZone, locale) + " – "
                + part("d, yyyy", end, timeZone, locale)
        }
        if sameYear {
            return part("MMM d", start, timeZone, locale) + " – "
                + part("MMM d, yyyy", end, timeZone, locale)
        }
        return part("MMM d, yyyy", start, timeZone, locale) + " – "
            + part("MMM d, yyyy", end, timeZone, locale)
    }

    private static func part(
        _ format: String, _ date: Date, _ timeZone: TimeZone, _ locale: Locale
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}

// MARK: - The laid-out range

/// One day column: which day it is, where it sits, and the ordinary single-day
/// layout for it. The per-day engine is **reused unchanged** — a column is a day,
/// so packing, the all-day band, clipping and the now line all keep the behavior
/// (and the tests) they already have.
struct CalendarDayColumn: Sendable, Hashable {
    let day: DateInterval
    let index: Int
    let layout: CalendarDayLayoutResult
}

struct CalendarRangeLayoutResult: Sendable, Hashable {
    var columns: [CalendarDayColumn] = []
    /// Band rows the tallest column needs — the band is one strip across every
    /// column, so its height is the maximum, not the sum.
    var allDayRows = 0
    /// Any column had more all-day events than the band shows, so the canvas
    /// draws its "+N" row.
    var hasAllDayOverflow = false
    /// The earliest first-event scroll position across the columns, so opening a
    /// week frames its earliest morning rather than one column's.
    var suggestedScrollMinute = CalendarDayLayout.defaultScrollMinute
    /// Which column `now` falls in, and where — the now line is drawn in that
    /// column only, never across a week.
    var nowColumn: Int?
    var nowMinute: Int?

    var timedBlockCount: Int { columns.reduce(0) { $0 + $1.layout.timed.count } }
}

enum CalendarRangeLayout {
    /// Lays out every visible day.
    ///
    /// Events are filtered **per day before** the per-day engine sees them: that
    /// engine keeps every `isAllDay` event it is handed regardless of the day
    /// (it is written for a single day), so handing it the whole range unfiltered
    /// would put Monday's holiday in all seven bands.
    static func layout(
        events: [CalendarDayEvent], days: [DateInterval], now: Date? = nil
    ) -> CalendarRangeLayoutResult {
        var result = CalendarRangeLayoutResult()
        result.columns = days.enumerated().map { index, day in
            let onThisDay = events.filter { $0.start < day.end && $0.end > day.start }
            return CalendarDayColumn(
                day: day, index: index,
                layout: CalendarDayLayout.layout(events: onThisDay, day: day, now: now))
        }
        result.allDayRows = result.columns.map(\.layout.allDayRows).max() ?? 0
        result.hasAllDayOverflow = result.columns.contains { $0.layout.allDayOverflow > 0 }
        if let earliest = result.columns
            .filter({ !$0.layout.timed.isEmpty })
            .map(\.layout.suggestedScrollMinute)
            .min() {
            result.suggestedScrollMinute = earliest
        }
        if let column = result.columns.first(where: { $0.layout.nowMinute != nil }) {
            result.nowColumn = column.index
            result.nowMinute = column.layout.nowMinute
        }
        return result
    }
}

// MARK: - Column geometry (shared by the header, the band and the grid)

/// Where each day column sits. Shared by three views that **must** agree to the
/// pixel — a header label over the wrong column is worse than no header at all —
/// so the arithmetic lives in one pure place rather than three `draw(_:)` bodies.
enum CalendarColumnGeometry {
    /// The hour gutter, reserved on the left of every one of the three views.
    static let gutterWidth: CGFloat = 54

    static func body(in bounds: CGRect, gutter: CGFloat = gutterWidth) -> CGRect {
        CGRect(
            x: gutter, y: bounds.minY,
            width: max(bounds.width - gutter, 1), height: bounds.height)
    }

    static func rect(
        column: Int, of count: Int, in bounds: CGRect, gutter: CGFloat = gutterWidth
    ) -> CGRect {
        guard count > 0 else { return .zero }
        let body = body(in: bounds, gutter: gutter)
        let width = body.width / CGFloat(count)
        return CGRect(
            x: body.minX + CGFloat(column) * width, y: body.minY,
            width: width, height: body.height)
    }

    /// Which column a point is in — the inverse of `rect`, so hit-testing cannot
    /// disagree with drawing. nil in the gutter or past the last column.
    static func column(
        at x: CGFloat, of count: Int, in bounds: CGRect, gutter: CGFloat = gutterWidth
    ) -> Int? {
        guard count > 0 else { return nil }
        let body = body(in: bounds, gutter: gutter)
        guard x >= body.minX, x < body.maxX else { return nil }
        let index = Int((x - body.minX) / (body.width / CGFloat(count)))
        return min(max(index, 0), count - 1)
    }
}

// MARK: - The sidebar month grid (`49 §20.3`)

/// The little month calendar: six Monday-first weeks covering the month, plus the
/// leading and trailing days that complete them. Always 42 cells, so the grid
/// never changes height between months — a month picker that jumps by a row as
/// you page through it is unusable for the one thing it is for, clicking a date.
enum CalendarMonthGrid {
    static let rows = 6
    static let columns = 7
    static var cellCount: Int { rows * columns }

    /// The 42 day-starts, in reading order.
    static func days(inMonthOf date: Date, timeZone: TimeZone = .current) -> [Date] {
        let calendar = CalendarRange.calendar(timeZone)
        let monthStart = calendar.date(
            from: calendar.dateComponents([.year, .month], from: date))
            ?? calendar.startOfDay(for: date)
        let first = CalendarRange.weekStart(of: monthStart, timeZone: timeZone)
        return (0..<cellCount).compactMap {
            calendar.date(byAdding: .day, value: $0, to: first)
        }
    }

    /// True when the cell belongs to the month being shown rather than to the
    /// leading/trailing filler — the filler is drawn dimmed but stays clickable,
    /// because clicking the 31st of last month is a perfectly sensible way to get
    /// there.
    static func isInMonth(_ day: Date, monthOf date: Date, timeZone: TimeZone = .current) -> Bool {
        let calendar = CalendarRange.calendar(timeZone)
        return calendar.component(.month, from: day) == calendar.component(.month, from: date)
            && calendar.component(.year, from: day) == calendar.component(.year, from: date)
    }

    /// The month one step away, for the sidebar's own ‹ › arrows. These move the
    /// *displayed* month only — the shown range does not change until a day is
    /// clicked, so looking ahead is free.
    static func month(_ date: Date, offsetBy months: Int, timeZone: TimeZone = .current) -> Date {
        let calendar = CalendarRange.calendar(timeZone)
        return calendar.date(byAdding: .month, value: months, to: date) ?? date
    }

    static func title(
        _ date: Date, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return formatter.string(from: date)
    }

    /// "M T W T F S S" — the locale's own very short symbols, **rotated** to
    /// Monday-first to match the grid.
    static func weekdayInitials(locale: Locale = .current) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        let symbols = formatter.veryShortStandaloneWeekdaySymbols
            ?? ["S", "M", "T", "W", "T", "F", "S"]
        guard symbols.count == columns else { return symbols }
        let offset = CalendarRange.firstWeekday - 1
        return (0..<columns).map { symbols[($0 + offset) % columns] }
    }
}
