import AppKit
import Foundation
import WPSKit

/// The Calendar View (`49-calendar-view.md`): a shell-owned `.fullWindow`
/// container pane offered for a non-template `WPCalendarView` only.
///
/// Everything computable is computed by `CalendarDayLayout.swift` and
/// `CalendarRangeLayout.swift`; this file is the AppKit surface — a sidebar month
/// picker, a navigation/mode toolbar, a per-day column header, the all-day band,
/// one flat scrolling canvas for the hour grid, and a footer of attributable
/// failure rows.

// MARK: - The hour-grid canvas

/// One flat `NSView` for the whole grid — every day column included: no per-event
/// subviews and no per-event layers, so a busy week costs one `draw(_:)`.
/// Hit-testing runs the same geometry the drawing does.
@MainActor
final class CalendarGridView: NSView {
    /// One entry per visible day, left to right.
    var columns: [CalendarDayColumn] = [] { didSet { needsDisplay = true } }
    /// Which column `now` is in, and where — the line is drawn in that column
    /// only, never smeared across a week.
    var nowColumn: Int? { didSet { needsDisplay = true } }
    var nowMinute: Int? { didSet { needsDisplay = true } }
    var timeZone: TimeZone = .current
    var locale: Locale = .current
    /// A message drawn in place of the grid's content — never *instead* of the
    /// grid, so an empty day still shows its hours and its now line.
    var placeholder: String?  { didSet { needsDisplay = true } }

    var onOpen: ((ObjectURI) -> Void)?

    static let gutterWidth = CalendarColumnGeometry.gutterWidth
    static let minuteHeight: CGFloat = 0.85
    private static let blockInset: CGFloat = 1.5

    private var trackingArea: NSTrackingArea?

    /// Flipped, like every other list surface here: minute 0 at the top.
    override nonisolated var isFlipped: Bool { true }

    /// **Load-bearing, and written before the first `draw(_:)` rather than after
    /// debugging one.** Since macOS 14 `clipsToBounds` defaults to `false`, so a
    /// view's `dirtyRect` — and anything it paints into it — is *not* confined to
    /// its own frame. The plan-41 timeline canvas painted its background straight
    /// over the whole upper region of its window because of exactly this, and two
    /// profiling instruments blamed something else on the way (`41 §14.6`,
    /// `LEARNINGS.md`).
    override var clipsToBounds: Bool {
        get { true }
        set { _ = newValue }
    }

    var intrinsicHeight: CGFloat {
        CGFloat(CalendarDayLayout.minutesPerDay) * Self.minuteHeight
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: intrinsicHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: Geometry

    private func columnRect(_ index: Int) -> CGRect {
        CalendarColumnGeometry.rect(column: index, of: columns.count, in: bounds)
    }

    private func rect(for block: CalendarTimedBlock, inColumn index: Int) -> CGRect {
        let column = columnRect(index)
        let extent = CalendarDayLayout.verticalExtent(
            of: block, gridHeight: Double(bounds.height))
        let x = column.minX + CGFloat(block.columnFraction) * column.width
        let width = max(CGFloat(block.widthFraction) * column.width - Self.blockInset, 6)
        return CGRect(x: x, y: CGFloat(extent.y), width: width, height: CGFloat(extent.height))
            .insetBy(dx: 0, dy: 0.5)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        // Never `dirtyRect.fill()`: a view paints its own bounds, and the two are
        // not the same rect once clipping is off (see `clipsToBounds`).
        dirtyRect.intersection(bounds).fill()

        drawTodayColumnTint()
        drawHourLines(dirtyRect)
        drawColumnSeparators()
        for column in columns {
            for block in column.layout.timed {
                let rect = self.rect(for: block, inColumn: column.index)
                guard rect.intersects(dirtyRect) else { continue }
                draw(block, in: rect)
            }
        }
        drawNowLine()
        drawPlaceholder()
    }

    /// A whisper of accent behind today's column, so a week says which day it is
    /// without a second header treatment.
    private func drawTodayColumnTint() {
        guard let nowColumn, columns.count > 1 else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.06).setFill()
        columnRect(nowColumn).fill()
    }

