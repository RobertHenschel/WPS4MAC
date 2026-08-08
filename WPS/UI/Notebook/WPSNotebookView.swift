import AppKit
import WPSKit

@MainActor
protocol WPSNotebookViewDelegate: AnyObject {
    func notebookView(_ view: WPSNotebookView, didSelectTabAt index: Int)
    func notebookViewPageForward(_ view: WPSNotebookView)
    func notebookViewPageBackward(_ view: WPSNotebookView)
    func notebookViewUndo(_ view: WPSNotebookView)
    func notebookViewDefault(_ view: WPSNotebookView)
}

/// Flipped document coordinates keep every notebook page anchored to the top
/// when its content is taller than the visible page body.
private final class NotebookPageDocumentView: NSView {
    override nonisolated var isFlipped: Bool { true }
}

/// The custom WPS notebook control: colored trapezoid tabs, gray beveled page
/// body, page title and count, folded page corner, and the bottom button row.
/// Visual template: reference/notebook-warp4.png.
final class WPSNotebookView: NSView {
    struct Tab {
        let title: String
        let color: NSColor
    }

    weak var delegate: (any WPSNotebookViewDelegate)?

    /// The Warp 4 positional tab palette, measured from the reference
    /// screenshots (colors belong to tab positions, not categories).
    static let tabPalette: [NSColor] = [
        NSColor(srgbRed: 0x86 / 255, green: 0xC6 / 255, blue: 0xDD / 255, alpha: 1),  // cyan
        NSColor(srgbRed: 0x8F / 255, green: 0xC5 / 255, blue: 0xA8 / 255, alpha: 1),  // green
        NSColor(srgbRed: 0x88 / 255, green: 0x8D / 255, blue: 0xBE / 255, alpha: 1),  // periwinkle
        NSColor(srgbRed: 0xD7 / 255, green: 0xB8 / 255, blue: 0xAD / 255, alpha: 1),  // peach
        NSColor(srgbRed: 0xFE / 255, green: 0xF6 / 255, blue: 0xA8 / 255, alpha: 1),  // pale yellow
        NSColor(srgbRed: 0xAC / 255, green: 0x91 / 255, blue: 0xAE / 255, alpha: 1),  // mauve
        NSColor(srgbRed: 0xF2 / 255, green: 0x99 / 255, blue: 0x58 / 255, alpha: 1),  // orange
        NSColor(srgbRed: 0xFC / 255, green: 0xDB / 255, blue: 0x53 / 255, alpha: 1),  // golden yellow
    ]

    static let bodyGray = NSColor(srgbRed: 0xC0 / 255, green: 0xC0 / 255, blue: 0xC0 / 255, alpha: 1)
    private static let lightBevel = NSColor.white
    private static let darkBevel = NSColor(srgbRed: 0x80 / 255, green: 0x80 / 255, blue: 0x80 / 255, alpha: 1)
    private static let deepShadow = NSColor(srgbRed: 0x40 / 255, green: 0x40 / 255, blue: 0x40 / 255, alpha: 1)

    // Layout metrics.
    private let tabHeight: CGFloat = 27
    private let tabSlant: CGFloat = 8
    private let tabCornerRadius: CGFloat = 3
    private let tabOverlap: CGFloat = 9
    private let tabTextSize: CGFloat = 13
    private let headerHeight: CGFloat = 32
    private let buttonRowHeight: CGFloat = 44
    private let margin: CGFloat = 8

    private(set) var tabs: [Tab] = []
    private(set) var selectedIndex = 0
    private var pageTitle = ""
    private var currentPageNumber = 1
    private var pageCount = 1
    private var tabFrames: [CGRect] = []

    private var pageView: NSView?
    private let pageScrollView = NSScrollView()
    private let pageDocumentView = NotebookPageDocumentView()
    private var isSizingPage = false
    private let undoButton = NSButton(title: "Undo", target: nil, action: nil)
    private let defaultButton = NSButton(title: "Default", target: nil, action: nil)
    private let helpButton = NSButton(title: "Help", target: nil, action: nil)

    override nonisolated var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Like the icon canvas: a click on a background notebook acts immediately
    /// (switches tabs) instead of only activating the window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        pageScrollView.borderType = .noBorder
        pageScrollView.drawsBackground = false
        pageScrollView.hasVerticalScroller = true
        pageScrollView.hasHorizontalScroller = false
        pageScrollView.autohidesScrollers = false
        pageScrollView.documentView = pageDocumentView
        addSubview(pageScrollView)

