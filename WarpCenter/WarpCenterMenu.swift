import AppKit

/// One drawn row of the WarpCenter popup.
enum WarpCenterMenuRow {
    case entry(WarpCenterEntry)
    case separator
    /// "(empty)" or a failure line — never highlighted, never selectable.
    case message(String)

    /// The rows a listing produces: containers first, a rule, then the leaves
    /// (the grouping in `Reference.png`). An empty group is dropped, so an
    /// all-folder desktop gets no stray rule.
    static func rows(from listing: WarpCenterListing) -> [WarpCenterMenuRow] {
        switch listing {
        case .unavailable(let message):
            return [.message(message)]
        case .entries(let entries) where entries.isEmpty:
            return [.message("(empty)")]
        case .entries(let entries):
            let groups = [entries.filter(\.isContainer), entries.filter { !$0.isContainer }]
                .filter { !$0.isEmpty }
            return groups.enumerated().flatMap { index, group in
                let rule: [WarpCenterMenuRow] = index > 0 ? [.separator] : []
                return rule + group.map { WarpCenterMenuRow.entry($0) }
            }
        }
    }

    var isSelectable: Bool {
        if case .entry = self { return true }
        return false
    }
}

/// What a click on a row means (`00-Basics.md §14.1`). The whole gesture table in
/// one pure place, so it can be read and tested without a window: the controller
/// only switches on the answer.
enum WarpCenterRowAction: Equatable {
    /// Open this level's submenu.
    case expand
    /// Close the submenu this row already has open — clicking it again toggles.
    case collapse
    /// Perform the object's default open action.
    case open
    /// A row with nothing to do: a leaf that cannot be opened, or a right click
    /// on one.
    case nothing

    /// - `isSecondary`: the **right** button, which always means open. A
    ///   container's left click is spoken for by the cascade, so this is the only
    ///   gesture that opens a container — and for a leaf it is simply a second
    ///   way to do what a left click already does.
    static func action(
        isExpandable: Bool, canOpen: Bool, wasExpanded: Bool, isSecondary: Bool
    ) -> WarpCenterRowAction {
        if isSecondary { return canOpen ? .open : .nothing }
        if isExpandable { return wasExpanded ? .collapse : .expand }
        return canOpen ? .open : .nothing
    }
}

/// Whether one open cascade level re-reads in place when the host reports a
/// container changed (`§16`) — pure, like `WarpCenterRowAction`, so the whole
/// rule set is testable without a panel.
///
/// The case this exists for: an IMAP mailbox answers enumeration from its disk
/// cache and reconciles with the server *afterwards*, publishing a change only
/// if mail actually arrived. A container **window** hears that publish and
/// reloads; until `§16` the menu did not, so an expanded mailbox level kept the
/// pre-reconcile cache until it was collapsed and re-expanded — always one
/// visit behind.
enum WarpCenterRefillRule {
    enum Decision: Equatable {
        /// Re-read now, through the level's own listing closure.
        case refill
        /// A read is already in flight and would land pre-change rows; run one
        /// more when it finishes instead of stacking tasks.
        case queue
        case skip
    }

    /// - `levelKey` nil means "not refreshable": the root (snapshot-per-open,
    ///   deliberately), the standalone app (its host reports no changes), and
    ///   any expansion that ended in a message row.
    /// - An open submenu skips even on a match: swapping the parent's rows
    ///   would orphan the submenu the user is inside. The level catches up on
    ///   the next matching change after the submenu closes.
    static func decision(
        levelKey: String?, changedKey: String, hasOpenSubmenu: Bool, isFilling: Bool
    ) -> Decision {
        guard let levelKey, levelKey == changedKey else { return .skip }
        if hasOpenSubmenu { return .skip }
        return isFilling ? .queue : .refill
    }
}