    private func drawHourLines(_ dirtyRect: NSRect) {
        let body = CalendarColumnGeometry.body(in: bounds)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        // The gutter labels belong to the *first* column's day, which is the only
        // one that matters: every visible day shares one hour scale.
        let day = columns.first?.day.start ?? Date()
        for hour in 0...24 {
            let y = CGFloat(hour * 60) * Self.minuteHeight
            NSColor.separatorColor.setFill()
            CGRect(x: body.minX, y: y, width: body.width, height: 1).fill()
            guard hour < 24 else { continue }
            // The half-hour rule is fainter, so the eye can place :30 without a
            // second label.
            NSColor.separatorColor.withAlphaComponent(0.4).setFill()
            CGRect(x: body.minX, y: y + 30 * Self.minuteHeight, width: body.width, height: 1)
                .fill()

            let text = CalendarDayText.hourLabel(
                hour: hour, day: day, timeZone: timeZone, locale: locale) as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(
                at: CGPoint(x: Self.gutterWidth - size.width - 6, y: y + 1),
                withAttributes: attributes)
        }
    }

    /// One rule between days, so a 09:00 block in Tuesday's column is never read
    /// as a wide block starting in Monday's.
    private func drawColumnSeparators() {
        guard columns.count > 1 else { return }
        NSColor.separatorColor.setFill()
        for column in columns.dropFirst() {
            let rect = columnRect(column.index)
            CGRect(x: rect.minX, y: 0, width: 1, height: bounds.height).fill()
        }
    }

    private func draw(_ block: CalendarTimedBlock, in rect: CGRect) {
        let fill = CalendarViewPalette.parse(block.event.colorHex) ?? WPSTagPalette.base
        fill.nsColor.setFill()
        // A clipped edge is squared off, so an event continuing past the day's
        // boundary is visibly a continuation rather than one that ends there.
        let radius: CGFloat = 3
        let path = NSBezierPath(
            roundedRect: rect,
            xRadius: block.isClippedAtStart || block.isClippedAtEnd ? 0 : radius,
            yRadius: block.isClippedAtStart || block.isClippedAtEnd ? 0 : radius)
        path.fill()

        // Computed, never chosen (`49 §7.2`).
        let label = CalendarViewPalette.labelColor(on: fill).nsColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let titleFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let text = rect.insetBy(dx: 4, dy: 2)
        guard text.height > 6 else { return }

        let title = block.event.title.isEmpty ? "(No title)" : block.event.title
        (title as NSString).draw(
            in: CGRect(x: text.minX, y: text.minY, width: text.width, height: 13),
            withAttributes: [
                .font: titleFont, .foregroundColor: label, .paragraphStyle: paragraph,
            ])
        // The time sub-line is dropped before the title is, when the block is
        // short — the reference picture's "Azure Cu…" is exactly this case.
        guard text.height >= 28 else { return }
        let time = CalendarDayText.timeRange(
            block.event, timeZone: timeZone, locale: locale) as NSString
        time.draw(
            in: CGRect(x: text.minX, y: text.minY + 13, width: text.width, height: 12),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: label.withAlphaComponent(0.85),
                .paragraphStyle: paragraph,
            ])
    }

    private func drawNowLine() {
        guard let nowMinute, let nowColumn, nowColumn < columns.count else { return }
        let column = columnRect(nowColumn)
        let y = CGFloat(nowMinute) * Self.minuteHeight
        NSColor.systemRed.setFill()
        CGRect(x: column.minX, y: y, width: column.width, height: 1.5).fill()
        NSBezierPath(ovalIn: CGRect(x: column.minX - 3, y: y - 3, width: 7, height: 7)).fill()
    }

    private func drawPlaceholder() {
        guard let placeholder, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let text = placeholder as NSString
        let size = text.size(withAttributes: attributes)
        let body = CalendarColumnGeometry.body(in: bounds)
        // Drawn near the top of the body rather than centred in a 24-hour
        // document, where it would be off screen at every scroll position.
        text.draw(
            at: CGPoint(
                x: body.midX - size.width / 2,
                y: CGFloat(CalendarDayLayout.defaultScrollMinute) * Self.minuteHeight + 8),
            withAttributes: attributes)
    }

    // MARK: Mouse

    private func block(at point: CGPoint) -> CalendarTimedBlock? {
        guard let index = CalendarColumnGeometry.column(
            at: point.x, of: columns.count, in: bounds),
            index < columns.count
        else { return nil }
        // Topmost first: later blocks are drawn over earlier ones.
        return columns[index].layout.timed.last {
            rect(for: $0, inColumn: index).contains(point)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount >= 2 else { return }
        let point = convert(event.locationInWindow, from: nil)
        // A snapshot with no URI is not double-clickable — there is nothing to
        // open, and pretending otherwise would fail silently (`49 §10`).
        guard let uri = block(at: point)?.event.uri else { return }
        onOpen?(uri)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        toolTip = block(at: point).map {
            CalendarDayText.tooltip($0.event, timeZone: timeZone, locale: locale)
        }
    }

    override func mouseExited(with event: NSEvent) { toolTip = nil }
}