        for button in [undoButton, defaultButton, helpButton] {
            button.bezelStyle = .rounded
            button.target = self
            addSubview(button)
        }
        undoButton.action = #selector(undoPressed(_:))
        defaultButton.action = #selector(defaultPressed(_:))
        helpButton.isEnabled = false  // No help system yet.
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    // MARK: - Configuration

    func setTabs(_ descriptors: [NotebookPageDescriptor]) {
        tabs = descriptors.enumerated().map { index, descriptor in
            let color =
                descriptor.tabColor?.nsColor
                ?? Self.tabPalette[index % Self.tabPalette.count]
            return Tab(title: descriptor.title, color: color)
        }
        selectedIndex = 0
        needsDisplay = true
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        needsDisplay = true
        delegate?.notebookView(self, didSelectTabAt: index)
    }

    /// Installs the visible page. The controller keeps ownership of the view.
    func showPage(view newPageView: NSView, title: String) {
        clearPageFrameObservers()
        pageView?.removeFromSuperview()
        pageView = newPageView
        pageTitle = title
        pageDocumentView.addSubview(newPageView)
        observePageLayout(in: newPageView)
        pageScrollView.contentView.scroll(to: .zero)
        pageScrollView.reflectScrolledClipView(pageScrollView.contentView)
        needsLayout = true
        needsDisplay = true
    }

    func setPagePosition(current: Int, count: Int) {
        let safeCount = max(1, count)
        pageCount = safeCount
        currentPageNumber = min(max(1, current), safeCount)
        needsDisplay = true
    }

    // MARK: - Layout

    private var bodyRect: CGRect {
        CGRect(
            x: margin,
            y: tabHeight,
            width: bounds.width - margin * 2,
            height: bounds.height - tabHeight - buttonRowHeight)
    }

    private var contentRect: CGRect {
        let body = bodyRect
        return CGRect(
            x: body.minX + 14,
            y: body.minY + headerHeight + 8,
            width: body.width - 28,
            height: body.height - headerHeight - 8 - 14)
    }

    override func layout() {
        super.layout()

        pageScrollView.frame = contentRect
        pageScrollView.tile()
        sizePageDocument()

        let buttonY = bounds.height - buttonRowHeight + 8
        let buttonSize = CGSize(width: 84, height: 26)
        let totalWidth = buttonSize.width * 3 + 12 * 2
        var x = (bounds.width - totalWidth) / 2
        for button in [undoButton, defaultButton, helpButton] {
            button.frame = CGRect(origin: CGPoint(x: x, y: buttonY), size: buttonSize)
            x += buttonSize.width + 12
        }

        recomputeTabFrames()
    }

    /// Notebook page controllers intentionally return plain, provider-owned
    /// views rather than a sizing protocol. Measure their laid-out descendants
    /// from the top edge so that both flipped and ordinary AppKit page roots
    /// acquire the correct scrollable document height. Nested scroll views keep
    /// their own scrolling and count only as their visible frame.
    private func sizePageDocument() {
        guard let pageView, !isSizingPage else { return }
        isSizingPage = true
        defer { isSizingPage = false }

        let viewport = pageScrollView.contentSize
        guard viewport.width > 0, viewport.height > 0 else { return }
        let provisionalHeight = max(viewport.height, pageDocumentView.frame.height)
        let provisionalFrame = CGRect(
            x: 0, y: 0, width: viewport.width, height: provisionalHeight)
        pageDocumentView.frame = provisionalFrame
        pageView.frame = provisionalFrame
        pageView.layoutSubtreeIfNeeded()

        let requiredHeight = pageContentHeight(pageView)
        let documentHeight = max(viewport.height, ceil(requiredHeight + 4))
        let documentFrame = CGRect(
            x: 0, y: 0, width: viewport.width, height: documentHeight)
        pageDocumentView.frame = documentFrame
        pageView.frame = documentFrame
        pageView.layoutSubtreeIfNeeded()
        pageScrollView.reflectScrolledClipView(pageScrollView.contentView)
    }

    private func pageContentHeight(_ root: NSView) -> CGFloat {
        var required: CGFloat = 0

        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            let rect = view.convert(view.bounds, to: root)
            let distanceFromTop = root.isFlipped
                ? rect.maxY - root.bounds.minY
                : root.bounds.maxY - rect.minY
            required = max(required, distanceFromTop)
            guard !(view is NSScrollView) else { return }
            for child in view.subviews {
                visit(child)
            }
        }