/// The flat OS/2 look: solid gray, square corners, a hard 1 pt border, a navy
/// highlight (`Reference.png`). Fixed colors on purpose — this is a period
/// piece, so it does not follow the system light/dark appearance.
@MainActor
enum WarpCenterMenuTheme {
    static let background = NSColor(red: 0.827, green: 0.827, blue: 0.827, alpha: 1)
    static let border = NSColor(white: 0.20, alpha: 1)
    static let text = NSColor.black
    static let messageText = NSColor(white: 0.40, alpha: 1)
    /// OS/2's `#000080`.
    static let highlight = NSColor(red: 0, green: 0, blue: 0.502, alpha: 1)
    static let highlightText = NSColor.white
    static let separatorShadow = NSColor(white: 0.55, alpha: 1)
    static let separatorLight = NSColor(white: 0.98, alpha: 1)

    static let rowHeight = CGFloat(21)
    static let separatorHeight = CGFloat(7)
    static let iconSize = CGFloat(16)
    static let contentInset = CGFloat(2)
    static let leadingPadding = CGFloat(5)
    static let iconTextGap = CGFloat(7)
    /// Space kept clear at the trailing edge for the submenu triangle, so a
    /// long title can never run into it.
    static let arrowColumn = CGFloat(16)
    static let trailingPadding = CGFloat(8)
    static let minimumWidth = CGFloat(120)

    static var font: NSFont { .menuFont(ofSize: 0) }
}

/// Draws the rows. Owns hover highlighting and reports clicks; knows nothing
/// about windows or dismissal.
final class WarpCenterMenuView: NSView {
    /// A clicked row: its index, its entry, its frame **in screen coordinates**
    /// (which is what positions a submenu against it, `00-Basics.md §13.2`), and
    /// whether the **right** button was used — the gesture that opens (`§14.1`).
    var onSelect: ((Int, WarpCenterEntry, NSRect, Bool) -> Void)?

    /// The row whose submenu is open. It stays lit while the pointer moves on,
    /// so a cascade shows the trail it came down.
    var stickyIndex: Int? {
        didSet {
            guard stickyIndex != oldValue else { return }
            needsDisplay = true
        }
    }

    private let rows: [WarpCenterMenuRow]
    private var highlightedIndex: Int?