// MARK: - The per-day column header

/// "Tue / 4" over each column, today picked out in the accent colour. One drawn
/// view rather than a stack of labels, because it has to align with the grid's
/// columns to the pixel — and it does, by sharing `CalendarColumnGeometry`.
@MainActor
final class CalendarColumnHeaderView: NSView {
    var days: [DateInterval] = [] { didSet { needsDisplay = true } }
    var todayColumn: Int? { didSet { needsDisplay = true } }
    var timeZone: TimeZone = .current
    var locale: Locale = .current

    static let height: CGFloat = 38

    override nonisolated var isFlipped: Bool { true }

    /// Same trap, same fix (see `CalendarGridView.clipsToBounds`).
    override var clipsToBounds: Bool {
        get { true }
        set { _ = newValue }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.intersection(bounds).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        for (index, day) in days.enumerated() {
            let rect = CalendarColumnGeometry.rect(column: index, of: days.count, in: bounds)
            let isToday = index == todayColumn
            (CalendarDayText.weekday(day.start, timeZone: timeZone, locale: locale) as NSString)
                .draw(
                    in: CGRect(x: rect.minX, y: 2, width: rect.width, height: 14),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                        .foregroundColor: isToday
                            ? NSColor.controlAccentColor : NSColor.secondaryLabelColor,
                        .paragraphStyle: paragraph,
                    ])
            (CalendarDayText.dayNumber(day.start, timeZone: timeZone, locale: locale) as NSString)
                .draw(
                    in: CGRect(x: rect.minX, y: 15, width: rect.width, height: 22),
                    withAttributes: [
                        .font: NSFont.systemFont(
                            ofSize: 18, weight: isToday ? .semibold : .light),
                        .foregroundColor: isToday
                            ? NSColor.controlAccentColor : NSColor.labelColor,
                        .paragraphStyle: paragraph,
                    ])
        }
        NSColor.separatorColor.setFill()
        CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}

// MARK: - The all-day band

/// A separate fixed region above the hour grid (`49 §9.3`), one strip across
/// every day column. It collapses to zero height when no visible day has one, so
/// an ordinary week loses no vertical space to it.
@MainActor
final class CalendarAllDayBandView: NSView {
    static let rowHeight: CGFloat = 18

    var columns: [CalendarDayColumn] = [] { didSet { needsDisplay = true } }
    /// Rows the tallest column needs — the band's height is the maximum across
    /// columns, never their sum.
    var rowCount = 0 { didSet { needsDisplay = true } }
    var hasOverflow = false { didSet { needsDisplay = true } }

    override nonisolated var isFlipped: Bool { true }

    /// Same trap, same fix (see `CalendarGridView.clipsToBounds`).
    override var clipsToBounds: Bool {
        get { true }
        set { _ = newValue }
    }

    var intrinsicHeight: CGFloat {
        guard rowCount > 0 else { return 0 }
        return CGFloat(rowCount + (hasOverflow ? 1 : 0)) * Self.rowHeight + 6
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: intrinsicHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.intersection(bounds).fill()
        guard rowCount > 0 else { return }

        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let label = "all-day" as NSString
        let labelSize = label.size(withAttributes: labelAttributes)
        label.draw(
            at: CGPoint(x: CalendarColumnGeometry.gutterWidth - labelSize.width - 6, y: 3),
            withAttributes: labelAttributes)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        for column in columns {
            let area = CalendarColumnGeometry.rect(
                column: column.index, of: columns.count, in: bounds)
            for row in column.layout.allDay {
                let fill = CalendarViewPalette.parse(row.event.colorHex) ?? WPSTagPalette.base
                let rect = CGRect(
                    x: area.minX + 1, y: CGFloat(row.row) * Self.rowHeight + 2,
                    width: max(area.width - 3, 12), height: Self.rowHeight - 3)
                fill.nsColor.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
                let title = row.event.title.isEmpty ? "(No title)" : row.event.title
                (title as NSString).draw(
                    in: rect.insetBy(dx: 5, dy: 1),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                        .foregroundColor: CalendarViewPalette.labelColor(on: fill).nsColor,
                        .paragraphStyle: paragraph,
                    ])
            }
            // Counted, never silently dropped — and counted per day, since one
            // busy day must not make the whole week claim an overflow.
            guard column.layout.allDayOverflow > 0 else { continue }
            ("+\(column.layout.allDayOverflow) more" as NSString).draw(
                at: CGPoint(x: area.minX + 3, y: CGFloat(rowCount) * Self.rowHeight + 2),
                withAttributes: labelAttributes)
        }
    }
}

