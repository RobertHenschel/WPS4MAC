import AppKit
import Foundation
import WPSKit

/// The Tag Timeline view (`41-tag-timeline-view.md`): a shell-owned
/// `.fullWindow` container pane offered for `WPTag` only.
///
/// Everything computable is computed by `TimelineLayout.swift`; this file is
/// the AppKit surface — one flat marker canvas, two chip panels, and a
/// snapshot-fed preview card between them.

// MARK: - Palette

enum TimelinePalette {
    /// One hue per class. Shape stays the primary encoding — the colour is a
    /// second, redundant signal, never the only difference (`20 §27`).
    static let colors: [NSColor] = [
        .systemBlue, .systemOrange, .systemPurple, .systemTeal,
        .systemPink, .systemBrown, .systemIndigo, .systemGreen,
    ]

    static func color(_ index: Int) -> NSColor { colors[abs(index) % colors.count] }
}

/// The one place a marker's outline is described, so the canvas and the type
/// panel's legend swatch cannot draw different shapes for the same class.
enum TimelineShapeDrawing {
    static func path(_ shape: TimelineShape, in rect: CGRect) -> NSBezierPath {
        switch shape {
        case .circle:
            return NSBezierPath(ovalIn: rect)
        case .square:
            return NSBezierPath(rect: rect.insetBy(dx: rect.width * 0.06, dy: rect.height * 0.06))
        case .diamond:
            return polygon(sides: 4, in: rect, rotation: 0)
        case .triangle:
            return polygon(sides: 3, in: rect, rotation: 0)
        case .invertedTriangle:
            return polygon(sides: 3, in: rect, rotation: .pi)
        case .pentagon:
            return polygon(sides: 5, in: rect, rotation: 0)
        case .hexagon:
            return polygon(sides: 6, in: rect, rotation: 0)
        case .star:
            return star(in: rect)
        }
    }