        for subview in root.subviews {
            visit(subview)
        }
        return required
    }

    /// Dynamic pages rebuild stack contents in place. Watching their stable
    /// container frames makes the global scroll extent follow those changes
    /// without requiring page-specific callbacks or protocol additions.
    private func observePageLayout(in root: NSView) {
        func observe(_ view: NSView) {
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(pageSubviewFrameDidChange(_:)),
                name: NSView.frameDidChangeNotification,
                object: view)
            guard !(view is NSScrollView) else { return }
            for child in view.subviews {
                observe(child)
            }
        }

        for subview in root.subviews {
            observe(subview)
        }
    }

    @objc private func pageSubviewFrameDidChange(_ notification: Notification) {
        guard !isSizingPage else { return }
        needsLayout = true
    }

    private func clearPageFrameObservers() {
        NotificationCenter.default.removeObserver(
            self, name: NSView.frameDidChangeNotification, object: nil)
    }

    private func recomputeTabFrames() {
        let font = NSFont.systemFont(ofSize: tabTextSize, weight: .medium)
        var x = margin + 6
        tabFrames = tabs.map { tab in
            let textWidth = (tab.title as NSString).size(
                withAttributes: [.font: font]).width
            let width = textWidth + tabSlant * 2 + 20
            let frame = CGRect(x: x, y: 4, width: width, height: tabHeight - 4)
            x += width - tabOverlap
            return frame
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        Self.bodyGray.setFill()
        bounds.fill()

        drawBody()
        drawTabs()
        drawHeader()
    }

    private func drawBody() {
        let body = bodyRect

        Self.bodyGray.setFill()
        body.fill()

        // Warp-style thick page frame: a raised double bevel with a deep
        // shadow on the lower/right edges.
        Self.lightBevel.setStroke()
        strokeLine(
            from: CGPoint(x: body.minX + 0.5, y: body.maxY - 1),
            to: CGPoint(x: body.minX + 0.5, y: body.minY + 0.5))
        strokeLine(
            from: CGPoint(x: body.minX + 0.5, y: body.minY + 0.5),
            to: CGPoint(x: body.maxX - 1, y: body.minY + 0.5))
        strokeLine(
            from: CGPoint(x: body.minX + 1.5, y: body.maxY - 3),
            to: CGPoint(x: body.minX + 1.5, y: body.minY + 1.5))
        strokeLine(
            from: CGPoint(x: body.minX + 1.5, y: body.minY + 1.5),
            to: CGPoint(x: body.maxX - 3, y: body.minY + 1.5))

        Self.darkBevel.setStroke()
        strokeLine(
            from: CGPoint(x: body.maxX - 2.5, y: body.minY + 2),
            to: CGPoint(x: body.maxX - 2.5, y: body.maxY - 2.5))
        strokeLine(
            from: CGPoint(x: body.maxX - 2.5, y: body.maxY - 2.5),
            to: CGPoint(x: body.minX + 2, y: body.maxY - 2.5))
        strokeLine(
            from: CGPoint(x: body.maxX - 1.5, y: body.minY + 1),
            to: CGPoint(x: body.maxX - 1.5, y: body.maxY - 1.5))
        strokeLine(
            from: CGPoint(x: body.maxX - 1.5, y: body.maxY - 1.5),
            to: CGPoint(x: body.minX + 1, y: body.maxY - 1.5))

        Self.deepShadow.setStroke()
        strokeLine(
            from: CGPoint(x: body.maxX - 0.5, y: body.minY),
            to: CGPoint(x: body.maxX - 0.5, y: body.maxY - 0.5))
        strokeLine(
            from: CGPoint(x: body.maxX - 0.5, y: body.maxY - 0.5),
            to: CGPoint(x: body.minX, y: body.maxY - 0.5))
    }

    private func drawTabs() {
        if tabFrames.count != tabs.count {
            recomputeTabFrames()
        }
        for index in tabDrawingOrder() {
            drawTab(at: index, active: index == selectedIndex)
        }
    }

    private func drawTab(at index: Int, active: Bool) {
        let frame = visualTabFrame(at: index)
        let tab = tabs[index]
        let fillPath = tabPath(in: frame, closed: true)
        let strokePath = tabPath(in: frame, closed: !active)

        tab.color.setFill()
        fillPath.fill()
        if active {
            // Cover the body top bevel underneath the selected tab. Warp shows
            // selection by connecting the tab face to the page body, not by
            // changing the tab color.
            CGRect(x: frame.minX + 1, y: bodyRect.minY - 1, width: frame.width - 2, height: 3)
                .fill()
        }

        NSColor.black.setStroke()
        strokePath.lineWidth = 1
        strokePath.stroke()

        let font = NSFont.systemFont(ofSize: tabTextSize, weight: active ? .bold : .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.black,
        ]
        let size = (tab.title as NSString).size(withAttributes: attributes)
        let point = CGPoint(
            x: frame.midX - size.width / 2,
            y: frame.minY + (frame.height - size.height) / 2)
        (tab.title as NSString).draw(at: point, withAttributes: attributes)
    }

    private func tabDrawingOrder() -> [Int] {
        let inactive = tabs.indices.reversed().filter { $0 != selectedIndex }
        return inactive + (tabs.indices.contains(selectedIndex) ? [selectedIndex] : [])
    }

    private func visualTabFrame(at index: Int) -> CGRect {
        var frame = tabFrames[index]
        if index == selectedIndex {
            frame = frame.insetBy(dx: -2, dy: 0).offsetBy(dx: 0, dy: -3)
            frame.size.height += 3
        }
        return frame
    }

    private func tabPath(in frame: CGRect, closed: Bool) -> NSBezierPath {
        let radius = min(tabCornerRadius, frame.height * 0.25)
        let leftShoulder = CGPoint(x: frame.minX + tabSlant, y: frame.minY)
        let rightShoulder = CGPoint(x: frame.maxX - tabSlant, y: frame.minY)

        let path = NSBezierPath()
        path.move(to: CGPoint(x: frame.minX, y: frame.maxY))
        path.line(
            to: CGPoint(
                x: leftShoulder.x - radius * 0.35,
                y: leftShoulder.y + radius))
        path.curve(
            to: CGPoint(x: leftShoulder.x + radius, y: leftShoulder.y),
            controlPoint1: CGPoint(
                x: leftShoulder.x - radius * 0.15,
                y: leftShoulder.y + radius * 0.4),
            controlPoint2: CGPoint(
                x: leftShoulder.x + radius * 0.4,
                y: leftShoulder.y))
        path.line(to: CGPoint(x: rightShoulder.x - radius, y: rightShoulder.y))
        path.curve(
            to: CGPoint(
                x: rightShoulder.x + radius * 0.35,
                y: rightShoulder.y + radius),
            controlPoint1: CGPoint(
                x: rightShoulder.x - radius * 0.4,
                y: rightShoulder.y),
            controlPoint2: CGPoint(
                x: rightShoulder.x + radius * 0.15,
                y: rightShoulder.y + radius * 0.4))
        path.line(to: CGPoint(x: frame.maxX, y: frame.maxY))
        if closed {
            path.close()
        }
        return path
    }

    private func drawHeader() {
        let body = bodyRect
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .bold),
            .foregroundColor: NSColor.black,
        ]
        (pageTitle as NSString).draw(
            at: CGPoint(x: body.minX + 14, y: body.minY + 10),
            withAttributes: titleAttributes)

        let countAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.black,
        ]
        let pageText = pageCountText
        let countSize = (pageText as NSString).size(withAttributes: countAttributes)
        let turnRect = pageTurnControlRect(in: body)
        (pageText as NSString).draw(
            at: CGPoint(x: turnRect.minX - countSize.width - 12, y: body.minY + 11),
            withAttributes: countAttributes)

        // Separator under the header.
        let separatorEndX = turnRect.minX - 6

        Self.darkBevel.setStroke()
        strokeLine(
            from: CGPoint(x: body.minX + 10, y: body.minY + headerHeight - 0.5),
            to: CGPoint(x: separatorEndX, y: body.minY + headerHeight - 0.5))
        Self.lightBevel.setStroke()
        strokeLine(
            from: CGPoint(x: body.minX + 10, y: body.minY + headerHeight + 0.5),
            to: CGPoint(x: separatorEndX, y: body.minY + headerHeight + 0.5))

        drawPageTurnControls(in: body)
    }

    private var pageCountText: String {
        "Page \(currentPageNumber) of \(pageCount)"
    }

    private var canPageForward: Bool {
        currentPageNumber < pageCount
    }

    private var canPageBackward: Bool {
        currentPageNumber > 1
    }

    private func pageTurnControlRect(in body: CGRect) -> CGRect {
        CGRect(x: body.maxX - 38, y: body.minY + 6, width: 30, height: 30)
    }

    /// The page-turn dog ear in the upper right of the body.
    private func drawPageTurnControls(in body: CGRect) {
        let control = pageTurnControlRect(in: body)
        let page = CGRect(x: control.minX, y: control.minY, width: 25, height: 25)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.shouldAntialias = false

        let paper = NSBezierPath()
        paper.move(to: CGPoint(x: page.minX, y: page.minY))
        paper.line(to: CGPoint(x: page.minX, y: page.maxY))
        paper.line(to: CGPoint(x: page.maxX, y: page.maxY))
        paper.close()
        Self.bodyGray.setFill()
        paper.fill()
        NSColor.black.setStroke()
        paper.lineWidth = 1
        paper.stroke()

        Self.lightBevel.setStroke()
        strokeLine(
            from: CGPoint(x: page.minX + 3, y: page.minY + 5),
            to: CGPoint(x: page.maxX - 4, y: page.maxY - 2))

        Self.deepShadow.setStroke()
        strokeLine(
            from: CGPoint(x: page.minX + 2, y: page.maxY + 1),
            to: CGPoint(x: page.maxX - 1, y: page.maxY + 1))
        for x in stride(from: page.minX + 5, through: page.maxX - 3, by: 3) {
            strokeLine(
                from: CGPoint(x: x, y: page.maxY + 1),
                to: CGPoint(x: x, y: page.maxY + 3))
        }

        NSGraphicsContext.restoreGraphicsState()

        drawPageTurnSymbol(
            "+",
            centeredAt: CGPoint(x: control.maxX - 6, y: control.minY + 8),
            enabled: canPageForward)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.shouldAntialias = false
        drawPageTurnMinus(
            in: CGRect(x: page.minX + 4, y: page.maxY - 8.5, width: 6.5, height: 4.5),
            enabled: canPageBackward)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawPageTurnSymbol(_ symbol: String, centeredAt center: CGPoint, enabled: Bool) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .bold),
            .foregroundColor: enabled ? NSColor.black : Self.darkBevel,
        ]
        let size = (symbol as NSString).size(withAttributes: attributes)
        (symbol as NSString).draw(
            at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2),
            withAttributes: attributes)
    }

    private func drawPageTurnMinus(in rect: CGRect, enabled: Bool) {
        if enabled {
            NSColor.black.setStroke()
            strokeLine(
                from: CGPoint(x: rect.minX, y: rect.midY),
                to: CGPoint(x: rect.maxX, y: rect.midY))
            return
        }

        Self.lightBevel.setStroke()
        strokeLine(
            from: CGPoint(x: rect.minX, y: rect.minY + 1),
            to: CGPoint(x: rect.maxX, y: rect.minY + 1))
        Self.darkBevel.setStroke()
        strokeLine(
            from: CGPoint(x: rect.minX + 1, y: rect.minY + 3),
            to: CGPoint(x: rect.maxX + 1, y: rect.minY + 3))
    }

    private func strokeLine(from: CGPoint, to: CGPoint) {
        let path = NSBezierPath()
        path.lineWidth = 1
        path.move(to: from)
        path.line(to: to)
        path.stroke()
    }

    // MARK: - Interaction

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let turn = pageTurnControlRect(in: bodyRect)
        let forwardRect = CGRect(
            x: turn.midX, y: turn.minY, width: turn.width / 2, height: turn.height / 2)
        let backwardRect = CGRect(
            x: turn.minX, y: turn.midY, width: turn.width / 2, height: turn.height / 2)
        if canPageForward, forwardRect.insetBy(dx: -4, dy: -4).contains(point) {
            delegate?.notebookViewPageForward(self)
            return
        }
        if canPageBackward, backwardRect.insetBy(dx: -4, dy: -4).contains(point) {
            delegate?.notebookViewPageBackward(self)
            return
        }
        if tabFrames.count != tabs.count {
            recomputeTabFrames()
        }
        for index in tabDrawingOrder().reversed()
        where tabPath(in: visualTabFrame(at: index).insetBy(dx: -1, dy: -2), closed: true)
            .contains(point)
        {
            selectTab(at: index)
            return
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123:  // left arrow
            selectTab(at: max(0, selectedIndex - 1))
        case 124:  // right arrow
            selectTab(at: min(tabs.count - 1, selectedIndex + 1))
        default:
            super.keyDown(with: event)
        }
    }

    @objc private func undoPressed(_ sender: Any?) {
        delegate?.notebookViewUndo(self)
    }

    @objc private func defaultPressed(_ sender: Any?) {
        delegate?.notebookViewDefault(self)
    }
}