// MARK: - The pane controller

@MainActor
final class CalendarPaneController: NSObject, ContainerPaneController {
    let view: NSView

    private let calendarView: WPCalendarView
    private let store: CalendarEventStore
    private let host: any ProviderHost

    private let titleLabel = NSTextField(labelWithString: "")
    private let footerLabel = NSTextField(labelWithString: "")
    private let modeControl: NSSegmentedControl
    private let miniMonth = CalendarMiniMonthView()
    private let columnHeader = CalendarColumnHeaderView()
    private let band = CalendarAllDayBandView()
    private let grid = CalendarGridView()
    private let scrollView = NSScrollView()
    private var bandHeight: NSLayoutConstraint!

    /// The mode is the object's own remembered state (`49 §20.5`); the anchor
    /// never is, so a view always opens on today.
    private var mode: CalendarViewMode
    private var anchor: Date
    /// True until the owner navigates away. While it holds, every reload
    /// re-anchors on *now*, which is what keeps a window left open overnight
    /// showing the new day (`49 §8.3`) without yanking a deliberately navigated
    /// one back to today.
    private var isFollowingToday = true
    private var days: [DateInterval] = []
    private var range: DateInterval

    private var hasScrolledToFirstEvent = false
    private var payload: WPCalendarViewPayload
    private var activityToken: ProviderActivityToken?
    private var pendingScrollMinute: Int?
    private var scrollAttempts = 0