    private static func polygon(
        sides: Int, in rect: CGRect, rotation: CGFloat
    ) -> NSBezierPath {
        let path = NSBezierPath()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        for step in 0..<sides {
            let angle = .pi / 2 + rotation + CGFloat(step) * 2 * .pi / CGFloat(sides)
            let point = CGPoint(
                x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
            if step == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        path.close()
        return path
    }

    private static func star(in rect: CGRect) -> NSBezierPath {
        let path = NSBezierPath()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let inner = outer * 0.45
        for step in 0..<10 {
            let angle = .pi / 2 + CGFloat(step) * .pi / 5
            let radius = step.isMultiple(of: 2) ? outer : inner
            let point = CGPoint(
                x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
            if step == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        path.close()
        return path
    }
}

// MARK: - The marker canvas

/// One flat `NSView` for every marker (`41 §7`): no per-marker subviews and no
/// per-marker layers, so a tag with a few hundred members costs one `draw(_:)`.
/// Hit-testing runs the same layout the drawing does.
@MainActor
final class TimelineCanvasView: NSView {
    struct Marker {
        let uri: ObjectURI
        let date: Date
        let style: TimelineMarkerStyle
        let tooltip: String
    }

    /// Fed in **date order** by the controller; the stacker relies on it.
    var markers: [Marker] = [] { didSet { needsDisplay = true } }
    /// nil when the tag has no dated member at all — the axis is hidden and
    /// only the undated badge is drawn.
    var visibleInterval: (start: Date, end: Date)? { didSet { needsDisplay = true } }
    var undatedCount = 0 { didSet { needsDisplay = true } }
    var selectedURI: ObjectURI? { didSet { needsDisplay = true } }
    var calendar = Calendar.current
    var locale = Locale.current

    var onSelect: ((ObjectURI?) -> Void)?
    var onOpen: ((ObjectURI) -> Void)?
    var onZoom: ((Date, Date) -> Void)?
    var onResetZoom: (() -> Void)?

    private static let leftInset: CGFloat = 20
    private static let rightInset: CGFloat = 20
    private static let undatedBadgeWidth: CGFloat = 78
    private static let bottomReserved: CGFloat = 30
    private static let labelHeight: CGFloat = 15
    private static let markerSize: CGFloat = 10
    private static let bucketWidth: CGFloat = 11
    private static let rowPitch: CGFloat = 13

    private var bandStartX: CGFloat?
    private var bandCurrentX: CGFloat?
    private var trackingArea: NSTrackingArea?

    override nonisolated var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    /// **Load-bearing.** Since macOS 14 `clipsToBounds` defaults to `false`, so
    /// a view's `dirtyRect` — and anything it paints into it — is *not* confined
    /// to its own frame. This canvas is the last sibling (drawn above the chip
    /// panels and the preview card) and fills its background opaquely, so
    /// without this the strip's background painted straight over the whole
    /// upper region and the filter panels never appeared, however correct
    /// their own frames and layers were.
    override var clipsToBounds: Bool {
        get { true }
        set { _ = newValue }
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

    private var axisY: CGFloat { Self.bottomReserved + Self.labelHeight + 5 }
    private var markerBaseY: CGFloat { axisY + 9 }
    private var maxRows: Int {
        max(1, Int((bounds.maxY - 12 - markerBaseY) / Self.rowPitch))
    }

    private var scale: TimelineScale? {
        guard let visibleInterval else { return nil }
        let right = bounds.maxX - Self.rightInset
            - (undatedCount > 0 ? Self.undatedBadgeWidth : 0)
        guard right > Self.leftInset + 8 else { return nil }
        return TimelineScale(
            start: visibleInterval.start, end: visibleInterval.end,
            minX: Self.leftInset, maxX: right)
    }

    private struct PlacedMarker {
        let marker: Marker
        let rect: CGRect
    }

    /// The single layout both `draw(_:)` and hit-testing read.
    private func placedMarkers() -> (placed: [PlacedMarker], overflow: [(x: CGFloat, count: Int)]) {
        guard let scale else { return ([], []) }
        var candidates: [(marker: Marker, x: CGFloat)] = []
        for marker in markers {
            guard marker.date >= scale.start, marker.date <= scale.end else { continue }
            candidates.append((marker, scale.x(for: marker.date)))
        }
        let result = TimelineStacking.stack(
            xs: candidates.map(\.x), bucketWidth: Self.bucketWidth, maxRows: maxRows)
        var placed: [PlacedMarker] = []
        placed.reserveCapacity(result.placements.count)
        for placement in result.placements {
            let candidate = candidates[placement.index]
            let center = CGPoint(
                x: candidate.x,
                y: markerBaseY + CGFloat(placement.row) * Self.rowPitch)
            placed.append(PlacedMarker(
                marker: candidate.marker,
                rect: CGRect(
                    x: center.x - Self.markerSize / 2, y: center.y - Self.markerSize / 2,
                    width: Self.markerSize, height: Self.markerSize)))
        }
        let overflow = result.overflowByBucket.map { bucket, count in
            (x: (CGFloat(bucket) + 0.5) * Self.bucketWidth, count: count)
        }
        return (placed, overflow)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        // Never `dirtyRect.fill()`: a view paints its own bounds, and the two
        // are not the same rect once clipping is off (see `clipsToBounds`).
        dirtyRect.intersection(bounds).fill()

        if let scale {
            drawAxis(scale)
        } else {
            drawEmptyAxisNotice()
        }
        let layout = placedMarkers()
        for entry in layout.placed { draw(entry) }
        for entry in layout.overflow where entry.count > 0 {
            drawOverflowBadge(entry.count, atX: entry.x)
        }
        drawUndatedBadge()
        drawRubberBand()
    }

    private func drawAxis(_ scale: TimelineScale) {
        NSColor.separatorColor.setFill()
        CGRect(x: scale.minX, y: axisY, width: scale.width, height: 1).fill()

        let ticks = TimelineTicks.ticks(
            from: scale.start, to: scale.end, width: scale.width,
            calendar: calendar, locale: locale)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        for tick in ticks {
            let x = scale.x(for: tick.date)
            NSColor.separatorColor.setFill()
            CGRect(x: x, y: axisY - 4, width: 1, height: 4).fill()
            let text = tick.label as NSString
            let size = text.size(withAttributes: attributes)
            let origin = CGPoint(
                x: min(max(x - size.width / 2, 2), bounds.maxX - size.width - 2),
                y: axisY - 4 - Self.labelHeight)
            text.draw(at: origin, withAttributes: attributes)
        }
    }

    private func drawEmptyAxisNotice() {
        let text = markers.isEmpty && undatedCount == 0
            ? "This tag has no members yet."
            : "No member of this tag carries a date."
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: CGPoint(x: (bounds.width - size.width) / 2, y: bounds.midY),
            withAttributes: attributes)
    }

    private func draw(_ entry: PlacedMarker) {
        let color = TimelinePalette.color(entry.marker.style.colorIndex)
        let path = TimelineShapeDrawing.path(entry.marker.style.shape, in: entry.rect)
        color.withAlphaComponent(0.85).setFill()
        path.fill()
        if entry.marker.uri == selectedURI {
            NSColor.controlAccentColor.setStroke()
            let ring = TimelineShapeDrawing.path(
                entry.marker.style.shape, in: entry.rect.insetBy(dx: -2.5, dy: -2.5))
            ring.lineWidth = 2
            ring.stroke()
        } else {
            color.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    private func drawOverflowBadge(_ count: Int, atX x: CGFloat) {
        let text = "+\(count)" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = text.size(withAttributes: attributes)
        let y = markerBaseY + CGFloat(maxRows) * Self.rowPitch - Self.markerSize / 2
        text.draw(at: CGPoint(x: x - size.width / 2, y: y), withAttributes: attributes)
    }

    /// Decision 9: undated members get a count, never a position on the axis —
    /// a parking lane would read as a time, and that would be a lie.
    private func drawUndatedBadge() {
        guard undatedCount > 0 else { return }
        let text = "\(undatedCount) undated" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: CGPoint(x: bounds.maxX - Self.rightInset - size.width, y: axisY + 4),
            withAttributes: attributes)
    }

    private func drawRubberBand() {
        guard let bandStartX, let bandCurrentX, abs(bandCurrentX - bandStartX) > 1 else { return }
        let rect = CGRect(
            x: min(bandStartX, bandCurrentX), y: axisY - 4,
            width: abs(bandCurrentX - bandStartX), height: bounds.maxY - axisY + 4)
        NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
        rect.fill()
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 1
        path.stroke()
    }

    // MARK: Mouse

    private func marker(at point: CGPoint) -> Marker? {
        let hits = placedMarkers().placed.filter {
            $0.rect.insetBy(dx: -2, dy: -2).contains(point)
        }
        // Topmost first: a stack is drawn bottom-up, so the last one drawn is
        // the one the pointer is over.
        return hits.last?.marker
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if let marker = marker(at: point) {
            if event.clickCount >= 2 {
                onOpen?(marker.uri)
            } else {
                onSelect?(marker.uri)
            }
            return
        }
        bandStartX = point.x
        bandCurrentX = point.x
    }

    override func mouseDragged(with event: NSEvent) {
        guard bandStartX != nil else { return }
        bandCurrentX = convert(event.locationInWindow, from: nil).x
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            bandStartX = nil
            bandCurrentX = nil
            needsDisplay = true
        }
        guard let bandStartX, let bandCurrentX, let scale else { return }
        guard abs(bandCurrentX - bandStartX) >= 4 else {
            // A click on empty canvas clears the selection, the same as a click
            // in empty space in the icon or Details views.
            onSelect?(nil)
            return
        }
        let interval = TimelineScale.zoomInterval(
            fromX: bandStartX, toX: bandCurrentX, in: scale)
        onZoom?(interval.start, interval.end)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        toolTip = marker(at: point)?.tooltip
    }

    override func mouseExited(with event: NSEvent) { toolTip = nil }

    /// Escape resets the zoom — but only once this canvas actually holds the
    /// keyboard, so the find bar and inline rename keep their own claim on the
    /// key. "Show All" is the affordance that always works.
    override func cancelOperation(_ sender: Any?) { onResetZoom?() }
}

// MARK: - The chip panels

/// A compact, vertically scrolling filter panel: one toggle row per entry,
/// drawn by a single flipped view rather than a subview per chip.
@MainActor
final class TimelineChipPanelView: NSView {
    enum Swatch: Equatable {
        case shape(TimelineShape, colorIndex: Int)
        case person(resolved: Bool)
    }

    struct Item: Equatable {
        let key: String
        let text: String
        let count: Int
        let selected: Bool
        let swatch: Swatch
        /// The unabbreviated text. A chip is ~190 pt wide, so `Name <address>`
        /// truncates to nothing useful; the full value lives here (`42 §6`).
        let tooltip: String?

        init(
            key: String, text: String, count: Int, selected: Bool, swatch: Swatch,
            tooltip: String? = nil
        ) {
            self.key = key
            self.text = text
            self.count = count
            self.selected = selected
            self.swatch = swatch
            self.tooltip = tooltip
        }
    }

    var onToggle: ((String) -> Void)?
    var onSelectAll: (() -> Void)?
    var onSelectNone: (() -> Void)?
    /// A right-click on a chip, for the "collapse this into a person" gesture.
    /// The panel supplies no menu of its own — the controller owns the actions.
    var onContextMenu: ((String, NSEvent) -> NSMenu?)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let scrollView = NSScrollView()
    private let list = TimelineChipListView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let selectAllButton = TimelineChipPanelView.headerButton(
        symbol: "checkmark.circle", tooltip: "Select all")
    private let selectNoneButton = TimelineChipPanelView.headerButton(
        symbol: "xmark.circle", tooltip: "Select none")

    /// A small borderless glyph beside the panel's heading. Drilling down means
    /// deselecting nearly everything, so doing it one chip at a time is the
    /// gesture these two replace (`41 §3.2`).
    private static func headerButton(symbol: String, tooltip: String) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 11, weight: .regular))
        let button = NSButton(image: image ?? NSImage(), target: nil, action: nil)
        button.isBordered = false
        button.bezelStyle = .accessoryBarAction
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        return button
    }

    init(title: String, emptyText: String) {
        super.init(frame: .zero)
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        emptyLabel.stringValue = emptyText
        emptyLabel.font = .systemFont(ofSize: 11)
        emptyLabel.textColor = .tertiaryLabelColor

        scrollView.documentView = list
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        list.onToggle = { [weak self] key in self?.onToggle?(key) }
        list.onContextMenu = { [weak self] key, event in
            self?.onContextMenu?(key, event)
        }

        for child in [titleLabel, scrollView, emptyLabel, selectAllButton, selectNoneButton]
            as [NSView]
        {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        selectAllButton.target = self
        selectAllButton.action = #selector(selectAllClicked)
        selectNoneButton.target = self
        selectNoneButton.action = #selector(selectNoneClicked)
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: selectAllButton.leadingAnchor, constant: -4),
            selectNoneButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            selectNoneButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            selectNoneButton.widthAnchor.constraint(equalToConstant: 16),
            selectNoneButton.heightAnchor.constraint(equalToConstant: 16),
            selectAllButton.trailingAnchor.constraint(
                equalTo: selectNoneButton.leadingAnchor, constant: -2),
            selectAllButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            selectAllButton.widthAnchor.constraint(equalToConstant: 16),
            selectAllButton.heightAnchor.constraint(equalToConstant: 16),
            scrollView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 3),
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setItems(_ items: [Item]) {
        list.items = items
        emptyLabel.isHidden = !items.isEmpty
        // Nothing to select in an empty panel, and each button is dimmed once
        // its gesture would be a no-op — which is also what tells the eye
        // whether a panel is currently filtering anything.
        selectAllButton.isHidden = items.isEmpty
        selectNoneButton.isHidden = items.isEmpty
        selectAllButton.isEnabled = items.contains { !$0.selected }
        selectNoneButton.isEnabled = items.contains(where: \.selected)
        resizeList()
    }

    @objc private func selectAllClicked() { onSelectAll?() }

    @objc private func selectNoneClicked() { onSelectNone?() }

    override func layout() {
        super.layout()
        resizeList()
    }

    /// The list is a plain document view, not autolayout: it has to match the
    /// clip view's width and its own row count in height.
    private func resizeList() {
        list.frame = NSRect(
            x: 0, y: 0,
            width: max(scrollView.contentView.bounds.width, 10),
            height: CGFloat(list.items.count) * TimelineChipListView.rowHeight)
        list.needsDisplay = true
    }
}

@MainActor
private final class TimelineChipListView: NSView {
    static let rowHeight: CGFloat = 21