    init(rows: [WarpCenterMenuRow]) {
        self.rows = rows
        super.init(frame: NSRect(origin: .zero, size: Self.contentSize(of: rows)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Top-down layout: row 0 is at the top, as drawn.
    override var isFlipped: Bool { true }

    static func contentSize(of rows: [WarpCenterMenuRow]) -> NSSize {
        let theme = WarpCenterMenuTheme.self
        let attributes: [NSAttributedString.Key: Any] = [.font: theme.font]
        var width = theme.minimumWidth
        var height = theme.contentInset * 2
        for row in rows {
            switch row {
            case .separator:
                height += theme.separatorHeight
            case .entry(let entry):
                height += theme.rowHeight
                let text = (entry.title as NSString).size(withAttributes: attributes).width
                width = max(width, theme.leadingPadding + theme.iconSize + theme.iconTextGap
                    + text.rounded(.up) + theme.arrowColumn + theme.trailingPadding)
            case .message(let message):
                height += theme.rowHeight
                let text = (message as NSString).size(withAttributes: attributes).width
                width = max(width, theme.leadingPadding + text.rounded(.up) + theme.trailingPadding)
            }
        }
        return NSSize(width: width.rounded(.up), height: height)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let theme = WarpCenterMenuTheme.self
        theme.background.setFill()
        // The **intersection**, never `dirtyRect` itself: AppKit hands a
        // subview a dirty rect that can extend past its own bounds, and
        // filling that blindly paints over the frame view's border — measured,
        // it erased the whole 1 pt outline.
        dirtyRect.intersection(bounds).fill()

        for (index, row) in rows.enumerated() {
            let frame = rowFrame(at: index)
            guard frame.intersects(dirtyRect) else { continue }
            switch row {
            case .separator:
                draw(separatorIn: frame)
            case .message(let message):
                draw(message, in: frame)
            case .entry(let entry):
                draw(
                    entry, in: frame,
                    highlighted: index == highlightedIndex || index == stickyIndex)
            }
        }
    }

    private func draw(separatorIn frame: NSRect) {
        let y = frame.midY.rounded()
        WarpCenterMenuTheme.separatorShadow.setFill()
        NSRect(x: 1, y: y, width: bounds.width - 2, height: 1).fill()
        WarpCenterMenuTheme.separatorLight.setFill()
        NSRect(x: 1, y: y + 1, width: bounds.width - 2, height: 1).fill()
    }

    private func draw(_ message: String, in frame: NSRect) {
        let theme = WarpCenterMenuTheme.self
        draw(text: message, in: frame, x: theme.leadingPadding, color: theme.messageText)
    }

    private func draw(_ entry: WarpCenterEntry, in frame: NSRect, highlighted: Bool) {
        let theme = WarpCenterMenuTheme.self
        if highlighted {
            theme.highlight.setFill()
            frame.fill()
        }
        let iconRect = NSRect(
            x: theme.leadingPadding,
            y: (frame.midY - theme.iconSize / 2).rounded(),
            width: theme.iconSize,
            height: theme.iconSize)
        // `NSImage` scales to the destination rect and picks the best
        // representation itself, so the shared workspace icon is never mutated.
        entry.icon.draw(
            in: iconRect, from: .zero, operation: .sourceOver, fraction: 1,
            respectFlipped: true, hints: nil)

        let color = highlighted ? theme.highlightText : theme.text
        draw(
            text: entry.title, in: frame,
            x: theme.leadingPadding + theme.iconSize + theme.iconTextGap, color: color)

        // The submenu triangle every container carries in `Reference.png`.
        // Drawn even though this cut opens no submenu: it is the cue that the
        // object is a container.
        if entry.isContainer { drawSubmenuArrow(in: frame, color: color) }
    }

    private func draw(text: String, in frame: NSRect, x: CGFloat, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WarpCenterMenuTheme.font, .foregroundColor: color,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: NSPoint(x: x, y: (frame.midY - size.height / 2).rounded()),
            withAttributes: attributes)
    }

    private func drawSubmenuArrow(in frame: NSRect, color: NSColor) {
        let theme = WarpCenterMenuTheme.self
        let tipX = bounds.width - theme.trailingPadding
        let baseX = tipX - 4
        let midY = frame.midY.rounded()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: baseX, y: midY - 4))
        path.line(to: NSPoint(x: tipX, y: midY))
        path.line(to: NSPoint(x: baseX, y: midY + 4))
        path.close()
        color.setFill()
        path.fill()
    }

    private func rowFrame(at index: Int) -> NSRect {
        var y = WarpCenterMenuTheme.contentInset
        for row in rows.prefix(index) { y += height(of: row) }
        return NSRect(x: 0, y: y, width: bounds.width, height: height(of: rows[index]))
    }

    /// A row in screen coordinates, for positioning its submenu. Goes through
    /// the window rather than adding up frames: this view lives inside a scroll
    /// view, so a scrolled row's own geometry is the only honest source.
    func screenFrame(ofRowAt index: Int) -> NSRect {
        guard rows.indices.contains(index), let window else { return .zero }
        return window.convertToScreen(convert(rowFrame(at: index), to: nil))
    }

    private func height(of row: WarpCenterMenuRow) -> CGFloat {
        if case .separator = row { return WarpCenterMenuTheme.separatorHeight }
        return WarpCenterMenuTheme.rowHeight
    }

    // MARK: - Tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        // `.activeAlways`: the app is an `LSUIElement` accessory that never
        // activates, so hover must work while it is not the active app.
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        highlight(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        highlight(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        setHighlighted(nil)
    }

    /// Load-bearing now that a click *does* something (`§13.5`): these panels are
    /// non-activating and never become key, so without this the first click on a
    /// row is swallowed as an activation click — the same trap the strip itself
    /// hit (`§10` item 4). Invisible while rows were inert.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        report(event, isSecondary: false)
    }

