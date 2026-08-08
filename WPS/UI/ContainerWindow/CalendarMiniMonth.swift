import AppKit
import Foundation

/// The Calendar View's sidebar month picker (`49 §20.3`): a small month grid that
/// highlights the days currently on screen, marks today, and switches the agenda
/// to whichever day is clicked.
///
/// Every date rule it draws comes from the pure `CalendarMonthGrid` /
/// `CalendarRange`; this file is only the canvas and the two arrows.

// MARK: - The grid canvas

@MainActor
final class CalendarMiniMonthGridView: NSView {
    /// The month being displayed — not necessarily the month the agenda is in:
    /// the ‹ › arrows page this alone, so looking ahead costs nothing until a day
    /// is actually clicked.
    var month: Date = Date() { didSet { rebuild() } }
    /// The days the agenda is showing right now, as day-starts.
    var selected: Set<Date> = [] { didSet { needsDisplay = true } }
    var today: Date = Date() { didSet { needsDisplay = true } }
    var timeZone: TimeZone = .current { didSet { rebuild() } }
    var locale: Locale = .current { didSet { rebuild() } }

    var onSelectDay: ((Date) -> Void)?

    private var days: [Date] = []

    static let headerHeight: CGFloat = 15
    static let cellHeight: CGFloat = 17

    override nonisolated var isFlipped: Bool { true }

    /// Same macOS 14 trap as every other canvas here — see
    /// `CalendarGridView.clipsToBounds`.
    override var clipsToBounds: Bool {
        get { true }
        set { _ = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not in a nib") }

    var intrinsicHeight: CGFloat {
        Self.headerHeight + CGFloat(CalendarMonthGrid.rows) * Self.cellHeight
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: intrinsicHeight)
    }

    private func rebuild() {
        days = CalendarMonthGrid.days(inMonthOf: month, timeZone: timeZone)
        needsDisplay = true
    }

    // MARK: Geometry

    private func cellRect(_ index: Int) -> CGRect {
        let width = bounds.width / CGFloat(CalendarMonthGrid.columns)
        let row = index / CalendarMonthGrid.columns
        let column = index % CalendarMonthGrid.columns
        return CGRect(
            x: CGFloat(column) * width,
            y: Self.headerHeight + CGFloat(row) * Self.cellHeight,
            width: width, height: Self.cellHeight)
    }

    private func index(at point: CGPoint) -> Int? {
        guard point.y >= Self.headerHeight else { return nil }
        let width = bounds.width / CGFloat(CalendarMonthGrid.columns)
        let row = Int((point.y - Self.headerHeight) / Self.cellHeight)
        let column = Int(point.x / width)
        guard row >= 0, row < CalendarMonthGrid.rows,
              column >= 0, column < CalendarMonthGrid.columns
        else { return nil }
        let index = row * CalendarMonthGrid.columns + column
        return index < days.count ? index : nil
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.intersection(bounds).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        let initials = CalendarMonthGrid.weekdayInitials(locale: locale)
        let width = bounds.width / CGFloat(CalendarMonthGrid.columns)
        for (column, initial) in initials.enumerated() {
            (initial as NSString).draw(
                in: CGRect(x: CGFloat(column) * width, y: 1, width: width, height: 13),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                    .foregroundColor: NSColor.tertiaryLabelColor,
                    .paragraphStyle: paragraph,
                ])
        }

        let todayStart = CalendarRange.calendar(timeZone).startOfDay(for: today)
        for (index, day) in days.enumerated() {
            let rect = cellRect(index)
            let isSelected = selected.contains(day)
            let isToday = day == todayStart
            let inMonth = CalendarMonthGrid.isInMonth(day, monthOf: month, timeZone: timeZone)

            if isSelected {
                NSColor.controlAccentColor.withAlphaComponent(0.9).setFill()
                NSBezierPath(
                    roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
            } else if isToday {
                // Today is *outlined* when it is not in view, so "where am I" and
                // "where is today" never look like the same thing.
                NSColor.controlAccentColor.setStroke()
                let path = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 1.5, dy: 1.5), xRadius: 3, yRadius: 3)
                path.lineWidth = 1
                path.stroke()
            }

            let color: NSColor
            if isSelected {
                color = .white
            } else if isToday {
                color = .controlAccentColor
            } else {
                color = inMonth ? .labelColor : .tertiaryLabelColor
            }
            (CalendarDayText.dayNumber(day, timeZone: timeZone, locale: locale) as NSString).draw(
                in: CGRect(x: rect.minX, y: rect.minY + 2, width: rect.width, height: 13),
                withAttributes: [
                    .font: NSFont.systemFont(
                        ofSize: 10, weight: isToday || isSelected ? .semibold : .regular),
                    .foregroundColor: color,
                    .paragraphStyle: paragraph,
                ])
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = index(at: point) else { return }
        onSelectDay?(days[index])
    }
}

// MARK: - The sidebar block (title, arrows, grid)

@MainActor
final class CalendarMiniMonthView: NSView {
    var onSelectDay: ((Date) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let grid = CalendarMiniMonthGridView()
    private var displayedMonth = Date()
    private var timeZone: TimeZone = .current

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.alignment = .center

        let previous = arrowButton("chevron.left", action: #selector(previousMonth))
        let next = arrowButton("chevron.right", action: #selector(nextMonth))

        let header = NSStackView(views: [previous, titleLabel, next])
        header.orientation = .horizontal
        header.spacing = 2
        header.distribution = .fill
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for child in [header, grid] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            grid.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            grid.leadingAnchor.constraint(equalTo: leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor),
            grid.heightAnchor.constraint(equalToConstant: grid.intrinsicHeight),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        grid.onSelectDay = { [weak self] day in self?.onSelectDay?(day) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not in a nib") }

    /// Shows the agenda's current range. The displayed month **follows the
    /// range**, so navigating the agenda moves the picker with it; the arrows then
    /// move the picker alone until a day is clicked.
    ///
    /// The month is re-anchored only when the range actually **moved**: an
    /// ordinary repaint (⌘R, a Properties edit) must not snap the picker back
    /// from the month the owner just paged to.
    func show(days: [DateInterval], today: Date, timeZone: TimeZone = .current) {
        self.timeZone = timeZone
        let selected = Set(days.map(\.start))
        if selected != grid.selected {
            displayedMonth = days.first?.start ?? today
        }
        grid.timeZone = timeZone
        grid.today = today
        grid.selected = selected
        grid.month = displayedMonth
        refreshTitle()
    }

    private func refreshTitle() {
        titleLabel.stringValue = CalendarMonthGrid.title(displayedMonth, timeZone: timeZone)
    }

    private func arrowButton(_ symbol: String, action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let button = NSButton(image: image ?? NSImage(), target: self, action: action)
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.controlSize = .small
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    @objc private func previousMonth() { step(-1) }
    @objc private func nextMonth() { step(1) }

    private func step(_ months: Int) {
        displayedMonth = CalendarMonthGrid.month(
            displayedMonth, offsetBy: months, timeZone: timeZone)
        grid.month = displayedMonth
        refreshTitle()
    }
}