    var items: [TimelineChipPanelView.Item] = [] {
        didSet { rebuildToolTips() }
    }
    var onToggle: ((String) -> Void)?
    var onContextMenu: ((String, NSEvent) -> NSMenu?)?

    override nonisolated var isFlipped: Bool { true }

    /// One tooltip rect per row. Rebuilt on every item change and on every
    /// resize, because the rects are in this view's own (flipped) coordinates
    /// and its width tracks the clip view.
    private func rebuildToolTips() {
        removeAllToolTips()
        for (index, item) in items.enumerated() {
            guard let tooltip = item.tooltip, !tooltip.isEmpty else { continue }
            let rect = NSRect(
                x: 0, y: CGFloat(index) * Self.rowHeight,
                width: max(bounds.width, 10), height: Self.rowHeight)
            _ = addToolTip(rect, owner: tooltip as NSString, userData: nil)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        rebuildToolTips()
    }

    override func draw(_ dirtyRect: NSRect) {
        let font = NSFont.systemFont(ofSize: 11)
        let countFont = NSFont.systemFont(ofSize: 10)
        for (index, item) in items.enumerated() {
            let rowY = CGFloat(index) * Self.rowHeight
            let rect = CGRect(x: 0, y: rowY, width: bounds.width, height: Self.rowHeight)
            guard rect.intersects(dirtyRect) else { continue }
            let alpha: CGFloat = item.selected ? 1 : 0.4

            let swatchRect = CGRect(x: 5, y: rowY + 5.5, width: 10, height: 10)
            drawSwatch(item.swatch, in: swatchRect, alpha: alpha)

            let countText = "\(item.count)" as NSString
            let countSize = countText.size(withAttributes: [.font: countFont])
            countText.draw(
                at: CGPoint(x: bounds.maxX - countSize.width - 6, y: rowY + 4),
                withAttributes: [
                    .font: countFont,
                    .foregroundColor: NSColor.tertiaryLabelColor.withAlphaComponent(alpha),
                ])

            let textX: CGFloat = 20
            let textWidth = max(bounds.maxX - countSize.width - 12 - textX, 10)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let color = textColor(for: item).withAlphaComponent(alpha)
            (item.text as NSString).draw(
                in: CGRect(x: textX, y: rowY + 3, width: textWidth, height: 15),
                withAttributes: [
                    .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
                ])
        }
    }

    private func textColor(for item: TimelineChipPanelView.Item) -> NSColor {
        if case .person(let resolved) = item.swatch, resolved { return .systemGreen }
        return .labelColor
    }

    private func drawSwatch(
        _ swatch: TimelineChipPanelView.Swatch, in rect: CGRect, alpha: CGFloat
    ) {
        switch swatch {
        case .shape(let shape, let colorIndex):
            let color = TimelinePalette.color(colorIndex).withAlphaComponent(0.85 * alpha)
            color.setFill()
            TimelineShapeDrawing.path(shape, in: rect).fill()
        case .person(let resolved):
            let color = (resolved ? NSColor.systemGreen : NSColor.tertiaryLabelColor)
                .withAlphaComponent(alpha)
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let item = item(at: event) else { return }
        onToggle?(item.key)
    }

    /// A right-click does **not** toggle — it asks for the chip's menu. The
    /// filter panels default to everything selected, so a menu gesture that
    /// also flipped a filter would silently change the picture behind the menu.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let item = item(at: event) else { return nil }
        return onContextMenu?(item.key, event)
    }

    private func item(at event: NSEvent) -> TimelineChipPanelView.Item? {
        let point = convert(event.locationInWindow, from: nil)
        let index = Int(point.y / Self.rowHeight)
        guard items.indices.contains(index) else { return nil }
        return items[index]
    }
}

// MARK: - The preview card

/// Shell-generic and snapshot-fed (`41 §3.1`): the live-resolved target or the
/// snapshot, and nothing else. It must never perform I/O — a rich per-class
/// preview through the provider is deliberately a follow-on.
@MainActor
final class TimelinePreviewCardView: NSView {
    struct Content {
        let icon: NSImage?
        let title: String
        let className: String
        let dateText: String?
        let pills: [AddressColumnPill]
        let rows: [TimelinePreviewRows.Row]
        let footnote: String?
    }