    /// Overridden to nothing, so this view owns the right-button sequence and
    /// therefore receives its `rightMouseUp`. `NSView`'s default would look for a
    /// context menu instead, and the up would never arrive here.
    override func rightMouseDown(with event: NSEvent) {}

    /// The right button opens (`00-Basics.md §14.1`) — acting on the **up**, like
    /// the left one, so a mis-aimed press can still be released elsewhere.
    override func rightMouseUp(with event: NSEvent) {
        report(event, isSecondary: true)
    }

    private func report(_ event: NSEvent, isSecondary: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = index(at: point), case .entry(let entry) = rows[index] else { return }
        onSelect?(index, entry, screenFrame(ofRowAt: index), isSecondary)
    }

    private func highlight(at point: NSPoint) {
        setHighlighted(index(at: point).flatMap { rows[$0].isSelectable ? $0 : nil })
    }

    private func setHighlighted(_ index: Int?) {
        guard index != highlightedIndex else { return }
        highlightedIndex = index
        needsDisplay = true
    }

    private func index(at point: NSPoint) -> Int? {
        rows.indices.first { rowFrame(at: $0).contains(point) }
    }
}
/// Where a submenu goes, as pure geometry (`00-Basics.md §13.2`) — so the
/// right-edge flip and the on-screen clamps are testable without a screen, which
/// is the only part of the cascade that is arithmetic rather than AppKit.
enum WarpCenterSubmenuGeometry {
    /// `content` is the drawn size; the returned frame adds the 1 pt border on
    /// each side. `rowTop` is the top edge of the parent row and `parent` the
    /// parent panel's frame, both in screen coordinates; `screen` is the usable
    /// area (a `visibleFrame`, so a Dock is not covered).
    static func frame(
        content: NSSize, rowTop: CGFloat, parent: NSRect, screen: NSRect
    ) -> NSRect {
        let width = content.width + 2
        let height = min(content.height + 2, screen.height)
        // Butt against the parent's right edge, sharing its 1 pt border.
        var x = parent.maxX - 1
        if x + width > screen.maxX {
            // No room on the right: flip to the parent's left if that fits,
            // otherwise sit against the screen edge and overlap the parent —
            // an unreachable submenu is worse than an overlapping one.
            let flipped = parent.minX - width + 1
            x = flipped >= screen.minX ? flipped : screen.maxX - width
        }
        x = max(x, screen.minX)
        // A submenu's **top** aligns with its row's top, the way every cascading
        // menu does it, then slides to stay on screen. The strip lives on the
        // bottom edge, so the bottom clamp is the one that fires in practice.
        var y = rowTop - height
        if y + height > screen.maxY { y = screen.maxY - height }
        y = max(y, screen.minY)
        return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }
}

/// Puts the rows in square-cornered borderless windows above the strip, cascades
/// a level per expanded row, and takes them away again.
///
/// These are hand-drawn popups rather than `NSMenu`s because `NSMenu`'s frame is
/// system-drawn: rounded corners, a translucent blurred background and its own
/// padding, none of which is configurable (ADR-0167). The cost of that choice is
/// paid here — a real menu would cascade, dismiss and highlight for free
/// (ADR-0169).
@MainActor
final class WarpCenterMenuController {
    /// One open level of the cascade.
    ///
    /// A class, and `@MainActor`, for two reasons: a level's view is *replaced*
    /// when its rows arrive, and its fill task has to be reachable to cancel
    /// when it closes.
    @MainActor
    private final class Level {
        /// Identity that survives an `await`. The fill task captures this `Int`
        /// and nothing else, so a late result can ask whether its level is still
        /// open without holding it alive.
        let id: Int
        let panel: NSPanel
        let anchoring: Anchoring
        var view: WarpCenterMenuView
        /// The row of *this* level whose submenu is open below it.
        var expandedRow: Int?
        /// The fetch filling this level, cancelled when it closes. Nil once the
        /// rows have landed — which is what lets a live refill (`§16`) tell "a
        /// read is already running, queue one more" from "start one now".
        var fill: Task<Void, Never>?
        /// The live-refill pair (`§16`): the opaque key of the container these
        /// rows came from, and the closure that re-reads it. The key arrives
        /// with each fill's *result* (see `WarpCenterLevelContent`); both stay
        /// nil for the root, which remains snapshot-per-open.
        var refreshKey: String?
        var reload: (@MainActor () async -> WarpCenterLevelContent)?
        /// A matching change arrived while a fill was in flight; run one more
        /// read when it lands rather than stacking tasks.
        var needsRefill = false