    init(view calendarView: WPCalendarView, store: CalendarEventStore, host: any ProviderHost) {
        self.calendarView = calendarView
        self.store = store
        self.host = host
        self.payload = calendarView.payload
        self.mode = calendarView.payload.viewMode
        self.anchor = Date()
        self.days = CalendarRange.days(mode: calendarView.payload.viewMode, anchor: Date())
        self.range = CalendarRange.interval(mode: calendarView.payload.viewMode, anchor: Date())
        self.modeControl = NSSegmentedControl(
            labels: CalendarViewMode.allCases.map(\.title),
            trackingMode: .selectOne, target: nil, action: nil)

        let root = NSView()
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        footerLabel.font = .systemFont(ofSize: 11)
        footerLabel.textColor = .systemOrange
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.maximumNumberOfLines = 3
        modeControl.controlSize = .small
        modeControl.segmentStyle = .rounded

        scrollView.documentView = grid
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        // **A document view needs a real size or it draws nothing at all** — not
        // an empty grid, *nothing*: no hour lines, no gutter, not even the
        // "Nothing scheduled today" string. A programmatically created `NSView`
        // keeps `translatesAutoresizingMaskIntoConstraints = true` and a `.zero`
        // frame, and an `intrinsicContentSize` override does **not** rescue it,
        // because a frame-based document view is never asked. So the grid opts
        // into autolayout and is pinned to the clip view: width tracks it (no
        // horizontal scrolling) and height is the whole 24-hour body.
        grid.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            grid.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            grid.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            grid.heightAnchor.constraint(equalToConstant: grid.intrinsicHeight),
        ])

        // The sidebar: the month picker at the top, the rest deliberately empty.
        let sidebar = NSView()
        let separator = NSBox()
        separator.boxType = .separator
        for child in [miniMonth, separator] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        sidebar.addSubview(miniMonth)
        sidebar.translatesAutoresizingMaskIntoConstraints = false

        let previous = NSButton(
            image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous")
                ?? NSImage(),
            target: nil, action: nil)
        let next = NSButton(
            image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next")
                ?? NSImage(),
            target: nil, action: nil)
        let today = NSButton(title: "Today", target: nil, action: nil)
        for button in [previous, next, today] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.setContentHuggingPriority(.required, for: .horizontal)
        }
        // The spacer is what pins the mode buttons to the right: it is the only
        // view in the row that wants to grow, and the only one that will shrink to
        // nothing before anything else does. Set explicitly rather than left to
        // the defaults, because "which view absorbs the slack" is exactly what an
        // `NSStackView` decides silently and differently per control.
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(
            NSLayoutConstraint.Priority(1), for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        modeControl.setContentHuggingPriority(.required, for: .horizontal)
        modeControl.setContentCompressionResistancePriority(.required, for: .horizontal)
        let toolbar = NSStackView(views: [
            previous, next, today, titleLabel, spacer, modeControl,
        ])
        toolbar.orientation = .horizontal
        toolbar.distribution = .fill
        toolbar.spacing = 6
        toolbar.alignment = .centerY

        let main = NSView()
        for child in [toolbar, columnHeader, band, scrollView, footerLabel] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            main.addSubview(child)
        }
        main.translatesAutoresizingMaskIntoConstraints = false
        bandHeight = band.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: main.topAnchor, constant: 6),
            toolbar.leadingAnchor.constraint(equalTo: main.leadingAnchor, constant: 8),
            toolbar.trailingAnchor.constraint(equalTo: main.trailingAnchor, constant: -8),
            columnHeader.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 6),
            // Pinned to the **clip view**, not to `main`: with the system set to
            // always show scrollbars, a legacy scroller takes ~15 pt off the
            // grid's width, and a header pinned to the full width would sit a
            // column-fraction to the right of the columns it names. All three
            // views share one width by construction instead.
            columnHeader.leadingAnchor.constraint(
                equalTo: scrollView.contentView.leadingAnchor),
            columnHeader.trailingAnchor.constraint(
                equalTo: scrollView.contentView.trailingAnchor),
            columnHeader.heightAnchor.constraint(
                equalToConstant: CalendarColumnHeaderView.height),
            band.topAnchor.constraint(equalTo: columnHeader.bottomAnchor),
            band.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            band.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            bandHeight,
            scrollView.topAnchor.constraint(equalTo: band.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: main.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            footerLabel.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 3),
            footerLabel.leadingAnchor.constraint(equalTo: main.leadingAnchor, constant: 8),
            footerLabel.trailingAnchor.constraint(equalTo: main.trailingAnchor, constant: -8),
            footerLabel.bottomAnchor.constraint(equalTo: main.bottomAnchor, constant: -4),
        ])

        root.addSubview(sidebar)
        root.addSubview(separator)
        root.addSubview(main)
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 168),
            miniMonth.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 8),
            miniMonth.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            miniMonth.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            separator.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            separator.topAnchor.constraint(equalTo: root.topAnchor),
            separator.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            separator.widthAnchor.constraint(equalToConstant: 1),
            main.leadingAnchor.constraint(equalTo: separator.trailingAnchor),
            main.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            main.topAnchor.constraint(equalTo: root.topAnchor),
            main.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root

        super.init()
        previous.target = self
        previous.action = #selector(goPrevious)
        next.target = self
        next.action = #selector(goNext)
        today.target = self
        today.action = #selector(goToday)
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.selectedSegment =
            CalendarViewMode.allCases.firstIndex(of: mode) ?? 0
        grid.onOpen = { [weak self] uri in self?.open(uri) }
        miniMonth.onSelectDay = { [weak self] day in self?.goTo(day) }
        refreshRange()
        reload()
    }

    // MARK: ContainerPaneController

    /// A full-window pane owns its own content; the split-pane `show(_:)` push
    /// does not apply.
    func show(_ object: WPObject?) {}

    /// Deliberately ignores what it is handed. The container has **no children**
    /// (owner decision 1), so this is purely a **refresh trigger** and the pane
    /// re-sources through the event store — the plan-41 Timeline shape (`41 §4`).
    /// It is what carries ⌘R and a Properties edit into a repaint.
    func setObjects(_ objects: [WPObject]) { reload() }

    /// No children, so there is nothing to bridge to Icon or Details view.
    var selectedObjects: [WPObject] { [] }
    func selectURIs(_ uris: Set<ObjectURI>) {}

    /// The shell's own container-activity bar keeps reporting the fetch.
    var showsOwnActivityStatus: Bool { false }

    /// The View-menu zoom protocol is integer levels; an hour scale is not
    /// expressible in it, so this pane does not partially adopt it (`41 §2.3`).
    var supportsZoom: Bool { false }

    // MARK: Navigation (`49 §20.2`)

    @objc private func goPrevious() { step(-1) }
    @objc private func goNext() { step(1) }

    private func step(_ pages: Int) {
        anchor = CalendarRange.stepped(mode: mode, anchor: anchor, pages: pages)
        isFollowingToday = CalendarRange.contains(
            Date(), days: CalendarRange.days(mode: mode, anchor: anchor))
        rangeChanged()
    }

    @objc private func goToday() {
        anchor = Date()
        isFollowingToday = true
        rangeChanged()
    }

    /// A click in the sidebar month: the mode is kept and the range moves to
    /// contain that day, which is what "click a day and switch to it" means in a
    /// week view as much as in a day view.
    private func goTo(_ day: Date) {
        anchor = day
        isFollowingToday = CalendarRange.contains(
            Date(), days: CalendarRange.days(mode: mode, anchor: day))
        rangeChanged()
    }

    @objc private func modeChanged() {
        let index = modeControl.selectedSegment
        guard index >= 0, index < CalendarViewMode.allCases.count else { return }
        let selected = CalendarViewMode.allCases[index]
        guard selected != mode else { return }
        mode = selected
        // Switching mode keeps the day you were looking at, so Day → Week shows
        // the week *containing* it rather than jumping home.
        rangeChanged()
        persistMode()
    }

    /// The range moved: re-frame, and let the first-event auto-scroll run again —
    /// a new range has a new earliest event, and keeping yesterday's scroll offset
    /// would open an empty band of hours.
    private func rangeChanged() {
        hasScrolledToFirstEvent = false
        refreshRange()
        paint(request())
    }

    private func refreshRange() {
        days = CalendarRange.days(mode: mode, anchor: anchor)
        range = CalendarRange.interval(mode: mode, anchor: anchor)
        titleLabel.stringValue = CalendarDayText.rangeTitle(days: days)
        columnHeader.days = days
        columnHeader.todayColumn = CalendarRange.column(of: Date(), days: days)
        miniMonth.show(days: days, today: Date())
    }

    // MARK: Data

    private func reload() {
        // **Recomputed on every load** while the view is still following today,
        // which is the whole answer to the overnight rollover: no timer, and the
        // next refresh is correct by construction (`49 §8.3`).
        if isFollowingToday { anchor = Date() }
        refreshRange()

        // Re-read the record, so a selection edited in Properties is picked up on
        // the `containerContentsChanged` this pane already receives. The **mode**
        // is deliberately not re-read: this pane is its only writer, and a re-read
        // racing an in-flight write would flip the control back.
        Task { [weak self] in
            guard let self else { return }
            if let refreshed = try? await host.abstractState(for: calendarView.recordID),
               let decoded = try? WPCalendarViewPayload.decode(refreshed.providerPayload) {
                payload = decoded
            }
            paint(request())
        }
    }

    private func request() -> CalendarDayResult {
        let range = range
        // The shell's own container-activity bar is driven by **explicit** host
        // calls — it does not infer a fetch from anything. `showsOwnActivityStatus
        // = false` only says "do not suppress the shell bar"; something still has
        // to report, and for a shell-owned pane that something is the pane
        // (the RT/SSH `beginContainerActivity` precedent).
        beginActivity()
        return store.events(for: payload.calendars, on: range) { [weak self] live in
            guard let self else { return }
            self.endActivity()
            // A callback for a range this pane has navigated away from is dropped
            // rather than painted over the one on screen.
            guard live.range == self.range else { return }
            self.paint(live)
        }
    }

    private func beginActivity() {
        // One token at a time: a reload that lands while another is in flight
        // would otherwise leave a bar up with nothing behind it.
        endActivity()
        activityToken = host.beginContainerActivity(
            for: calendarView.uri, message: "Loading events…")
    }

    private func endActivity() {
        guard let token = activityToken else { return }
        activityToken = nil
        host.endContainerActivity(token)
    }

    private func paint(_ result: CalendarDayResult) {
        let events = result.events.map { fetched in
            // The colour comes from the *selection*, so an event whose calendar was
            // unchecked between fetch and paint falls back to the deterministic
            // palette rather than painting nothing.
            let selection = payload.calendars.first { $0.key == fetched.key }
            let color = selection.map { CalendarViewPalette.color(for: $0) }
                ?? CalendarViewPalette.color(for: WPCalendarViewPayload.SelectedCalendar(
                    providerID: "", accountRecordID: fetched.accountRecordID,
                    calendarID: fetched.event.calendarID, name: fetched.event.calendarName))
            return CalendarDayEvent(
                uri: fetched.event.uri,
                title: fetched.event.title,
                calendarName: fetched.event.calendarName,
                accountTitle: fetched.event.accountTitle,
                start: fetched.event.start,
                end: fetched.event.end,
                isAllDay: fetched.event.isAllDay,
                colorHex: CalendarViewPalette.hex(color),
                key: fetched.key)
        }
        let layout = CalendarRangeLayout.layout(events: events, days: days, now: Date())

        grid.columns = layout.columns
        grid.nowColumn = layout.nowColumn
        grid.nowMinute = layout.nowMinute
        band.columns = layout.columns
        band.rowCount = layout.allDayRows
        band.hasOverflow = layout.hasAllDayOverflow
        bandHeight.constant = band.intrinsicHeight
        columnHeader.todayColumn = layout.nowColumn

        let status = CalendarDayStatus.resolve(
            selectedCount: payload.calendars.count, accountCount: result.accountCount,
            eventCount: result.events.count, failureCount: result.failures.count,
            hasCachedContent: result.hasCachedContent, dayCount: days.count)
        grid.placeholder = status.message

        // Every failed account is named, so degraded content is never mistaken for
        // complete content (`49 §11`).
        footerLabel.stringValue = result.failures
            .map { "\($0.accountTitle) — \($0.message)" }
            .joined(separator: "\n")
        footerLabel.isHidden = result.failures.isEmpty

        scrollToFirstEventIfNeeded(layout)
    }

    /// Once per range: one hour before its earliest timed event. Doing it on every
    /// repaint would yank the view back while the owner scrolls.
    private func scrollToFirstEventIfNeeded(_ layout: CalendarRangeLayoutResult) {
        guard !hasScrolledToFirstEvent, layout.timedBlockCount > 0 else { return }
        pendingScrollMinute = layout.suggestedScrollMinute
        scrollAttempts = 0
        applyPendingScroll()
    }

    private func applyPendingScroll() {
        guard let minute = pendingScrollMinute else { return }
        view.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        // The pane is constructed before its window exists, so the first paint can
        // arrive with a zero-height clip view — and scrolling that silently does
        // nothing. Retry on the next main-queue turn, bounded, rather than
        // spending the one chance at it or looping forever.
        guard clip.bounds.height > 1 else {
            guard scrollAttempts < 10 else {
                pendingScrollMinute = nil
                return
            }
            scrollAttempts += 1
            DispatchQueue.main.async { [weak self] in self?.applyPendingScroll() }
            return
        }
        pendingScrollMinute = nil
        hasScrolledToFirstEvent = true
        // Through the clip view, with an explicit `reflectScrolledClipView`, so the
        // scroller and the clip view are told the same thing.
        let y = CGFloat(minute) * CalendarGridView.minuteHeight
        let maximum = max(0, grid.intrinsicHeight - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(y, maximum)))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Remembers the mode on the object (`49 §20.5`), read-modify-write against
    /// the **live** record so a Properties edit landing at the same moment is not
    /// clobbered by this pane's stale copy of the selection.
    private func persistMode() {
        let mode = mode
        let recordID = calendarView.recordID
        Task { [host] in
            guard let state = try? await host.abstractState(for: recordID),
                  var stored = try? WPCalendarViewPayload.decode(state.providerPayload),
                  stored.viewMode != mode
            else { return }
            stored.viewMode = mode
            guard let data = try? stored.encoded() else { return }
            try? await host.replaceAbstractPayload(for: recordID, with: data)
        }
    }

    /// The ordinary shell open path, so the event's own provider opens its web
    /// page — byte-identical to double-clicking the event in a calendar folder.
    private func open(_ uri: ObjectURI) {
        Task { [host] in await host.openObject(uri) }
    }
}