    var onOpen: (() -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let pillRow = TimelinePillRowView()
    private let detailStack = NSStackView()
    private let footnoteLabel = NSTextField(labelWithString: "")
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let placeholderLabel = NSTextField(labelWithString: "Select a marker")
    private let contentStack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        iconView.imageScaling = .scaleProportionallyUpOrDown
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        footnoteLabel.font = .systemFont(ofSize: 10)
        footnoteLabel.textColor = .systemOrange
        placeholderLabel.font = .systemFont(ofSize: 12)
        placeholderLabel.textColor = .tertiaryLabelColor
        openButton.bezelStyle = .rounded
        openButton.controlSize = .small
        openButton.target = self
        openButton.action = #selector(openClicked)

        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = 1

        let header = NSStackView(views: [iconView, headerText()])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 9

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 5
        contentStack.setViews(
            [header, pillRow, detailStack, footnoteLabel, openButton], in: .top)

        for child in [contentStack, placeholderLabel] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 40),
            iconView.heightAnchor.constraint(equalToConstant: 40),
            pillRow.heightAnchor.constraint(equalToConstant: 20),
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            contentStack.bottomAnchor.constraint(
                lessThanOrEqualTo: bottomAnchor, constant: -10),
            pillRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            placeholderLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholderLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        show(nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func headerText() -> NSView {
        let stack = NSStackView(views: [titleLabel, subtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        return stack
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        // Redrawn through `updateLayer` rather than set once, so the card's
        // border and fill follow a light/dark appearance change.
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
    }

    func show(_ content: Content?) {
        guard let content else {
            contentStack.isHidden = true
            placeholderLabel.isHidden = false
            return
        }
        contentStack.isHidden = false
        placeholderLabel.isHidden = true
        iconView.image = content.icon
        titleLabel.stringValue = content.title
        subtitleLabel.stringValue = [content.className, content.dateText]
            .compactMap { $0 }.joined(separator: " · ")
        pillRow.pills = content.pills
        pillRow.isHidden = content.pills.isEmpty
        footnoteLabel.stringValue = content.footnote ?? ""
        footnoteLabel.isHidden = content.footnote == nil

        for view in detailStack.arrangedSubviews {
            detailStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for row in content.rows.prefix(8) {
            detailStack.addArrangedSubview(
                detailRow(row.title, DetailsListView.displayString(for: row.value)))
        }
        detailStack.isHidden = content.rows.isEmpty
    }

    private func detailRow(_ title: String, _ value: String) -> NSView {
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 10)
        name.textColor = .secondaryLabelColor
        name.alignment = .right
        name.lineBreakMode = .byTruncatingTail
        let content = NSTextField(labelWithString: value)
        content.font = .systemFont(ofSize: 10)
        content.lineBreakMode = .byTruncatingTail
        let row = NSStackView(views: [name, content])
        row.orientation = .horizontal
        row.spacing = 7
        name.widthAnchor.constraint(equalToConstant: 92).isActive = true
        return row
    }

    /// The icon arrives a beat after the rest of the card: a shadow answers it
    /// from its live target, or from the snapshot PNG when there is none.
    func updateIcon(_ image: NSImage?) { iconView.image = image }

    @objc private func openClicked() { onOpen?() }
}

/// The preview card's participant pills, drawn by the one shared rule so a
/// person looks the same here, in a Details address column, and in the mail
/// reading pane (`40 §6.2`).
@MainActor
final class TimelinePillRowView: NSView {
    var pills: [AddressColumnPill] = [] { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let font = NSFont.systemFont(ofSize: 10)
        var x: CGFloat = 0
        for (index, pill) in pills.enumerated() {
            let text = pill.text as NSString
            let width = min(text.size(withAttributes: [.font: font]).width + 14, 180)
            if x + width > bounds.width {
                ("+\(pills.count - index)" as NSString).draw(
                    at: CGPoint(x: x + 2, y: 3),
                    withAttributes: [
                        .font: font, .foregroundColor: NSColor.secondaryLabelColor,
                    ])
                return
            }
            let rect = CGRect(x: x, y: 1, width: width, height: bounds.height - 2)
            let path = NSBezierPath(
                roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: rect.height / 2, yRadius: rect.height / 2)
            let textColor: NSColor
            if pill.resolved {
                NSColor.systemGreen.withAlphaComponent(0.16).setFill()
                NSColor.systemGreen.setStroke()
                textColor = .systemGreen
            } else {
                NSColor.controlColor.setFill()
                NSColor.separatorColor.setStroke()
                textColor = .secondaryLabelColor
            }
            path.fill()
            path.lineWidth = 1
            path.stroke()
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            text.draw(
                in: rect.insetBy(dx: 6, dy: 2),
                withAttributes: [
                    .font: font, .foregroundColor: textColor, .paragraphStyle: paragraph,
                ])
            x += width + 4
        }
    }
}

// MARK: - The pane controller

@MainActor
final class TimelinePaneController: NSObject, ContainerPaneController {
    /// `nonisolated` because `ShellObjectProvider.containerPanes(for:)` is a
    /// nonisolated async witness and reads both while building the descriptor.
    nonisolated static let paneID = "shell.timeline"
    nonisolated static let paneTitle = "Timeline View"

    let view: NSView

    private let tag: WPTag
    private let tags: WPTagService
    private let people: PeopleDirectoryService
    private let host: any ProviderHost

    private let canvas = TimelineCanvasView()
    private let peoplePanel = TimelineChipPanelView(
        title: "People", emptyText: "No people known yet")
    private let typesPanel = TimelineChipPanelView(
        title: "Object Types", emptyText: "No members yet")
    private let preview = TimelinePreviewCardView()
    private let showAllButton = NSButton(title: "Show All", target: nil, action: nil)

    private var members: [WPTimelineMember] = []
    private var peopleIndex = TimelinePeopleIndex.Result(chips: [], keysByMember: [])
    private var typeChips: [TimelineTypeChip] = []
    private var stylesByClassKey: [String: TimelineMarkerStyle] = [:]

    /// Everything is selected by default, so what is carried across a rebuild
    /// is the *de*selection (`TimelineChipSelection`).
    private var deselectedPersonKeys: Set<String> = []
    private var deselectedClassKeys: Set<String> = []
    private var knownPersonKeys: Set<String> = []
    private var knownClassKeys: Set<String> = []

    private var zoomInterval: (start: Date, end: Date)?
    private var selectedURI: ObjectURI?
    private var reloadTask: Task<Void, Never>?
    private var iconTask: Task<Void, Never>?

    init(
        tag: WPTag, tags: WPTagService, people: PeopleDirectoryService, host: any ProviderHost
    ) {
        self.tag = tag
        self.tags = tags
        self.people = people
        self.host = host

        let root = NSView()
        showAllButton.bezelStyle = .rounded
        showAllButton.controlSize = .small
        showAllButton.isHidden = true
        preview.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for child in [peoplePanel, preview, typesPanel, canvas, showAllButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        // The strip is about a third of the window, never below a height where
        // stacking has nowhere to grow (`41 §3`).
        let canvasProportion = canvas.heightAnchor.constraint(
            equalTo: root.heightAnchor, multiplier: 0.34)
        canvasProportion.priority = .defaultHigh
        NSLayoutConstraint.activate([
            peoplePanel.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            peoplePanel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            peoplePanel.bottomAnchor.constraint(equalTo: canvas.topAnchor, constant: -6),
            peoplePanel.widthAnchor.constraint(equalToConstant: 210),
            typesPanel.topAnchor.constraint(equalTo: peoplePanel.topAnchor),
            typesPanel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            typesPanel.bottomAnchor.constraint(equalTo: peoplePanel.bottomAnchor),
            typesPanel.widthAnchor.constraint(equalToConstant: 210),
            preview.topAnchor.constraint(equalTo: peoplePanel.topAnchor),
            preview.bottomAnchor.constraint(equalTo: peoplePanel.bottomAnchor),
            preview.leadingAnchor.constraint(
                equalTo: peoplePanel.trailingAnchor, constant: 12),
            preview.trailingAnchor.constraint(
                equalTo: typesPanel.leadingAnchor, constant: -12),
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            canvas.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            canvasProportion,
            showAllButton.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            showAllButton.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -4),
        ])
        view = root

        super.init()

        showAllButton.target = self
        showAllButton.action = #selector(showAll)
        canvas.onSelect = { [weak self] uri in self?.select(uri) }
        canvas.onOpen = { [weak self] uri in self?.open(uri) }
        canvas.onZoom = { [weak self] start, end in
            self?.zoomInterval = (start, end)
            self?.refreshCanvas()
        }
        canvas.onResetZoom = { [weak self] in self?.showAll(nil) }
        peoplePanel.onToggle = { [weak self] key in self?.togglePerson(key) }
        peoplePanel.onContextMenu = { [weak self] key, _ in self?.personMenu(forKey: key) }
        typesPanel.onToggle = { [weak self] key in self?.toggleClass(key) }
        peoplePanel.onSelectAll = { [weak self] in self?.bulkPeople(.selectAll) }
        peoplePanel.onSelectNone = { [weak self] in self?.bulkPeople(.selectNone) }
        typesPanel.onSelectAll = { [weak self] in self?.bulkClasses(.selectAll) }
        typesPanel.onSelectNone = { [weak self] in self?.bulkClasses(.selectNone) }
        preview.onOpen = { [weak self] in
            guard let uri = self?.selectedURI else { return }
            self?.open(uri)
        }
        // A directory edit can merge, split, or recolour chips; nothing else
        // about the timeline changes (`41 §6`). Selector-based like every other
        // observer of this notification, so there is no token to tear down.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(peopleDirectoryDidChange(_:)),
            name: WPSNotifications.peopleDirectoryDidChange,
            object: nil)
        refreshCanvas()
        reload()
    }

    @objc private func peopleDirectoryDidChange(_ notification: Notification) {
        rebuildPresentation()
    }

    // MARK: ContainerPaneController

    /// A full-window pane owns its own selection; the split-pane `show(_:)`
    /// push does not apply.
    func show(_ object: WPObject?) {}

    /// Deliberately ignores what it is handed. With "Group by type" on — the
    /// default — those objects are `WPTagGroup`s, not members, so this is a
    /// **refresh trigger** and the pane re-sources through
    /// `timelineMembers(of:)` (`41 §4`).
    func setObjects(_ objects: [WPObject]) { reload() }

    var selectedObjects: [WPObject] {
        guard let selectedURI,
              let member = members.first(where: { $0.shadowURI == selectedURI })
        else { return [] }
        // The **shadow**, not the target: the Details view lists the same
        // shadows, so switching Timeline ⇄ Details keeps the selection.
        return [member.shadow]
    }

    func selectURIs(_ uris: Set<ObjectURI>) {
        select(members.first { uris.contains($0.shadowURI) }?.shadowURI)
    }

    var showsOwnActivityStatus: Bool { false }

    /// The View-menu zoom protocol is integer levels; a time range is not
    /// expressible in it, so this pane does not partially adopt it (`41 §2.3`).
    var supportsZoom: Bool { false }

    // MARK: Data

    private func reload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            guard let self else { return }
            let members = (try? await self.tags.timelineMembers(of: self.tag)) ?? []
            guard !Task.isCancelled else { return }
            // The pane self-sources, so it cannot depend on which listing path
            // ran: without this a tag whose members were never resolved would
            // never drain and the People panel would stay empty (`41 §4`).
            await self.tags.enqueueForResolution(members.map(\.shadow), of: self.tag)
            guard !Task.isCancelled else { return }
            self.members = members
            self.rebuildPresentation()
        }
    }