        init(id: Int, panel: NSPanel, view: WarpCenterMenuView, anchoring: Anchoring) {
            self.id = id
            self.panel = panel
            self.view = view
            self.anchoring = anchoring
        }
    }

    /// How a level's frame is computed — kept per level so replacing "Loading…"
    /// with the real rows can re-derive the frame instead of guessing at it.
    private enum Anchoring {
        /// The root: grows **upward** out of the strip, bottom edge on the
        /// anchor's top edge.
        case root(anchor: NSWindow)
        /// A submenu: beside the row that opened it.
        case submenu(rowTop: CGFloat, parent: NSRect)
    }

    private static let loadingTitle = "Loading\u{2026}"

    private var levels: [Level] = []
    private var monitors: [Any] = []
    private var nextLevelID = 0

    var isOpen: Bool { !levels.isEmpty }

    /// Shows `rows` with the popup's **bottom-left corner** at the anchor
    /// window's top-left, so the menu grows upward out of the strip.
    func present(rows: [WarpCenterMenuRow], above anchor: NSWindow) {
        dismiss()
        guard !rows.isEmpty else { return }
        let root = makeLevel(rows: rows, anchoring: .root(anchor: anchor), index: 0)
        levels = [root]
        root.panel.orderFrontRegardless()
        installDismissMonitors(anchor: anchor)
    }