    private func rebuildPresentation() {
        peopleIndex = TimelinePeopleIndex.build(
            participantsByMember: members.map(\.participants)
        ) { [people] participant in
            guard let entry = people.resolve(participant) else { return nil }
            return (uri: entry.uri, displayName: entry.displayName)
        }
        var displayNames: [String: String] = [:]
        for member in members where member.className != nil {
            displayNames[member.classKey] = member.displayClassName
        }
        typeChips = TimelineTypeIndex.chips(
            classKeys: members.map(\.classKey), displayNames: displayNames)
        stylesByClassKey = Dictionary(
            uniqueKeysWithValues: typeChips.map { ($0.key, $0.style) })

        let personKeys = peopleIndex.chips.map { (key: $0.key, constituents: $0.constituentKeys) }
        deselectedPersonKeys = TimelineChipSelection.carriedDeselection(
            chips: personKeys, previousDeselected: deselectedPersonKeys,
            previousKeys: knownPersonKeys)
        knownPersonKeys = TimelineChipSelection.knownKeys(chips: personKeys)

        let classKeys = typeChips.map { (key: $0.key, constituents: [String]()) }
        deselectedClassKeys = TimelineChipSelection.carriedDeselection(
            chips: classKeys, previousDeselected: deselectedClassKeys,
            previousKeys: knownClassKeys)
        knownClassKeys = TimelineChipSelection.knownKeys(chips: classKeys)

        if let selectedURI, !members.contains(where: { $0.shadowURI == selectedURI }) {
            self.selectedURI = nil
        }
        refreshPanels()
        refreshCanvas()
        refreshPreview()
    }