    func dismiss() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        while let level = levels.popLast() { close(level) }
    }

    // MARK: - Cascading (`00-Basics.md §13.2`) and opening (`§14`)

    /// A click on a row: `WarpCenterRowAction` decides what it means, and the
    /// levels below the clicked one close either way — you clicked something
    /// else, so what was open under it is stale.
    private func select(
        rowAt row: Int, entry: WarpCenterEntry, rowFrame: NSRect,
        atLevel index: Int, isSecondary: Bool
    ) {
        guard levels.indices.contains(index) else { return }
        let parent = levels[index]
        let action = WarpCenterRowAction.action(
            isExpandable: entry.children != nil,
            canOpen: entry.openAction != nil,
            // Clicking the row whose submenu is already open closes it — the
            // same toggle the strip itself has.
            wasExpanded: parent.expandedRow == row,
            isSecondary: isSecondary)
        // A right click never disturbs the cascade it was aimed through: the
        // whole thing is about to be dismissed anyway.
        if action != .open { collapse(below: index) }
        switch action {
        case .collapse, .nothing:
            return
        case .open:
            perform(entry.openAction)
            return
        case .expand:
            break
        }
        guard let children = entry.children else { return }

        parent.expandedRow = row
        parent.view.stickyIndex = row

        // The level appears **now**, with a loading row, and is filled when the
        // fetch returns. That is only possible because the popup is ours: an
        // `NSMenu` populates synchronously, which is exactly why `§8` parked
        // cascades until ADR-0167 removed the constraint.
        let child = makeLevel(
            rows: [.message(Self.loadingTitle)],
            anchoring: .submenu(rowTop: rowFrame.maxY, parent: parent.panel.frame),
            index: index + 1)
        child.reload = children
        levels.append(child)
        child.panel.orderFrontRegardless()
        startFill(child)
    }

    /// One read of a level's contents through its own listing closure — the
    /// initial fill after `select` opens it with a loading row, and every live
    /// refill after (`§16`). The caller guarantees no fill is in flight;
    /// `containerContentsChanged` queues instead when one is.
    private func startFill(_ level: Level) {
        guard let reload = level.reload else { return }
        let id = level.id
        level.fill = Task { @MainActor [weak self] in
            let content = await reload()
            guard let self, !Task.isCancelled,
                  // The level's **id**, not a captured object: a fill whose
                  // level was closed, or replaced by a sibling's, has nothing to
                  // fill and must not resurrect it.
                  let index = self.levels.firstIndex(where: { $0.id == id })
            else { return }
            let level = self.levels[index]
            level.fill = nil
            level.refreshKey = content.refreshKey
            // A row of this level may have been expanded while the read ran (a
            // refill's rows are the old live ones, not "Loading…"). Swapping
            // the rows out from under that open submenu would orphan it, so
            // keep the stale rows — the submenu is what the user is using.
            if level.expandedRow == nil {
                self.setRows(
                    WarpCenterMenuRow.rows(from: content.listing), on: level, index: index)
            }
            if level.needsRefill {
                level.needsRefill = false
                self.startFill(level)
            }
        }
    }

    /// The host reports one container's contents changed (`§16`): every open
    /// level whose rows came from that container re-reads in place, through the
    /// same closure that filled it. The root and the standalone app carry no
    /// keys and are never touched; a level whose submenu is open keeps its rows
    /// (see `WarpCenterRefillRule`).
    func containerContentsChanged(key: String) {
        for level in levels {
            switch WarpCenterRefillRule.decision(
                levelKey: level.refreshKey, changedKey: key,
                hasOpenSubmenu: level.expandedRow != nil,
                isFilling: level.fill != nil)
            {
            case .refill: startFill(level)
            case .queue: level.needsRefill = true
            case .skip: break
            }
        }
    }

    /// Runs an object's default open action and takes the whole cascade away
    /// (`§14.2`) — the menu's job is done once something opens.
    ///
    /// **Dismissal is deferred into the task on purpose.** This is called from
    /// inside the row view's own `mouseUp`, and tearing down the window that is
    /// dispatching that event is the classic AppKit use-after-free. A task
    /// created here is enqueued, so it runs once the event has been dispatched —
    /// still before the opened window or any error alert appears.
    private func perform(_ action: (@MainActor () async -> Void)?) {
        guard let action else { return }
        Task { @MainActor in
            self.dismiss()
            await action()
        }
    }

    /// Closes every level deeper than `index` and un-sticks its parent row.
    private func collapse(below index: Int) {
        guard levels.indices.contains(index) else { return }
        while levels.count > index + 1, let deepest = levels.popLast() { close(deepest) }
        levels[index].expandedRow = nil
        levels[index].view.stickyIndex = nil
    }

    /// Esc walks a cascade back one level rather than discarding all of it; at
    /// the root there is nothing left to walk.
    private func closeDeepestLevel() {
        guard levels.count > 1 else { return dismiss() }
        collapse(below: levels.count - 2)
    }

    /// Cancelling the fill stops *this* side of the wait. Note it does not
    /// necessarily stop the provider: almost nothing under `children(of:)`
    /// observes cancellation, so a closed submenu can leave a network read
    /// running to completion — wasteful, never wrong (`§13.4`).
    private func close(_ level: Level) {
        level.fill?.cancel()
        level.panel.orderOut(nil)
    }

    // MARK: - Panels

    private func makeLevel(
        rows: [WarpCenterMenuRow], anchoring: Anchoring, index: Int
    ) -> Level {
        let content = WarpCenterMenuView.contentSize(of: rows)
        let frame = Self.frame(for: content, anchoring: anchoring)
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isFloatingPanel = true
        // Above the strip's `.statusBar`, so the menu is never covered by it.
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.hasShadow = true
        panel.acceptsMouseMovedEvents = true
        // Square corners: a borderless window has none of its own, and the
        // frame view paints the flat background and the hard border.
        panel.backgroundColor = WarpCenterMenuTheme.background
        let level = Level(
            id: nextLevelID, panel: panel,
            view: WarpCenterMenuView(rows: rows), anchoring: anchoring)
        nextLevelID += 1
        install(rows: rows, content: content, frame: frame, on: level, index: index)
        return level
    }

    /// Swaps a level's rows in place, re-deriving its frame from its own
    /// anchoring — a submenu keeps the row it hangs off, the root keeps its
    /// corner, and both resize to whatever arrived.
    private func setRows(_ rows: [WarpCenterMenuRow], on level: Level, index: Int) {
        let content = WarpCenterMenuView.contentSize(of: rows)
        let frame = Self.frame(for: content, anchoring: level.anchoring)
        level.view = WarpCenterMenuView(rows: rows)
        install(rows: rows, content: content, frame: frame, on: level, index: index)
        level.panel.setFrame(frame, display: true)
    }

    private func install(
        rows: [WarpCenterMenuRow], content: NSSize, frame: NSRect,
        on level: Level, index: Int
    ) {
        level.view.onSelect = { [weak self] row, entry, rowFrame, isSecondary in
            self?.select(
                rowAt: row, entry: entry, rowFrame: rowFrame,
                atLevel: index, isSecondary: isSecondary)
        }
        // A clip view rather than a plain content view, so a level with more
        // rows than fit on screen scrolls instead of losing rows silently.
        let scroll = NSScrollView(frame: NSRect(
            x: 1, y: 1, width: frame.width - 2, height: frame.height - 2))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = content.height > frame.height - 2
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.documentView = level.view
        level.panel.contentView = WarpCenterMenuFrameView(
            frame: NSRect(origin: .zero, size: frame.size))
        level.panel.contentView?.addSubview(scroll)
    }

    private static func frame(for content: NSSize, anchoring: Anchoring) -> NSRect {
        switch anchoring {
        case .root(let anchor):
            let screen = anchor.screen ?? NSScreen.screens.first
            let available = (screen?.visibleFrame.maxY ?? anchor.frame.maxY) - anchor.frame.maxY
            let height = min(content.height + 2, max(available, WarpCenterMenuTheme.rowHeight))
            return NSRect(
                x: anchor.frame.minX,
                y: anchor.frame.maxY,
                width: content.width + 2,
                height: height)
        case .submenu(let rowTop, let parent):
            let screen = NSScreen.screens.first { $0.frame.intersects(parent) }?.visibleFrame
                ?? NSScreen.screens.first?.visibleFrame
                ?? parent
            return WarpCenterSubmenuGeometry.frame(
                content: content, rowTop: rowTop, parent: parent, screen: screen)
        }
    }

    // MARK: - Dismissal

    /// A click anywhere but the cascade closes it. The click that lands on the
    /// **strip** is swallowed, so it toggles the menu shut instead of being
    /// dismissed here and immediately reopened by the button's own handler.
    private func installDismissMonitors(anchor: NSWindow) {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            // `assumeIsolated` cannot wrap this: it requires a `Sendable`
            // result and `NSEvent` is not one. The decision is made inside the
            // isolated body; only the swallow flag crosses back out.
            var swallow = false
            MainActor.assumeIsolated {
                guard let self else { return }
                // Inside **any** open level is the cascade being used: deliver
                // the click untouched and let the row's own handler decide what
                // it means. One `window` could not express this — it is why the
                // stack replaced it (`§13.2`).
                guard !self.levels.contains(where: { $0.panel === event.window }) else { return }
                swallow = event.window === anchor
                self.dismiss()
            }
            return swallow ? nil : event
        }) {
            monitors.append(local)
        }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { [weak self] event in
            guard event.keyCode == 53 else { return event }  // Esc
            MainActor.assumeIsolated { self?.closeDeepestLevel() }
            return nil
        }) {
            monitors.append(keys)
        }
    }
}

/// Paints the popup's flat background and its hard 1 pt border.
final class WarpCenterMenuFrameView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        WarpCenterMenuTheme.background.setFill()
        dirtyRect.intersection(bounds).fill()
        WarpCenterMenuTheme.border.setStroke()
        let border = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1
        border.stroke()
    }
}