    private var filter: TimelineFilter {
        TimelineFilter(
            selectedClassKeys: Set(typeChips.map(\.key)).subtracting(deselectedClassKeys),
            selectedParticipantKeys: Set(peopleIndex.chips.map(\.key))
                .subtracting(deselectedPersonKeys))
    }

    private var visibleMemberIndices: [Int] {
        let filter = self.filter
        return members.indices.filter { index in
            filter.isVisible(
                classKey: members[index].classKey,
                participantKeys: peopleIndex.keysByMember.indices.contains(index)
                    ? peopleIndex.keysByMember[index] : [])
        }
    }

    // MARK: Presentation

    private func refreshPanels() {
        peoplePanel.setItems(peopleIndex.chips.map {
            TimelineChipPanelView.Item(
                key: $0.key, text: $0.text, count: $0.memberCount,
                selected: !deselectedPersonKeys.contains($0.key),
                swatch: .person(resolved: $0.resolved),
                tooltip: chipTooltip($0))
        })
        typesPanel.setItems(typeChips.map {
            TimelineChipPanelView.Item(
                key: $0.key, text: $0.displayName, count: $0.memberCount,
                selected: !deselectedClassKeys.contains($0.key),
                swatch: .shape($0.style.shape, colorIndex: $0.style.colorIndex))
        })
    }

    /// The full text plus, for a resolved chip, the addresses and identities it
    /// absorbed — which is what makes a merge visible after the fact.
    private func chipTooltip(_ chip: TimelinePersonChip) -> String {
        var lines = [chip.text]
        if chip.resolved {
            // What this person answered to here — the visible evidence that a
            // merge took effect, and which address a green chip covers.
            lines.append(contentsOf: chip.constituentKeys.compactMap { key in
                key.hasPrefix("addr:") || key.hasPrefix("name:")
                    ? String(key.dropFirst(5)) : nil
            })
        } else if chip.unresolvedAddresses.isEmpty {
            lines.append("Not in People — right-click to merge into a person")
        } else {
            lines.append("Not in People — right-click to add to a person")
        }
        return lines.joined(separator: "\n")
    }

    private func refreshCanvas() {
        let indices = visibleMemberIndices
        let dated = indices.compactMap { index -> (Int, Date)? in
            members[index].date.map { (index, $0) }
        }.sorted { $0.1 < $1.1 }
        canvas.markers = dated.map { index, date in
            let member = members[index]
            return TimelineCanvasView.Marker(
                uri: member.shadowURI,
                date: date,
                style: stylesByClassKey[member.classKey]
                    ?? TimelineMarkerStyle(shape: .circle, colorIndex: 0),
                tooltip: "\(member.title)\n\(member.displayClassName) · "
                    + DetailsListView.displayString(for: .date(date)))
        }
        // Decision 7: only zooming rescales the axis. The full span is computed
        // from **every** dated member, so toggling a chip changes which markers
        // are drawn and nothing about where they sit.
        let fullSpan = TimelineScale.fullSpan(of: members.compactMap(\.date))
        canvas.visibleInterval = zoomInterval ?? fullSpan
        canvas.undatedCount = indices.count - dated.count
        canvas.selectedURI = selectedURI
        showAllButton.isHidden = zoomInterval == nil
    }

    private func refreshPreview() {
        iconTask?.cancel()
        guard let selectedURI,
              let member = members.first(where: { $0.shadowURI == selectedURI })
        else {
            preview.show(nil)
            return
        }
        let value: (String) -> DetailsValue = { member.shadow.detailsValue(for: $0) }
        let pills = member.participants.map { participant -> AddressColumnPill in
            // One resolution rule for the card and the chips (`42 §4`), so a
            // Slack author merged into a person is green in both.
            let resolved = people.resolve(participant)?.displayName
            let address = participant.address?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !address.isEmpty else {
                return AddressColumnPill(
                    text: resolved ?? participant.name ?? "", address: "",
                    resolved: resolved != nil)
            }
            return AddressPillPresentation.makePill(
                for: AddressPillInput(name: participant.name, address: address),
                resolvedName: resolved)
        }
        preview.show(TimelinePreviewCardView.Content(
            icon: nil,
            title: member.title,
            className: member.displayClassName,
            dateText: member.date.map { DetailsListView.displayString(for: .date($0)) },
            pills: pills,
            rows: TimelinePreviewRows.rows(columns: member.columns, value: value),
            // Plan 29's wording, as a footnote rather than a blocker: an
            // unreachable provider is not a reason to refuse to describe what
            // the shell already knows.
            footnote: member.shadow.isUnverified
                ? "Not verified — \(member.shadow.targetProviderID ?? "provider") unreachable"
                : nil))
        // The one asynchronous thing the card does, and it is not I/O: the
        // shadow answers from its live target when there is one and from the
        // snapshot PNG otherwise.
        iconTask = Task { [weak self] in
            let image = await member.shadow.icon(size: 40)
            guard let self, !Task.isCancelled, self.selectedURI == selectedURI else { return }
            self.preview.updateIcon(image)
        }
    }

    // MARK: Gestures

    private func select(_ uri: ObjectURI?) {
        selectedURI = uri
        canvas.selectedURI = uri
        refreshPreview()
    }

    private func open(_ uri: ObjectURI) {
        // The ordinary shadow open path — forced resolution and all — so a
        // double-click here is byte-identical to one in a tag window.
        Task { [host] in await host.openObject(uri) }
    }

    // MARK: Collapsing a chip into a person (`42 §5`)

    /// Built synchronously from the chips and the directory service's mirror —
    /// a popping menu cannot await (ADR-0125), and nothing here needs to.
    private func personMenu(forKey key: String) -> NSMenu? {
        guard let chip = peopleIndex.chips.first(where: { $0.key == key }) else { return nil }
        let menu = NSMenu()

        if let personURI = chip.personURI {
            let open = NSMenuItem(
                title: "Open \(chip.text)", action: #selector(openPerson(_:)),
                keyEquivalent: "")
            open.target = self
            open.representedObject = personURI
            menu.addItem(open)
            return menu
        }

        guard let candidate = TimelinePersonMerge.candidate(for: chip) else { return nil }
        let suggestions = TimelinePersonMerge.suggestions(
            for: chip, entries: people.allEntries)
        // An addressed chip gains an address; a name-only one gains a declared
        // identity. The two verbs say which, because they are different
        // promises: an address is a fact about the mail, an identity is the user
        // vouching that this name is this person.
        let verb = chip.unresolvedAddresses.isEmpty ? "Merge into" : "Add to"
        if suggestions.isEmpty {
            let item = NSMenuItem(title: "\(verb) Person", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            let submenu = NSMenu()
            for suggestion in suggestions {
                let item = NSMenuItem(
                    title: suggestion.displayName, action: #selector(mergeIntoPerson(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = MergeRequest(
                    candidate: candidate, resolution: .mergeInto(suggestion.uri),
                    chipText: chip.text, personName: suggestion.displayName)
                submenu.addItem(item)
            }
            let parent = NSMenuItem(title: "\(verb) Person", action: nil, keyEquivalent: "")
            parent.submenu = submenu
            menu.addItem(parent)
        }

        let create = NSMenuItem(
            title: "New Person from “\(chip.text)”", action: #selector(mergeIntoPerson(_:)),
            keyEquivalent: "")
        create.target = self
        create.representedObject = MergeRequest(
            candidate: candidate, resolution: .createNew,
            chipText: chip.text, personName: nil)
        menu.addItem(create)
        return menu
    }

    private final class MergeRequest: NSObject {
        let candidate: DirectoryCandidate
        let resolution: DirectoryAddResolution
        let chipText: String
        let personName: String?

        init(
            candidate: DirectoryCandidate, resolution: DirectoryAddResolution,
            chipText: String, personName: String?
        ) {
            self.candidate = candidate
            self.resolution = resolution
            self.chipText = chipText
            self.personName = personName
        }
    }

    @objc private func openPerson(_ sender: NSMenuItem) {
        guard let uri = sender.representedObject as? ObjectURI else { return }
        Task { [host] in await host.openObject(uri) }
    }

    @objc private func mergeIntoPerson(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? MergeRequest else { return }
        Task { [weak self, people] in
            do {
                _ = try await people.add(request.candidate, resolution: request.resolution)
                // Nothing else to do: `add` refreshes the directory, which posts
                // `peopleDirectoryDidChange`, which this pane already observes —
                // so the chips re-resolve and collapse on their own (`41 §6`).
            } catch {
                self?.reportMergeFailure(error, request: request)
            }
        }
    }

    private func reportMergeFailure(_ error: any Error, request: MergeRequest) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = request.personName.map {
            "Could not add “\(request.chipText)” to \($0)."
        } ?? "Could not create a person from “\(request.chipText)”."
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        if let window = view.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func togglePerson(_ key: String) {
        if deselectedPersonKeys.contains(key) {
            deselectedPersonKeys.remove(key)
        } else {
            deselectedPersonKeys.insert(key)
        }
        refreshPanels()
        refreshCanvas()
    }

    private func toggleClass(_ key: String) {
        if deselectedClassKeys.contains(key) {
            deselectedClassKeys.remove(key)
        } else {
            deselectedClassKeys.insert(key)
        }
        refreshPanels()
        refreshCanvas()
    }

    private func bulkPeople(_ bulk: TimelineChipSelection.Bulk) {
        deselectedPersonKeys = TimelineChipSelection.bulkDeselection(
            bulk, chipKeys: peopleIndex.chips.map(\.key))
        refreshPanels()
        refreshCanvas()
    }

    private func bulkClasses(_ bulk: TimelineChipSelection.Bulk) {
        deselectedClassKeys = TimelineChipSelection.bulkDeselection(
            bulk, chipKeys: typeChips.map(\.key))
        refreshPanels()
        refreshCanvas()
    }

    @objc private func showAll(_ sender: Any?) {
        guard zoomInterval != nil else { return }
        zoomInterval = nil
        refreshCanvas()
    }
}

