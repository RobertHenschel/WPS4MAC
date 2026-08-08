import AppKit
import WPSKit

/// One row of the details list: display snapshot, lazily loaded small icon.
@MainActor
private final class DetailsRowItem {
    let object: WPObject
    var icon: NSImage?
    var iconRequested = false
    var iconLoadedForOpenState = false
    var selected = false
    /// Prefetched tear-off drag image (templates/shadows/shadowable objects).
    var dragImage: NSImage?

    init(_ object: WPObject) { self.object = object }
}

/// Selection, keyboard navigation, type-ahead, rubber-band, and icon loading
/// shared by both panes of the split (`15 §4.3`). The plan describes the split
/// as "one flipped document view for rows" — realized here as one row/
/// selection model driving two column-sliced `DetailsPaneView`s, so a row's
/// selection/focus is a single source of truth regardless of which pane the
/// pointer is over.
@MainActor
private final class DetailsRowModel {
    weak var containerDelegate: (any ContainerViewDelegate)?
    /// Called whenever presentation state (selection) changes, so both panes
    /// redraw together.
    var needsDisplayBothPanes: (() -> Void)?
    var onSelectionChanged: (([WPObject]) -> Void)?
    /// Called after a header interaction commits a new ordered sort chain, so
    /// the owner can persist it (`15 §6`).
    var onSortChanged: (([DetailsViewEA.SortCriterion]) -> Void)?
    /// Routes a context-menu/keyboard Rename request up to the composite
    /// `DetailsListView`, which edits the Title cell in the left pane if
    /// visible, else falls back to Properties (`15 §4.1`).
    var beginRename: ((ObjectURI) -> Void)?
    /// Asks the owning `DetailsListView` to scroll the shared vertical
    /// position so the row at this index sits below the sticky header. Only
    /// the keyboard paths (arrows, type-ahead) use it — a clicked row is
    /// visible by definition.
    var revealRow: ((Int) -> Void)?
    /// Resolves one address to a known person's display name, or nil
    /// (`40 §6.1`). Synchronous on purpose: this runs once per pill per
    /// repaint, and the shell's directory snapshot makes it a dictionary hit.
    /// Left nil when no provider publishes a directory, which is exactly what
    /// renders every pill neutral.
    var resolveAddress: ((String) -> String?)?

    private(set) var items: [DetailsRowItem] = []
    private(set) var objectCommands: [ObjectURI: [ProviderObjectCommand]] = [:]
    private(set) var summarizableObjects: Set<ObjectURI> = []
    private(set) var busyCommandObjects: Set<ObjectURI> = []
    private var openObjectURIs: Set<ObjectURI> = []
    private var classDisplayNames: [String: String] = [:]
    private var providerDisplayNames: [String: String] = [:]
    /// Precomputed once by the shell for this container refresh. Row values
    /// only perform dictionary lookups, never registry I/O.
    private var tagLabels: [ObjectURI: [WPSTagLabel]] = [:]
    /// Computed by the same shell pass that produced `tagLabels`
    /// (`32-tag-suggestion-rules.md §5`); row drawing only looks it up.
    private var tagSuggestions: [ObjectURI: [WPTagSuggestion]] = [:]
    /// The moving end of a range selection (also the keyboard cursor).
    private var focusedItemURI: ObjectURI?
    /// The fixed end of a range selection: the row a plain click, ⌘-click, or
    /// unshifted arrow last established. Shift-click and Shift-arrow both
    /// select `anchor…focus`, so the two gestures extend the same range
    /// (`ListSelectionRange`).
    private var selectionAnchorURI: ObjectURI?
    private var typeAhead = TypeAheadMatcher()

    /// One ordered sort chain applies to the whole view regardless of which
    /// pane each criterion lives in (`15 §4.4`).
    private(set) var sortCriteria: [DetailsViewEA.SortCriterion] = [
        .init(columnID: DetailsUniversalColumn.title.id)
    ]

    let headerHeight: CGFloat = 24
    let rowHeight: CGFloat = 22
    let iconSize: CGFloat = 16

    var itemCount: Int { items.count }

    /// Sets the sort chain without re-sorting already-loaded rows (used when
    /// applying a persisted/default sort before the first `setObjects`).
    func configureSort(_ criteria: [DetailsViewEA.SortCriterion]) {
        sortCriteria = criteria
    }

    /// Replaces the list contents. Selection and focus survive by URI; rows
    /// sort by the current ordered criteria (Details view has no manual
    /// mode).
    func setObjects(
        _ objects: [WPObject], openObjectURIs: Set<ObjectURI>,
        classDisplayNames: [String: String] = [:],
        providerDisplayNames: [String: String] = [:],
        tagLabels: [ObjectURI: [WPSTagLabel]] = [:],
        tagSuggestions: [ObjectURI: [WPTagSuggestion]] = [:],
        objectCommands: [ObjectURI: [ProviderObjectCommand]] = [:],
        summarizableObjects: Set<ObjectURI> = [],
        busyCommandObjects: Set<ObjectURI> = []
    ) {
        self.openObjectURIs = openObjectURIs
        self.classDisplayNames = classDisplayNames
        self.providerDisplayNames = providerDisplayNames
        self.tagLabels = tagLabels
        self.tagSuggestions = tagSuggestions
        self.objectCommands = objectCommands
        self.summarizableObjects = summarizableObjects
        self.busyCommandObjects = busyCommandObjects
        let previousSelection = Set(items.filter(\.selected).map { $0.object.uri })
        let previousFocus = focusedItemURI
        items = objects.map(DetailsRowItem.init)
        sortItemsInPlace()
        for item in items {
            item.selected = previousSelection.contains(item.object.uri)
        }
        let liveURIs = Set(items.map(\.object.uri))
        if let previousFocus, liveURIs.contains(previousFocus) {
            focusedItemURI = previousFocus
        } else {
            focusedItemURI = items.first(where: \.selected)?.object.uri
        }
        // The anchor survives a reload the same way selection and focus do —
        // by URI. A row that went away takes its range with it.
        if let anchor = selectionAnchorURI, !liveURIs.contains(anchor) {
            selectionAnchorURI = focusedItemURI
        }
        prefetchDragImages()
    }

    /// Prefetches the tear-off drag image for objects that can be dragged out
    /// of this container (template product art, or the object's own icon for
    /// shadows/shadowable objects), mirroring `IconCanvasView`.
    private func prefetchDragImages() {
        for item in items where item.object.capabilities.contains(.template)
            || item.object.capabilities.contains(.shadowable)
            || item.object is WPShadow
        {
            let size = iconSize
            Task { [weak self, weak item] in
                guard let self, let item else { return }
                let image = await self.containerDelegate?.dragImage(for: item.object, size: size)
                guard self.items.contains(where: { $0 === item }) else { return }
                item.dragImage = image
            }
        }
    }

    /// Plain click keeps the original one-column behavior. Shift-click adds a
    /// new last criterion or reverses an existing criterion in place.
    func applySort(columnID: String, extending: Bool) {
        if extending {
            if let index = sortCriteria.firstIndex(where: { $0.columnID == columnID }) {
                sortCriteria[index].ascending.toggle()
            } else {
                sortCriteria.append(.init(columnID: columnID))
            }
        } else if sortCriteria.first?.columnID == columnID {
            let ascending = !(sortCriteria.first?.ascending ?? true)
            sortCriteria = [.init(columnID: columnID, ascending: ascending)]
        } else {
            sortCriteria = [.init(columnID: columnID)]
        }
        commitSortChange()
    }

    /// Explicit header-menu operation: replace the chain or append/update one
    /// criterion with the requested direction.
    func setSort(columnID: String, ascending: Bool, extending: Bool) {
        if extending {
            if let index = sortCriteria.firstIndex(where: { $0.columnID == columnID }) {
                sortCriteria[index].ascending = ascending
            } else {
                sortCriteria.append(.init(columnID: columnID, ascending: ascending))
            }
        } else {
            sortCriteria = [.init(columnID: columnID, ascending: ascending)]
        }
        commitSortChange()
    }

    func removeSortCriterion(columnID: String) {
        let oldCount = sortCriteria.count
        sortCriteria.removeAll { $0.columnID == columnID }
        guard sortCriteria.count != oldCount else { return }
        commitSortChange()
    }

    func clearSort() {
        guard !sortCriteria.isEmpty else { return }
        sortCriteria = []
        commitSortChange()
    }

    func sortCriterion(for columnID: String) -> (criterion: DetailsViewEA.SortCriterion, rank: Int)? {
        guard let index = sortCriteria.firstIndex(where: { $0.columnID == columnID }) else {
            return nil
        }
        return (sortCriteria[index], index + 1)
    }

    private func commitSortChange() {
        sortItemsInPlace()
        needsDisplayBothPanes?()
        onSortChanged?(sortCriteria)
    }

    /// The value to show/sort by for `object`/`columnID`, resolved with this
    /// model's current `classDisplayNames` so drawing and sorting never see
    /// two different ideas of what the Object Class column reads.
    func value(for object: WPObject, columnID: String) -> DetailsValue {
        DetailsListColumn.value(
            for: object, columnID: columnID, classDisplayNames: classDisplayNames,
            providerDisplayNames: providerDisplayNames, tagLabels: tagLabels)
    }

    func tagLabels(for object: WPObject) -> [WPSTagLabel] {
        let targetURI = (object as? WPShadow)?.target?.uri ?? object.uri
        return tagLabels[targetURI] ?? []
    }

    func tagSuggestions(for object: WPObject) -> [WPTagSuggestion] {
        let targetURI = (object as? WPShadow)?.target?.uri ?? object.uri
        return tagSuggestions[targetURI] ?? tagSuggestions[object.uri] ?? []
    }

    var hasTagSuggestions: Bool { !tagSuggestions.isEmpty }

    /// The resolved pills for one `.addressPills` cell, or **nil** when the
    /// object publishes no structured addresses for this column — a legacy
    /// cache row that only ever had a summary string. Nil means "draw the
    /// ordinary text value", which is the fallback the kit's `.addressPills`
    /// contract reserves.
    func addressPills(for object: WPObject, columnID: String) -> [AddressColumnPill]? {
        guard let inputs = object.addressPills(for: columnID) else { return nil }
        return inputs.map { input in
            AddressPillPresentation.makePill(
                for: input, resolvedName: resolveAddress?(input.address))
        }
    }

    private func sortItemsInPlace() {
        let criteria = sortCriteria
        items.sort { lhs, rhs in
            for criterion in criteria {
                let a = value(for: lhs.object, columnID: criterion.columnID)
                let b = value(for: rhs.object, columnID: criterion.columnID)
                if a.isNone != b.isNone { return b.isNone }
                if !a.isNone {
                    if DetailsValue.isOrderedBefore(a, b) { return criterion.ascending }
                    if DetailsValue.isOrderedBefore(b, a) { return !criterion.ascending }
                }
            }
            let titleOrder = lhs.object.title.localizedStandardCompare(rhs.object.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.object.uri.rawValue < rhs.object.uri.rawValue
        }
    }

    var selectedObjects: [WPObject] { items.filter(\.selected).map(\.object) }

    func selectURIs(_ uris: Set<ObjectURI>) {
        for item in items { item.selected = uris.contains(item.object.uri) }
        focusedItemURI = items.first(where: \.selected)?.object.uri
        selectionAnchorURI = focusedItemURI
        onSelectionChanged?(selectedObjects)
    }

    /// Applies one window open/close transition; `redraw` invalidates the
    /// affected row in the pane(s) that draw the icon.
    func refreshOpenState(for uri: ObjectURI, isOpen: Bool, redraw: (Int) -> Void) {
        if isOpen {
            openObjectURIs.insert(uri)
        } else {
            openObjectURIs.remove(uri)
        }
        for (index, item) in items.enumerated()
        where ((item.object as? WPShadow)?.target?.uri ?? item.object.uri) == uri {
            guard item.iconLoadedForOpenState != isOpen else { continue }
            item.icon = nil
            item.iconRequested = false
            redraw(index)
        }
    }

    func item(at index: Int) -> DetailsRowItem? {
        items.indices.contains(index) ? items[index] : nil
    }

    func rowRect(at index: Int, width: CGFloat) -> CGRect {
        CGRect(
            x: 0, y: headerHeight + CGFloat(index) * rowHeight, width: width, height: rowHeight)
    }

    func rowIndex(atY y: CGFloat) -> Int? {
        guard y >= headerHeight else { return nil }
        let index = Int((y - headerHeight) / rowHeight)
        return index >= 0 && index < items.count ? index : nil
    }

    func contentHeight() -> CGFloat {
        headerHeight + CGFloat(items.count) * rowHeight + 4
    }

    // MARK: - Selection

    /// Shift extends the range from the anchor to `item`, replacing whatever
    /// was selected (Finder's rule); Command toggles one row and re-anchors
    /// there. A plain click on a row that is *already* part of a
    /// multi-selection deliberately leaves the selection intact, so the drag
    /// it may be starting carries every selected row.
    func select(_ item: DetailsRowItem, extending: Bool, toggling: Bool) {
        if extending, !toggling {
            extendSelection(to: item)
            return
        }
        if toggling {
            item.selected.toggle()
        } else if !item.selected {
            for other in items { other.selected = false }
            item.selected = true
        }
        focusedItemURI = item.selected
            ? item.object.uri : items.first(where: \.selected)?.object.uri
        selectionAnchorURI = item.object.uri
        needsDisplayBothPanes?()
        onSelectionChanged?(selectedObjects)
    }

    func selectOnly(_ item: DetailsRowItem) {
        for other in items { other.selected = other === item }
        focusedItemURI = item.object.uri
        selectionAnchorURI = item.object.uri
        needsDisplayBothPanes?()
        onSelectionChanged?(selectedObjects)
    }

    func selectAll() {
        guard !items.isEmpty else { return }
        for item in items { item.selected = true }
        selectionAnchorURI = items.first?.object.uri
        focusedItemURI = items.last?.object.uri
        needsDisplayBothPanes?()
        onSelectionChanged?(selectedObjects)
    }

    func clearSelection() {
        for item in items { item.selected = false }
        focusedItemURI = nil
        selectionAnchorURI = nil
        resetTypeAhead()
        needsDisplayBothPanes?()
        onSelectionChanged?(selectedObjects)
    }

    private func anchorIndex() -> Int? {
        guard let selectionAnchorURI else { return nil }
        return items.firstIndex { $0.object.uri == selectionAnchorURI }
    }

    private func extendSelection(to item: DetailsRowItem) {
        guard let cursor = items.firstIndex(where: { $0 === item }) else { return }
        selectRange(anchor: anchorIndex() ?? cursor, cursor: cursor)
    }

    /// Selects exactly `anchor…cursor` and leaves the cursor as the focused
    /// row, so a following Shift-arrow grows or shrinks the same range.
    private func selectRange(anchor: Int, cursor: Int) {
        guard items.indices.contains(anchor), items.indices.contains(cursor) else { return }
        let range = ListSelectionRange.indices(anchor: anchor, cursor: cursor)
        for (index, item) in items.enumerated() { item.selected = range.contains(index) }
        selectionAnchorURI = items[anchor].object.uri
        focusedItemURI = items[cursor].object.uri
        needsDisplayBothPanes?()
        onSelectionChanged?(selectedObjects)
    }

    /// Rubber-band selection is row-based (a Y range), not a 2D rect, so it
    /// applies identically regardless of which pane's width produced it.
    func updateRubberBand(minY: CGFloat, maxY: CGFloat, extending: Bool) {
        for (index, item) in items.enumerated() {
            let rect = rowRect(at: index, width: 0)
            let inBand = rect.maxY >= minY && rect.minY <= maxY
            item.selected = inBand || (extending && item.selected)
        }
        focusedItemURI = items.first(where: \.selected)?.object.uri
        selectionAnchorURI = focusedItemURI
        needsDisplayBothPanes?()
        onSelectionChanged?(selectedObjects)
    }

    /// One arrow keystroke. Unshifted it moves the single selection; with
    /// Shift held it moves the cursor and re-selects `anchor…cursor`, so
    /// reversing direction shrinks the range instead of leaving rows behind.
    func moveSelection(by delta: Int, extending: Bool = false) {
        guard let cursor = ListSelectionRange.movedCursor(
            from: navigationAnchorIndex(), by: delta, count: items.count)
        else { return }
        if extending {
            selectRange(anchor: anchorIndex() ?? cursor, cursor: cursor)
            revealRow?(cursor)
        } else {
            selectAndReveal(at: cursor)
        }
    }

    /// The keyboard selection step: select the row *and* bring it into view,
    /// so a match further down the list isn't silently selected off-screen.
    private func selectAndReveal(at index: Int) {
        selectOnly(items[index])
        revealRow?(index)
    }

    private func navigationAnchorIndex() -> Int? {
        if let focusedItemURI,
            let focused = items.firstIndex(where: { $0.object.uri == focusedItemURI }),
            items[focused].selected
        {
            return focused
        }
        return items.firstIndex(where: \.selected)
    }

    func openSelected() {
        for object in selectedObjects { containerDelegate?.openObject(object) }
    }

    /// Performs the Delete-key command for the current selection, reporting
    /// whether it claimed the keystroke. Applied per object, exactly as
    /// `openSelected` fans a Return out over the selection.
    func performDeleteKeyCommand(for event: NSEvent) -> Bool {
        guard DeleteKeyBinding.isDeleteKey(
            keyCode: event.keyCode, modifiers: event.modifierFlags),
            let containerDelegate
        else { return false }
        let selection = selectedObjects
        guard let command = DeleteKeyBinding.command(
            for: selection, commands: objectCommands, busy: busyCommandObjects)
        else { return false }
        resetTypeAhead()
        for object in selection { containerDelegate.performCommand(command, on: object) }
        return true
    }

    func openContext(_ object: WPObject) {
        containerDelegate?.openObject(object)
    }

    // MARK: - Type-ahead

    func handleTypeAhead(_ event: NSEvent) -> Bool {
        guard let input = TypeAheadMatcher.input(from: event) else { return false }
        if let index = typeAhead.match(
            input: input, at: event.timestamp, titles: items.map(\.object.title))
        {
            selectAndReveal(at: index)
        }
        return true
    }

    /// Clears an in-progress type-ahead buffer; returns whether it did.
    @discardableResult
    func resetTypeAheadIfEscapable() -> Bool {
        typeAhead.resetIfActive()
    }

    func resetTypeAhead() {
        typeAhead.reset()
    }

    // MARK: - Icons

    func requestIcon(for item: DetailsRowItem, redraw: @escaping () -> Void) {
        guard !item.iconRequested else { return }
        item.iconRequested = true
        let object = item.object
        let size = iconSize
        let isOpen = isItemOpen(item)
        item.iconLoadedForOpenState = isOpen
        Task { [weak self] in
            guard let self else { return }
            let icon = await self.containerDelegate?.icon(for: object, size: size, isOpen: isOpen)
            guard self.items.contains(where: { $0 === item }),
                item.iconLoadedForOpenState == isOpen
            else { return }
            item.icon = icon
            redraw()
        }
    }

    func isItemOpen(_ item: DetailsRowItem) -> Bool {
        let uri = (item.object as? WPShadow)?.target?.uri ?? item.object.uri
        return openObjectURIs.contains(uri)
    }
}

/// One column-sliced pane of the Details split: draws a sticky WPS-beveled
/// header and virtualized rows for its own `columns` only, and forwards
/// mouse/keyboard interaction to the shared `DetailsRowModel`. Hosted as the
/// document view of its own `NSScrollView` (horizontal scroller only); the
/// owning `DetailsListView` keeps the two panes' vertical scroll in lockstep.
@MainActor
private final class DetailsPaneView: NSView {
    var columns: [DetailsListColumn] = []
    /// The full universe this pane's "Add Column" menu draws from: the
    /// universal set for the left pane, the provider's declared set for the
    /// right (`15 §4.4`).
    var availableColumns: [DetailsListColumn] = []
    weak var model: DetailsRowModel?
    /// Called on mouseDown so the owning `DetailsListView` becomes first
    /// responder for subsequent keyboard input.
    var onActivate: (() -> Void)?
    /// A non-Icon header was clicked (not dragged): request a sort toggle;
    /// `true` means Shift was held and the criterion extends the chain.
    var onSortRequested: ((String, Bool) -> Void)?
    /// Visibility, order, or width changed (hide/add/reorder/resize): the
    /// owner persists `columns` to `FolderEA.details`.
    var onColumnsChanged: (() -> Void)?
    /// The user *explicitly* showed or hid the Tags column through this pane's
    /// header menu. Only an explicit gesture counts — the suggestion
    /// auto-reveal appends the column without going through here, so it can
    /// never write the opt-out it is governed by (`32 §6`).
    var onTagsColumnVisibilityChanged: ((Bool) -> Void)?
    /// "Find in …" was picked on a header: open/retarget the window's find bar
    /// at that column (`36 §6`).
    var onFindRequested: ((String, String) -> Void)?

    private var rubberBandOrigin: CGPoint?
    private var rubberBandRect: CGRect?
    private static let cellInset: CGFloat = 6
    private var cellInset: CGFloat { Self.cellInset }
    private let minColumnWidth: CGFloat = 40

    private enum HeaderGesture {
        case pending(index: Int)
        case resize(index: Int, startWidth: CGFloat, startX: CGFloat)
        case reorder(index: Int, grabOffset: CGFloat)
    }
    private var headerGesture: HeaderGesture?
    private var headerDragX: CGFloat = 0
    private var reorderInsertionIndex: Int?
    private var pressedHeaderIndex: Int?
    private var headerMouseDownX: CGFloat?

    // Drag source (template tear-off / shadow relocation/creation).
    private var dragCandidateItem: DetailsRowItem?
    private var dragMouseDownEvent: NSEvent?
    private var activeFilePromiseDrag = false

    // Drop destination.
    private var hoverDropURI: ObjectURI?
    private var hoverDropOperation: DropOperation?
    private var hoverExternalKey: String?
    private var hoverExternalOperation: DropOperation?

    // Inline label editing (Title column only).
    private var labelEditor: NSTextField?
    private var labelEditURI: ObjectURI?

    /// Strongly holds the row context-menu builder while a menu is up
    /// (`NSMenuItem.target` is weak; see `IconCanvasView.activeContextMenu`).
    private var activeContextMenu: ObjectContextMenu?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(
            [IconCanvasView.objectURIPasteboardType] + ExternalDropPasteboard.registeredTypes
                + WPSFilePromisePasteboard.readableTypes)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// `nonisolated` is load-bearing, not tidiness: AppKit converts a
    /// *multi-item* `beginDraggingSession`'s frames concurrently on a dispatch
    /// worker queue, and `convertRect:toView:` asks every view up the ancestor
    /// chain whether it is flipped. On a `@MainActor` class the `@objc` thunk
    /// would check the executor there and trap (SIGTRAP in
    /// `dispatch_assert_queue`), so dragging a 10-row selection crashed. The
    /// body is a constant, so answering off the main thread is safe.
    override nonisolated var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(
            self, name: NSView.boundsDidChangeNotification, object: nil)
        guard let clipView = enclosingScrollView?.contentView else { return }
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipViewBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: clipView)
    }

    @objc private func clipViewBoundsChanged(_ notification: Notification) {
        needsDisplay = true
    }

    var totalColumnsWidth: CGFloat { columns.reduce(0) { $0 + $1.width } }

    func reload() {
        updateContentSize()
        refreshToolTips()
        needsDisplay = true
    }

    private func refreshToolTips() {
        removeAllToolTips()
        guard let model else { return }
        let width = max(bounds.width, totalColumnsWidth)
        // Address cells get their own tooltip rects: a resolved chip shows only
        // a display name, so without this the concrete address the row actually
        // carries would be invisible in the list (`40 §6.2`).
        let addressColumns = columns.enumerated().filter { $0.element.kind == .addressPills }
        for index in 0..<model.itemCount {
            let rowRect = model.rowRect(at: index, width: width)
            if (model.item(at: index)?.object as? WPShadow)?.isUnverified == true {
                addToolTip(rowRect, owner: self, userData: nil)
            }
            guard let object = model.item(at: index)?.object else { continue }
            for (columnIndex, column) in addressColumns
            where model.addressPills(for: object, columnID: column.id)?.isEmpty == false {
                addToolTip(
                    CGRect(
                        x: columnX(at: columnIndex), y: rowRect.minY,
                        width: column.width, height: rowRect.height),
                    owner: self,
                    userData: nil)
            }
        }
    }

    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        guard let model, let index = model.rowIndex(atY: point.y) else { return "" }
        if let object = model.item(at: index)?.object,
           let columnIndex = columnIndex(atX: point.x),
           columns[columnIndex].kind == .addressPills,
           let pills = model.addressPills(for: object, columnID: columns[columnIndex].id),
           !pills.isEmpty
        {
            // Always the full `Name <address>` form, resolved or not — the
            // tooltip exists precisely to show what the chip omits.
            return pills.map { pill in
                pill.resolved ? "\(pill.text) <\(pill.address)>" : pill.text
            }.joined(separator: "\n")
        }
        guard let shadow = model.item(at: index)?.object as? WPShadow,
              shadow.isUnverified
        else { return "" }
        return "Not verified — \(shadow.targetProviderID ?? "provider") unreachable"
    }

    func updateContentSize() {
        guard let model else { return }
        let visible = enclosingScrollView?.contentView.bounds.size ?? bounds.size
        setFrameSize(NSSize(
            width: max(totalColumnsWidth, visible.width),
            height: max(model.contentHeight(), visible.height)))
    }

    private var headerY: CGFloat { visibleRect.minY }

    private func headerBand() -> CGRect {
        CGRect(
            x: 0, y: headerY, width: max(bounds.width, totalColumnsWidth),
            height: model?.headerHeight ?? 24)
    }

    private func columnX(at index: Int) -> CGFloat {
        columns.prefix(index).reduce(0) { $0 + $1.width }
    }

    private func columnIndex(atX x: CGFloat) -> Int? {
        var cursor: CGFloat = 0
        for (index, column) in columns.enumerated() {
            if x >= cursor && x < cursor + column.width { return index }
            cursor += column.width
        }
        return nil
    }

    /// The divider hit at `x`, as the index of the column whose right edge it
    /// is. The last column's trailing edge is resizable too.
    private func dividerIndex(atX x: CGFloat) -> Int? {
        var cursor: CGFloat = 0
        for (index, column) in columns.enumerated() {
            cursor += column.width
            if abs(x - cursor) <= 4 { return index }
        }
        return nil
    }

    /// The insertion slot for a header dragged to `x`: the nearest column
    /// boundary in this pane.
    private func reorderInsertion(forX x: CGFloat) -> Int {
        var best = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for slot in 0...columns.count {
            let distance = abs(x - columnX(at: slot))
            if distance < bestDistance {
                best = slot
                bestDistance = distance
            }
        }
        return best
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let model else { return }
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()

        if model.itemCount > 0 {
            let first = max(0, Int((dirtyRect.minY - model.headerHeight) / model.rowHeight))
            let last = min(
                model.itemCount - 1, Int((dirtyRect.maxY - model.headerHeight) / model.rowHeight))
            if first <= last {
                for index in first...last { drawRow(at: index, model: model) }
            }
        }

        if let band = rubberBandRect {
            NSColor.selectedContentBackgroundColor.withAlphaComponent(0.2).setFill()
            band.fill()
            NSColor.selectedContentBackgroundColor.setStroke()
            NSBezierPath(rect: band).stroke()
        }

        drawHeader(model: model)
    }

    private func drawRow(at index: Int, model: DetailsRowModel) {
        guard let item = model.item(at: index) else { return }
        let rect = model.rowRect(at: index, width: max(bounds.width, totalColumnsWidth))
        if item.selected {
            NSColor.selectedContentBackgroundColor.withAlphaComponent(0.25).setFill()
            rect.fill()
        }
        var x: CGFloat = 0
        for column in columns {
            let cellRect = CGRect(x: x, y: rect.minY, width: column.width, height: rect.height)
            if column.id == DetailsUniversalColumn.icon.id {
                drawIconCell(item, in: cellRect, model: model, rowIndex: index)
            } else {
                drawValueCell(item, column: column, in: cellRect, model: model)
            }
            x += column.width
        }
    }

    private func drawIconCell(
        _ item: DetailsRowItem, in rect: CGRect, model: DetailsRowModel, rowIndex: Int
    ) {
        let size = model.iconSize
        let iconRect = CGRect(
            x: rect.midX - size / 2, y: rect.minY + (rect.height - size) / 2,
            width: size, height: size)
        if let icon = item.icon {
            let fraction: CGFloat = (item.object as? WPShadow)?.isStale == true ? 0.42 : 1
            icon.draw(
                in: iconRect, from: .zero, operation: .sourceOver, fraction: fraction,
                respectFlipped: true, hints: nil)
        } else {
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(roundedRect: iconRect, xRadius: 3, yRadius: 3).fill()
            model.requestIcon(for: item) { [weak self] in
                self?.setNeedsDisplay(model.rowRect(
                    at: rowIndex, width: self?.totalColumnsWidth ?? 0))
            }
        }
        if (item.object as? WPShadow)?.isUnverified == true {
            let badge = CGRect(
                x: iconRect.maxX - 5, y: iconRect.minY,
                width: 5, height: 5)
            NSColor.systemGray.setFill()
            NSBezierPath(ovalIn: badge).fill()
        }
    }

    private func drawValueCell(
        _ item: DetailsRowItem, column: DetailsListColumn, in rect: CGRect, model: DetailsRowModel
    ) {
        if column.id == DetailsUniversalColumn.tags.id {
            drawTagPills(
                model.tagLabels(for: item.object),
                suggestions: model.tagSuggestions(for: item.object), in: rect)
            return
        }
        if column.kind == .addressPills,
           let pills = model.addressPills(for: item.object, columnID: column.id)
        {
            drawAddressPills(pills, in: rect)
            return
        }
        let value = model.value(for: item.object, columnID: column.id)
        let text = DetailsListView.displayString(for: value)
        guard !text.isEmpty else { return }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        switch column.kind {
        case .number, .byteSize: paragraph.alignment = .right
        default: paragraph.alignment = .left
        }

        let isTitle = column.id == DetailsUniversalColumn.title.id
        let color: NSColor
        if let shadow = item.object as? WPShadow {
            color = shadow.isStale ? .disabledControlTextColor
                : (isTitle ? .secondaryLabelColor : .labelColor)
        } else {
            color = .labelColor
        }
        let font = isTitle
            ? NSFont.systemFont(ofSize: 11, weight: .medium) : NSFont.systemFont(ofSize: 11)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        (text as NSString).draw(in: rect.insetBy(dx: cellInset, dy: 3.5), withAttributes: attributes)
    }

    /// Display-only tags share the compact rounded-pill treatment of address
    /// fields. A tag that carries a colour is filled with it, so the pill and
    /// that tag's icon are recognisably the same object (`31 §8`); the text
    /// colour is whichever of black/white contrasts better with that fill. A
    /// tag with no colour keeps the original neutral treatment — tag labels are
    /// shell metadata, not people-directory addresses.
    /// One laid-out pill in the Tags column. Drawing and hit-testing both go
    /// through `tagPillLayout` so a click can never land somewhere the pill
    /// isn't (the V1 `suggestedTag(at:item:)` precedent).
    struct TagColumnPill {
        let rect: CGRect
        let text: String
        let color: WPSColor?
        let isSuggestion: Bool
        /// Non-nil exactly when `isSuggestion`; carries the tag to apply.
        let suggestion: WPTagSuggestion?
    }

    static let tagPillFont = NSFont.systemFont(ofSize: 10)

    /// Real pills first, suggestions after, laid out left to right until the
    /// cell runs out; a pill that would not fit is dropped rather than clipped
    /// to an unclickable sliver.
    static func tagPillLayout(
        labels: [WPSTagLabel], suggestions: [WPTagSuggestion], in rect: CGRect
    ) -> [TagColumnPill] {
        var pills: [TagColumnPill] = []
        var x = rect.minX + Self.cellInset
        let y = rect.minY + 3
        let entries: [(text: String, color: WPSColor?, suggestion: WPTagSuggestion?)] =
            labels.map { ($0.name, $0.color, nil) }
            + suggestions.map { ("+ \($0.label.name)", $0.label.color, $0) }
        for entry in entries {
            let width = min(
                rect.maxX - x,
                ceil((entry.text as NSString).size(
                    withAttributes: [.font: tagPillFont]).width) + 14)
            guard width > 14 else { break }
            let pillRect = CGRect(x: x, y: y, width: width, height: rect.height - 6)
            pills.append(TagColumnPill(
                rect: pillRect, text: entry.text, color: entry.color,
                isSuggestion: entry.suggestion != nil, suggestion: entry.suggestion))
            x = pillRect.maxX + 4
            if x >= rect.maxX { break }
        }
        return pills
    }

    /// The suggestion pill under `point`, if any. Scoped strictly to pill
    /// frames inside the Tags column, so row selection and drag outside them
    /// are untouched (`32 §11`).
    private func suggestedTag(at point: CGPoint, item: DetailsRowItem, rowIndex: Int)
        -> WPTagSuggestion?
    {
        guard let model,
              let columnIndex = columns.firstIndex(where: {
                  $0.id == DetailsUniversalColumn.tags.id
              })
        else { return nil }
        let suggestions = model.tagSuggestions(for: item.object)
        guard !suggestions.isEmpty else { return nil }
        let rowRect = model.rowRect(at: rowIndex, width: max(bounds.width, totalColumnsWidth))
        let cellRect = CGRect(
            x: columnX(at: columnIndex), y: rowRect.minY,
            width: columns[columnIndex].width, height: rowRect.height)
        guard cellRect.contains(point) else { return nil }
        // The whole pill is clickable, not the `+` glyph — and then some. The
        // drawn pill is inset 3pt vertically inside a 22pt row and sits 4pt
        // from its neighbour, which makes a 16pt target that feels fiddly in
        // practice. Grow the hit rect to the full row height and take half the
        // inter-pill gap on each side. `first` still resolves any overlap
        // deterministically in draw order.
        return DetailsPaneView.tagPillLayout(
            labels: model.tagLabels(for: item.object), suggestions: suggestions, in: cellRect)
            .first { $0.rect.insetBy(dx: -2, dy: -3).contains(point) }?.suggestion
    }

    /// A suggested tag is the same pill, outlined instead of filled and
    /// prefixed with `+` — V1's look, reborn in the universal Tags column
    /// (`32-tag-suggestion-rules.md §6`). Suggestions draw after the real
    /// pills, so applying one visually promotes it in place.
    private func drawTagPills(
        _ labels: [WPSTagLabel], suggestions: [WPTagSuggestion], in rect: CGRect
    ) {
        let font = DetailsPaneView.tagPillFont
        for pill in DetailsPaneView.tagPillLayout(
            labels: labels, suggestions: suggestions, in: rect)
        {
            // "No colour set" is not "no colour": it is the default orange the
            // glyph itself paints (`31` decision 6). Resolving nil here rather
            // than falling back to a neutral is what keeps a pill agreeing with
            // the tag icon beside it (ADR-0106).
            let fill = WPSTagPalette.effectiveColor(pill.color)
            let textColor: NSColor
            if pill.isSuggestion {
                // No fill: an outline reads as "not yet applied" at a glance,
                // and keeping the tag's own colour on the stroke still ties it
                // to that tag's icon (`31 §8`).
                fill.nsColor.setStroke()
                let path = NSBezierPath(
                    roundedRect: pill.rect.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: pill.rect.height / 2, yRadius: pill.rect.height / 2)
                path.lineWidth = 1
                path.stroke()
                textColor = .secondaryLabelColor
            } else {
                fill.nsColor.setFill()
                textColor = fill.preferredForeground.nsColor
                NSBezierPath(
                    roundedRect: pill.rect,
                    xRadius: pill.rect.height / 2, yRadius: pill.rect.height / 2).fill()
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            (pill.text as NSString).draw(
                in: pill.rect.insetBy(dx: 7, dy: 2),
                withAttributes: [.font: font, .foregroundColor: textColor,
                                 .paragraphStyle: paragraph])
        }
    }

    // MARK: - Address pills (`40 §6`)

    /// One laid-out address chip. Kept parallel to `TagColumnPill` so the two
    /// pill kinds in this view share geometry and read as one family.
    struct AddressColumnPillFrame {
        let rect: CGRect
        let pill: AddressColumnPill
    }

    static let addressPillFont = NSFont.systemFont(ofSize: 10)

    /// Left to right until the cell runs out. Unlike tag pills, a chip that
    /// only partly fits is **truncated rather than dropped**: an address column
    /// is narrow by default and dropping would routinely hide the sender, which
    /// is the one value the column exists to show. The cell tooltip carries the
    /// full list either way.
    static func addressPillLayout(
        _ pills: [AddressColumnPill], in rect: CGRect
    ) -> [AddressColumnPillFrame] {
        var frames: [AddressColumnPillFrame] = []
        var x = rect.minX + Self.cellInset
        let y = rect.minY + 3
        for pill in pills {
            let ideal = ceil((pill.text as NSString).size(
                withAttributes: [.font: addressPillFont]).width) + 14
            let width = min(rect.maxX - x, ideal)
            guard width > 14 else { break }
            frames.append(AddressColumnPillFrame(
                rect: CGRect(x: x, y: y, width: width, height: rect.height - 6),
                pill: pill))
            x += width + 4
            if x >= rect.maxX { break }
        }
        return frames
    }

    /// Green for a known person, neutral for a stranger — the whole point of
    /// the column (`40 §6.2`). `systemGreen` and the semantic neutrals are
    /// dynamic colours, so both states stay legible in light and dark without
    /// a second palette.
    private func drawAddressPills(_ pills: [AddressColumnPill], in rect: CGRect) {
        let font = DetailsPaneView.addressPillFont
        for frame in DetailsPaneView.addressPillLayout(pills, in: rect) {
            let radius = frame.rect.height / 2
            let path = NSBezierPath(
                roundedRect: frame.rect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: radius, yRadius: radius)
            let textColor: NSColor
            if frame.pill.resolved {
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
            (frame.pill.text as NSString).draw(
                in: frame.rect.insetBy(dx: 7, dy: 2),
                withAttributes: [.font: font, .foregroundColor: textColor,
                                 .paragraphStyle: paragraph])
        }
    }

    private func drawHeader(model: DetailsRowModel) {
        let band = headerBand()
        NSColor.controlBackgroundColor.setFill()
        band.fill()

        var x: CGFloat = 0
        for (index, column) in columns.enumerated() {
            let rect = CGRect(x: x, y: band.minY, width: column.width, height: band.height)
            drawHeaderCell(column, in: rect, model: model, pressed: index == pressedHeaderIndex)
            x += column.width
        }
        if x < band.maxX {
            drawBevel(in: CGRect(x: x, y: band.minY, width: band.maxX - x, height: band.height))
        }

        if case .reorder(let index, let grabOffset) = headerGesture {
            if let insertion = reorderInsertionIndex {
                let indicatorX = columnX(at: insertion)
                NSColor.controlAccentColor.setFill()
                CGRect(x: indicatorX - 1, y: band.minY, width: 2, height: band.height).fill()
            }
            let ghostRect = CGRect(
                x: headerDragX - grabOffset, y: band.minY,
                width: columns[index].width, height: band.height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setAlpha(0.75)
            drawHeaderCell(columns[index], in: ghostRect, model: model, pressed: true)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawBevel(in rect: CGRect, pressed: Bool = false) {
        (pressed ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.18)
            : NSColor.controlBackgroundColor).setFill()
        rect.fill()
        NSColor.separatorColor.setFill()
        CGRect(x: rect.minX, y: rect.maxY - 1, width: rect.width, height: 1).fill()
        CGRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
    }

    private func drawHeaderCell(
        _ column: DetailsListColumn, in rect: CGRect, model: DetailsRowModel, pressed: Bool
    ) {
        drawBevel(in: rect, pressed: pressed)

        let sortIndicator = model.sortCriterion(for: column.id)
        let indicatorWidth: CGFloat = sortIndicator == nil ? 0 : 22
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let textRect = CGRect(
            x: rect.minX + cellInset, y: rect.minY + 5,
            width: rect.width - cellInset * 2 - indicatorWidth, height: rect.height - 8)
        (column.title as NSString).draw(in: textRect, withAttributes: attributes)

        if let sortIndicator {
            let marker = "\(sortIndicator.criterion.ascending ? "▲" : "▼")\(sortIndicator.rank)"
            (marker as NSString).draw(
                at: CGPoint(x: rect.maxX - 22, y: rect.minY + 7),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 8),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ])
        }
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        endLabelEdit(commit: true)
        onActivate?()
        guard let model else { return }
        model.resetTypeAhead()
        let point = convert(event.locationInWindow, from: nil)
        if headerBand().contains(point) {
            headerMouseDown(at: point)
            return
        }

        // Control+Shift is the Create-Shadow drag chord, not a selection
        // gesture: it must keep pressing a single row the way it always has,
        // rather than sweeping a range from the anchor into the shadow drag.
        let extending = event.modifierFlags.contains(.shift)
            && !event.modifierFlags.contains(.control)
        let toggling = event.modifierFlags.contains(.command)

        if let index = model.rowIndex(atY: point.y), let hit = model.item(at: index) {
            // A click on a `+ name` pill applies that tag and does nothing
            // else — no selection change, no drag, no double-click open
            // (`32 §6`). Everywhere else in the row behaves exactly as before.
            if !extending, !toggling,
               let suggestion = suggestedTag(at: point, item: hit, rowIndex: index)
            {
                model.containerDelegate?.applySuggestedTag(
                    recordID: suggestion.tagRecordID, to: hit.object)
                return
            }
            model.select(hit, extending: extending, toggling: toggling)
            if event.clickCount == 2 {
                model.openContext(hit.object)
                return
            }
            dragCandidateItem = hit
            dragMouseDownEvent = event
        } else {
            if !extending && !toggling { model.clearSelection() }
            rubberBandOrigin = point
        }
    }

    private func headerMouseDown(at point: CGPoint) {
        if let divider = dividerIndex(atX: point.x) {
            headerGesture = .resize(index: divider, startWidth: columns[divider].width, startX: point.x)
        } else if let index = columnIndex(atX: point.x) {
            headerGesture = .pending(index: index)
            pressedHeaderIndex = index
            headerMouseDownX = point.x
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if headerGesture != nil {
            headerMouseDragged(to: point)
            return
        }
        if let candidate = dragCandidateItem, let downEvent = dragMouseDownEvent {
            let downPoint = convert(downEvent.locationInWindow, from: nil)
            guard hypot(point.x - downPoint.x, point.y - downPoint.y) > 3 else { return }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let shadowIntent = modifiers.contains(.control) && modifiers.contains(.shift)
                && (candidate.object.capabilities.contains(.shadowable) || candidate.object is WPShadow)
            if let promise = model?.containerDelegate?.filePromise(for: candidate.object) {
                beginFilePromiseDragSession(for: candidate, promise: promise)
            } else if ObjectDragSelection.canDrag(candidate.object) {
                // Details rows are always sort-positioned, so only objects that
                // leave the container (promise/template/shadow) do anything.
                beginObjectDragSession(for: candidate, createShadow: shadowIntent)
            }
            dragCandidateItem = nil
            dragMouseDownEvent = nil
            return
        }
        guard let origin = rubberBandOrigin, let model else { return }
        let band = CGRect(
            x: min(origin.x, point.x), y: min(origin.y, point.y),
            width: abs(point.x - origin.x), height: abs(point.y - origin.y))
        rubberBandRect = band
        let extending = event.modifierFlags.contains(.shift)
        model.updateRubberBand(minY: band.minY, maxY: band.maxY, extending: extending)
        autoscroll(with: event)
        needsDisplay = true
    }

    /// Starts a drag carrying every selected row, not just the one under the
    /// pointer: one pasteboard item per object, so the destination can tag or
    /// shadow the whole selection in a single drop.
    private func beginObjectDragSession(for item: DetailsRowItem, createShadow: Bool) {
        guard let event = dragMouseDownEvent, let model,
              let pressedIndex = model.items.firstIndex(where: { $0 === item })
        else { return }
        let payload = ObjectDragSelection.payload(
            pressed: item, selection: model.items.filter(\.selected), object: \.object)
        let size = model.iconSize
        // Every image is stacked around the pressed row's position rather than
        // each row's own: a 500-row selection must not draw a drag image the
        // height of the mailbox.
        let pressedRect = model.rowRect(at: pressedIndex, width: max(bounds.width, totalColumnsWidth))
        let baseY = pressedRect.minY + (pressedRect.height - size) / 2
        let draggingItems = payload.enumerated().map { offset, dragged -> NSDraggingItem in
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(
                dragged.object.uri.rawValue, forType: IconCanvasView.objectURIPasteboardType)
            if createShadow {
                pasteboardItem.setString("1", forType: IconCanvasView.shadowIntentPasteboardType)
            }
            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
            let image = dragged.dragImage ?? dragged.icon
                ?? NSImage(size: NSSize(width: size, height: size))
            let dragImage = (image.copy() as? NSImage) ?? image
            dragImage.size = NSSize(width: size, height: size)
            let step = CGFloat(min(offset, Self.maxStackedDragImages)) * 3
            draggingItem.setDraggingFrame(
                CGRect(x: 4 + step, y: baseY + step, width: size, height: size),
                contents: dragImage)
            return draggingItem
        }
        beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    /// How far the stacked drag images fan out before they pile up in place.
    private static let maxStackedDragImages = 4

    private func beginFilePromiseDragSession(
        for item: DetailsRowItem, promise: WPSFilePromise
    ) {
        guard let event = dragMouseDownEvent, let model,
              let index = model.items.firstIndex(where: { $0 === item })
        else { return }
        let provider = WPSFilePromiseDragWriter(promise: promise).makeProvider()
        let draggingItem = NSDraggingItem(pasteboardWriter: provider)
        let size = model.iconSize
        let image = item.icon ?? NSImage(size: NSSize(width: size, height: size))
        let rowRect = model.rowRect(at: index, width: max(bounds.width, totalColumnsWidth))
        let imageFrame = CGRect(
            x: 4, y: rowRect.minY + (rowRect.height - size) / 2,
            width: size, height: size)
        draggingItem.setDraggingFrame(imageFrame, contents: image)
        activeFilePromiseDrag = true
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    private func headerMouseDragged(to point: CGPoint) {
        switch headerGesture {
        case .pending(let index):
            guard case .pending = headerGesture else { return }
            // A horizontal pull beyond the threshold turns the click into a
            // reorder; a short click (below) is a sort request instead.
            if let startX = headerMouseDownX, abs(point.x - startX) > 4 {
                let grabOffset = startX - columnX(at: index)
                headerGesture = .reorder(index: index, grabOffset: grabOffset)
                pressedHeaderIndex = nil
                headerDragX = point.x
                reorderInsertionIndex = reorderInsertion(forX: point.x)
                needsDisplay = true
            }
        case .resize(let index, let startWidth, let startX):
            columns[index].width = max(minColumnWidth, startWidth + (point.x - startX))
            updateContentSize()
            needsDisplay = true
        case .reorder:
            headerDragX = point.x
            reorderInsertionIndex = reorderInsertion(forX: point.x)
            needsDisplay = true
        case nil:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            headerGesture = nil
            reorderInsertionIndex = nil
            pressedHeaderIndex = nil
            headerMouseDownX = nil
            dragCandidateItem = nil
            dragMouseDownEvent = nil
            needsDisplay = true
        }
        switch headerGesture {
        case .pending(let index):
            // The Icon column has no kind and is never sortable.
            if columns[index].kind != nil {
                onSortRequested?(
                    columns[index].id, event.modifierFlags.contains(.shift))
            }
        case .resize:
            onColumnsChanged?()
        case .reorder(let index, _):
            if let insertion = reorderInsertionIndex {
                moveColumn(from: index, toSlot: insertion)
            }
        case nil:
            rubberBandOrigin = nil
            rubberBandRect = nil
        }
    }

    private func moveColumn(from index: Int, toSlot slot: Int) {
        let target = slot > index ? slot - 1 : slot
        guard target != index, columns.indices.contains(target) else { return }
        let column = columns.remove(at: index)
        columns.insert(column, at: target)
        onColumnsChanged?()
    }

    // MARK: - Header context menu (hide / add left / add right)

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if headerBand().contains(point) {
            return headerMenu(for: columnIndex(atX: point.x))
        }
        guard let model, let index = model.rowIndex(atY: point.y), let item = model.item(at: index)
        else { return nil }
        if !item.selected { model.select(item, extending: false, toggling: false) }
        guard let delegate = model.containerDelegate else { return nil }
        let commands = model.objectCommands[item.object.uri] ?? []
        let isBusy = model.busyCommandObjects.contains(item.object.uri)
        let contextMenu = ObjectContextMenu(
            object: item.object, selection: model.selectedObjects, commands: commands,
            canSummarize: model.summarizableObjects.contains(item.object.uri),
            isBusy: isBusy, delegate: delegate,
            beginRename: { [weak model] uri in model?.beginRename?(uri) })
        activeContextMenu = contextMenu
        let menu = contextMenu.makeMenu()
        // Right-clicking the pill itself — not the row — offers to stop
        // suggesting that one tag for this object (`32 §6`).
        if let suggestion = suggestedTag(at: point, item: item, rowIndex: index) {
            let dismiss = NSMenuItem(
                title: "Don\u{2019}t Suggest \u{201C}\(suggestion.label.name)\u{201D} for This Object",
                action: #selector(dismissSuggestion(_:)), keyEquivalent: "")
            dismiss.target = self
            dismiss.representedObject = DismissSuggestionRequest(
                tagRecordID: suggestion.tagRecordID, object: item.object)
            menu.insertItem(dismiss, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        return menu
    }

    private final class DismissSuggestionRequest: NSObject {
        let tagRecordID: String
        let object: WPObject
        init(tagRecordID: String, object: WPObject) {
            self.tagRecordID = tagRecordID
            self.object = object
        }
    }

    @objc private func dismissSuggestion(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? DismissSuggestionRequest else { return }
        model?.containerDelegate?.dismissSuggestedTag(
            recordID: request.tagRecordID, for: request.object)
    }

    /// `index` is nil when the pane's columns are all hidden (owner-permitted
    /// empty pane, `15 §4.4`): the menu still offers Add Column so the pane
    /// can be repopulated.
    private func headerMenu(for index: Int?) -> NSMenu {
        let menu = NSMenu()
        let visibleIDs = Set(columns.map(\.id))
        let hidden = availableColumns.filter { !visibleIDs.contains($0.id) }

        if let index {
            let column = columns[index]
            if column.kind != nil {
                addSortMenuItem(
                    to: menu, title: "Sort Ascending", columnID: column.id,
                    ascending: true, extending: false)
                addSortMenuItem(
                    to: menu, title: "Sort Descending", columnID: column.id,
                    ascending: false, extending: false)
                if model?.sortCriterion(for: column.id) == nil {
                    menu.addItem(.separator())
                    addSortMenuItem(
                        to: menu, title: "Then Sort Ascending", columnID: column.id,
                        ascending: true, extending: true)
                    addSortMenuItem(
                        to: menu, title: "Then Sort Descending", columnID: column.id,
                        ascending: false, extending: true)
                } else {
                    let removeItem = NSMenuItem(
                        title: "Remove from Sort", action: #selector(removeFromSort(_:)),
                        keyEquivalent: "")
                    removeItem.target = self
                    removeItem.representedObject = column.id
                    menu.addItem(removeItem)
                }
                if model?.sortCriteria.isEmpty == false {
                    let clearItem = NSMenuItem(
                        title: "Clear Sort", action: #selector(clearSort(_:)), keyEquivalent: "")
                    clearItem.target = self
                    menu.addItem(clearItem)
                }
                menu.addItem(.separator())

                // Only a column with a value can be searched, so the Icon
                // column (`kind == nil`) never offers this (`36 §6`).
                let findItem = NSMenuItem(
                    title: "Find in \u{201C}\(column.title)\u{201D}\u{2026}",
                    action: #selector(findInColumn(_:)), keyEquivalent: "")
                findItem.target = self
                findItem.tag = index
                menu.addItem(findItem)
                menu.addItem(.separator())
            }

            let hideItem = NSMenuItem(
                title: "Hide \u{201C}\(column.title)\u{201D}",
                action: #selector(hideColumn(_:)), keyEquivalent: "")
            hideItem.target = self
            hideItem.tag = index
            menu.addItem(hideItem)
            menu.addItem(.separator())

            let leftParent = NSMenuItem(title: "Add Column Left", action: nil, keyEquivalent: "")
            leftParent.submenu = addColumnSubmenu(hidden: hidden, insertSlot: index)
            leftParent.isEnabled = !hidden.isEmpty
            menu.addItem(leftParent)

            let rightParent = NSMenuItem(title: "Add Column Right", action: nil, keyEquivalent: "")
            rightParent.submenu = addColumnSubmenu(hidden: hidden, insertSlot: index + 1)
            rightParent.isEnabled = !hidden.isEmpty
            menu.addItem(rightParent)
        } else {
            let addParent = NSMenuItem(title: "Add Column", action: nil, keyEquivalent: "")
            addParent.submenu = addColumnSubmenu(hidden: hidden, insertSlot: 0)
            addParent.isEnabled = !hidden.isEmpty
            menu.addItem(addParent)
        }
        menu.autoenablesItems = false
        return menu
    }

    private func addSortMenuItem(
        to menu: NSMenu, title: String, columnID: String, ascending: Bool, extending: Bool
    ) {
        let item = NSMenuItem(title: title, action: #selector(applyMenuSort(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = SortMenuRequest(
            columnID: columnID, ascending: ascending, extending: extending)
        menu.addItem(item)
    }

    private func addColumnSubmenu(hidden: [DetailsListColumn], insertSlot: Int) -> NSMenu {
        let submenu = NSMenu()
        for column in hidden {
            let item = NSMenuItem(
                title: column.title, action: #selector(addColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = AddColumnRequest(columnID: column.id, slot: insertSlot)
            submenu.addItem(item)
        }
        return submenu
    }

    private final class AddColumnRequest: NSObject {
        let columnID: String
        let slot: Int
        init(columnID: String, slot: Int) {
            self.columnID = columnID
            self.slot = slot
        }
    }

    private final class SortMenuRequest: NSObject {
        let columnID: String
        let ascending: Bool
        let extending: Bool

        init(columnID: String, ascending: Bool, extending: Bool) {
            self.columnID = columnID
            self.ascending = ascending
            self.extending = extending
        }
    }

    @objc private func applyMenuSort(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? SortMenuRequest else { return }
        model?.setSort(
            columnID: request.columnID, ascending: request.ascending,
            extending: request.extending)
    }

    @objc private func removeFromSort(_ sender: NSMenuItem) {
        guard let columnID = sender.representedObject as? String else { return }
        model?.removeSortCriterion(columnID: columnID)
    }

    @objc private func clearSort(_ sender: NSMenuItem) {
        model?.clearSort()
    }

    @objc private func findInColumn(_ sender: NSMenuItem) {
        guard columns.indices.contains(sender.tag) else { return }
        let column = columns[sender.tag]
        onFindRequested?(column.id, column.title)
    }

    @objc private func hideColumn(_ sender: NSMenuItem) {
        let index = sender.tag
        guard columns.indices.contains(index) else { return }
        let removed = columns.remove(at: index)
        model?.removeSortCriterion(columnID: removed.id)
        if removed.id == DetailsUniversalColumn.tags.id {
            onTagsColumnVisibilityChanged?(false)
        }
        onColumnsChanged?()
        updateContentSize()
        needsDisplay = true
    }

    @objc private func addColumn(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? AddColumnRequest,
            let column = availableColumns.first(where: { $0.id == request.columnID }),
            !columns.contains(where: { $0.id == request.columnID })
        else { return }
        let slot = min(max(0, request.slot), columns.count)
        columns.insert(column, at: slot)
        if column.id == DetailsUniversalColumn.tags.id {
            onTagsColumnVisibilityChanged?(true)
        }
        onColumnsChanged?()
        updateContentSize()
        needsDisplay = true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let band = headerBand()
        var cursor: CGFloat = 0
        for column in columns {
            cursor += column.width
            let zone = CGRect(x: cursor - 4, y: band.minY, width: 8, height: band.height)
            addCursorRect(zone, cursor: .resizeLeftRight)
        }
    }

    // MARK: - Drop destination (template tear-off, shadow relocation/creation,
    // external content — container-level; item-targeted external drops onto a
    // specific row are a known gap, see `LEARNINGS.md`)

    /// Every object URI on the pasteboard, in drag order. A multi-row drag
    /// writes one pasteboard *item* per object, and `pasteboard.string(forType:)`
    /// only ever reads the first — which is why a multi-selection dropped on a
    /// tag used to tag one object.
    private func draggedURIs(from sender: any NSDraggingInfo) -> [ObjectURI] {
        ObjectDragPasteboard.uris(
            from: sender.draggingPasteboard, type: IconCanvasView.objectURIPasteboardType)
    }

    /// The row the hover proposal is computed from: the pressed row, which the
    /// drag source always writes first.
    private func draggedURI(from sender: any NSDraggingInfo) -> ObjectURI? {
        draggedURIs(from: sender).first
    }

    private func isShadowIntent(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.string(forType: IconCanvasView.shadowIntentPasteboardType) != nil
    }

    private func isLocalURI(_ uri: ObjectURI?) -> Bool {
        guard let uri, let model else { return false }
        return model.items.contains { $0.object.uri == uri }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if canReceiveFilePromises(sender) { return .copy }
        guard let uri = draggedURI(from: sender) else {
            return externalDraggingUpdated(sender)
        }
        // Rows are sort-positioned; dropping an item back onto this same list
        // has nothing to reposition.
        if isLocalURI(uri) { return [] }
        let createShadow = isShadowIntent(sender)
        hoverDropURI = uri
        hoverDropOperation = nil
        Task { [weak self] in
            guard let self, let model = self.model else { return }
            let operation = await model.containerDelegate?.dropProposal(
                for: uri, createShadow: createShadow)
            guard self.hoverDropURI == uri else { return }
            self.hoverDropOperation = operation
        }
        return []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if canReceiveFilePromises(sender) { return .copy }
        guard let uri = draggedURI(from: sender) else {
            return externalDraggingUpdated(sender)
        }
        guard !isLocalURI(uri) else { return [] }
        switch hoverDropOperation {
        case .createFromTemplate: return .copy
        case .createShadow: return .link
        case .tagObject: return .link
        case .moveShadow, .moveObject: return .move
        default: return []
        }
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        hoverDropURI = nil
        hoverDropOperation = nil
        hoverExternalKey = nil
        hoverExternalOperation = nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer {
            hoverDropURI = nil
            hoverDropOperation = nil
            hoverExternalKey = nil
            hoverExternalOperation = nil
        }
        let receivers = promisedFileReceivers(sender)
        if !receivers.isEmpty, model?.containerDelegate?.acceptsFilePromises == true {
            model?.containerDelegate?.receiveFilePromises(receivers)
            return true
        }
        guard let uri = draggedURI(from: sender) else {
            guard let model,
                  hoverExternalOperation == .acceptContent
                      || hoverExternalOperation == .createFromTemplate
            else { return false }
            let candidates = ExternalDropPasteboard.candidates(
                from: sender.draggingPasteboard, readImageData: true)
            guard !candidates.isEmpty else { return false }
            // Details view drops always target the container (`onto: nil`,
            // item-targeting is a known deferred gap, `LEARNINGS.md`); there
            // is no spatial slot to record (`at: nil`), matching
            // `performDrop(of:createShadow:at:)`'s existing convention.
            model.containerDelegate?.performDrop(ofExternal: candidates, onto: nil, at: nil)
            return true
        }
        guard !isLocalURI(uri), let model else { return false }
        let createShadow = isShadowIntent(sender)
        switch hoverDropOperation {
        case .createFromTemplate, .createShadow, .moveShadow, .moveObject, .tagObject:
            model.containerDelegate?.performDrop(
                of: draggedURIs(from: sender), createShadow: createShadow, at: nil)
            return true
        default:
            return false
        }
    }

    private func promisedFileReceivers(
        _ sender: any NSDraggingInfo
    ) -> [NSFilePromiseReceiver] {
        WPSFilePromisePasteboard.receivers(from: sender.draggingPasteboard)
    }

    private func canReceiveFilePromises(_ sender: any NSDraggingInfo) -> Bool {
        model?.containerDelegate?.acceptsFilePromises == true
            && !promisedFileReceivers(sender).isEmpty
    }

    /// External content dropped anywhere in the pane targets the container
    /// itself (`onto: nil`); a candidate is offered image-before-URL-before-
    /// text, matching `IconCanvasView`.
    private func externalDraggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let key = "external-drop://\(sender.draggingSequenceNumber)"
        if hoverExternalKey != key {
            hoverExternalKey = key
            hoverExternalOperation = nil
            let candidates = ExternalDropPasteboard.candidates(
                from: sender.draggingPasteboard, readImageData: false)
            if !candidates.isEmpty, let model {
                Task { [weak self] in
                    guard let self else { return }
                    let proposal = await model.containerDelegate?.dropProposal(
                        forExternal: candidates, onto: nil)
                    guard self.hoverExternalKey == key else { return }
                    self.hoverExternalOperation = proposal?.operation
                }
            }
        }
        switch hoverExternalOperation {
        case .acceptContent?, .createFromTemplate?: return .copy
        default: return []
        }
    }

    // MARK: - Inline label editing (Title column only)

    /// Begins inline rename of `uri`'s Title cell in this pane. Returns false
    /// when this pane doesn't currently show the Title column, so the
    /// composite `DetailsListView` can fall back to Properties (`15 §4.1`).
    @discardableResult
    func beginLabelEdit(for uri: ObjectURI) -> Bool {
        endLabelEdit(commit: false)
        guard let model,
            let rowIndex = model.items.firstIndex(where: { $0.object.uri == uri }),
            let titleIndex = columns.firstIndex(where: { $0.id == DetailsUniversalColumn.title.id })
        else { return false }
        let item = model.items[rowIndex]
        model.selectOnly(item)
        let rowRect = model.rowRect(at: rowIndex, width: max(bounds.width, totalColumnsWidth))
        let cellRect = CGRect(
            x: columnX(at: titleIndex), y: rowRect.minY,
            width: columns[titleIndex].width, height: rowRect.height)
        let editor = NSTextField(string: item.object.title)
        editor.font = NSFont.systemFont(ofSize: 11)
        editor.isBordered = true
        editor.focusRingType = .none
        editor.delegate = self
        editor.frame = cellRect.insetBy(dx: 4, dy: 2)
        addSubview(editor)
        labelEditor = editor
        labelEditURI = uri
        var visibleRect = rowRect
        visibleRect.origin.y -= model.headerHeight
        visibleRect.size.height += model.headerHeight
        scrollToVisible(visibleRect)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(editor)
        editor.currentEditor()?.selectAll(nil)
        needsDisplay = true
        return true
    }

    private func endLabelEdit(commit: Bool) {
        guard let editor = labelEditor, let uri = labelEditURI, let model else { return }
        labelEditor = nil
        labelEditURI = nil
        let newName = editor.stringValue
        editor.removeFromSuperview()
        if commit, !newName.isEmpty,
            let item = model.items.first(where: { $0.object.uri == uri }),
            newName != item.object.title
        {
            model.containerDelegate?.renameObject(item.object, to: newName)
        }
        needsDisplay = true
    }
}

extension DetailsPaneView: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        if activeFilePromiseDrag { return .copy }
        return context == .withinApplication ? [.copy, .generic, .move, .link] : []
    }

    func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        activeFilePromiseDrag = false
    }
}

extension DetailsPaneView: NSTextFieldDelegate {
    func controlTextDidEndEditing(_ notification: Notification) {
        endLabelEdit(commit: true)
    }

    func control(
        _ control: NSControl, textView: NSTextView, doCommandBy selector: Selector
    ) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            endLabelEdit(commit: false)
            return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            endLabelEdit(commit: true)
            return true
        }
        return false
    }
}

/// A draggable splitter between the two panes. Tracks drag distance in window
/// coordinates (not its own frame, which moves as the divider is dragged) so
/// the reported position is never thrown off by layout timing.
@MainActor
private final class DetailsSplitDividerView: NSView {
    /// Reports the proposed new absolute split position (points from the left
    /// edge) as the pointer moves.
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?
    var currentSplitX: CGFloat = 0

    private var dragStartWindowX: CGFloat = 0
    private var dragStartSplitX: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        dragStartWindowX = event.locationInWindow.x
        dragStartSplitX = currentSplitX
    }

    override func mouseDragged(with event: NSEvent) {
        let delta = event.locationInWindow.x - dragStartWindowX
        onDrag?(dragStartSplitX + delta)
    }

    override func mouseUp(with event: NSEvent) {
        onDragEnded?()
    }
}

/// Slice 2 of `15-details-view.md`: the OS/2 Warp-4 split-pane Details view —
/// one shared row/selection model (`DetailsRowModel`) driving two
/// column-sliced panes (universal left, provider right), each independently
/// horizontally scrollable, with one shared vertical scroll. The divider's
/// position is draggable and persists per container
/// (`FolderEA.details.splitX`, `15 §6`); column visibility/order/width,
/// interactive sort, and full object behavior parity (menus/drag/rename) are
/// later slices.
@MainActor
final class DetailsListView: NSView {
    weak var containerDelegate: (any ContainerViewDelegate)? {
        didSet { rowModel.containerDelegate = containerDelegate }
    }
    var selectionDidChange: (([WPObject]) -> Void)? {
        didSet { rowModel.onSelectionChanged = selectionDidChange }
    }
    /// Resolves an address to a known person's display name for
    /// `.addressPills` columns (`40 §6`).
    var resolveAddress: ((String) -> String?)? {
        didSet { rowModel.resolveAddress = resolveAddress }
    }

    /// Repaints address columns after the people directory changes, so adding
    /// a person greens their mail everywhere without a reload.
    func peopleDirectoryDidChange() {
        guard columnsIncludeAddressPills else { return }
        leftPane.reload()
        rightPane.reload()
    }

    private var columnsIncludeAddressPills: Bool {
        (leftPane.columns + rightPane.columns).contains { $0.kind == .addressPills }
    }

    private let rowModel = DetailsRowModel()
    private let leftPane = DetailsPaneView()
    private let rightPane = DetailsPaneView()
    private let leftScrollView = NSScrollView()
    private let rightScrollView = NSScrollView()
    private let verticalScroller = NSScroller()
    private let divider = DetailsSplitDividerView()

    private var leftWidthConstraint: NSLayoutConstraint!
    private var isSyncingVerticalScroll = false
    private var splitX: CGFloat = DetailsListColumns.naturalSplitX()
    /// Guards one-time defaulting of columns/sort (mirrors how `splitX`
    /// already only applies its default before any value is persisted).
    private var hasLoadedOnce = false
    /// The Tags column is present only because suggestions revealed it. This
    /// stays out of `persistColumns` entirely: the flag exists so a listing
    /// that stops producing suggestions can take the column away again, which
    /// a persisted column must never do.
    private var autoRevealedTagsColumn = false
    /// The provider column a relation scope revealed (`38 §8`), if any. Same
    /// contract as `autoRevealedTagsColumn`: never persisted, and taken away
    /// again when the scope that justified it ends.
    private var autoRevealedRelationColumnID: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rowModel.needsDisplayBothPanes = { [weak self] in
            self?.leftPane.needsDisplay = true
            self?.rightPane.needsDisplay = true
        }
        leftPane.model = rowModel
        rightPane.model = rowModel
        leftPane.onActivate = { [weak self] in self?.becomeFirstResponderIfPossible() }
        rightPane.onActivate = { [weak self] in self?.becomeFirstResponderIfPossible() }
        leftPane.onSortRequested = { [weak self] id, extending in
            self?.rowModel.applySort(columnID: id, extending: extending)
        }
        rightPane.onSortRequested = { [weak self] id, extending in
            self?.rowModel.applySort(columnID: id, extending: extending)
        }
        leftPane.onColumnsChanged = { [weak self] in self?.persistColumns() }
        rightPane.onColumnsChanged = { [weak self] in self?.persistColumns() }
        leftPane.onTagsColumnVisibilityChanged = { [weak self] visible in
            self?.autoRevealedTagsColumn = false
            self?.containerDelegate?.tagsColumnVisibilityChanged(visible)
        }
        leftPane.onFindRequested = { [weak self] id, title in
            self?.containerDelegate?.findRequested(columnID: id, columnTitle: title)
        }
        rightPane.onFindRequested = { [weak self] id, title in
            self?.containerDelegate?.findRequested(columnID: id, columnTitle: title)
        }
        rowModel.onSortChanged = { [weak self] criteria in
            self?.containerDelegate?.detailsSortChanged(criteria)
        }
        rowModel.revealRow = { [weak self] index in self?.revealRow(at: index) }
        // Rename edits the Title cell in the left pane when it's visible;
        // otherwise Properties is the fallback surface (`15 §4.1`).
        rowModel.beginRename = { [weak self] uri in
            guard let self else { return }
            if !self.leftPane.beginLabelEdit(for: uri) {
                if let object = self.rowModel.items.first(where: { $0.object.uri == uri })?.object {
                    self.containerDelegate?.showProperties(for: object)
                }
            }
        }
        installSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }

    private func becomeFirstResponderIfPossible() {
        window?.makeFirstResponder(self)
    }

    private func installSubviews() {
        for (scrollView, pane) in [(leftScrollView, leftPane), (rightScrollView, rightPane)] {
            scrollView.hasHorizontalScroller = true
            scrollView.hasVerticalScroller = false
            scrollView.autohidesScrollers = false
            scrollView.documentView = pane
            scrollView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(scrollView)
        }

        divider.currentSplitX = splitX
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.onDrag = { [weak self] newSplitX in self?.dragDivider(to: newSplitX) }
        divider.onDragEnded = { [weak self] in self?.persistSplitPosition() }
        addSubview(divider)

        verticalScroller.translatesAutoresizingMaskIntoConstraints = false
        verticalScroller.scrollerStyle = .legacy
        verticalScroller.target = self
        verticalScroller.action = #selector(verticalScrollerMoved(_:))
        addSubview(verticalScroller)

        let dividerWidth: CGFloat = 6
        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        leftWidthConstraint = leftScrollView.widthAnchor.constraint(equalToConstant: splitX)
        NSLayoutConstraint.activate([
            leftScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftScrollView.topAnchor.constraint(equalTo: topAnchor),
            leftScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            leftWidthConstraint,

            divider.leadingAnchor.constraint(equalTo: leftScrollView.trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: dividerWidth),

            rightScrollView.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            rightScrollView.topAnchor.constraint(equalTo: topAnchor),
            rightScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightScrollView.trailingAnchor.constraint(equalTo: verticalScroller.leadingAnchor),

            verticalScroller.topAnchor.constraint(equalTo: topAnchor),
            verticalScroller.bottomAnchor.constraint(equalTo: bottomAnchor),
            verticalScroller.trailingAnchor.constraint(equalTo: trailingAnchor),
            verticalScroller.widthAnchor.constraint(equalToConstant: scrollerWidth),
        ])

        leftScrollView.contentView.postsBoundsChangedNotifications = true
        rightScrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(leftClipBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: leftScrollView.contentView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(rightClipBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: rightScrollView.contentView)
    }

    override func layout() {
        super.layout()
        updateVerticalScrollerKnob()
    }

    // MARK: - Shared vertical scroll

    @objc private func leftClipBoundsChanged(_ notification: Notification) {
        syncVerticalScroll(from: leftScrollView)
    }

    @objc private func rightClipBoundsChanged(_ notification: Notification) {
        syncVerticalScroll(from: rightScrollView)
    }

    /// Mirrors one pane's vertical scroll position onto the other, guarded
    /// against the re-entrant notification the mirrored write itself posts.
    private func syncVerticalScroll(from source: NSScrollView) {
        guard !isSyncingVerticalScroll else { return }
        isSyncingVerticalScroll = true
        defer { isSyncingVerticalScroll = false }
        let other = source === leftScrollView ? rightScrollView : leftScrollView
        let y = source.contentView.bounds.origin.y
        if other.contentView.bounds.origin.y != y {
            var origin = other.contentView.bounds.origin
            origin.y = y
            other.contentView.scroll(to: origin)
            other.reflectScrolledClipView(other.contentView)
        }
        updateVerticalScrollerKnob()
    }

    /// Scrolls the shared vertical position by the smallest amount that makes
    /// row `index` fully visible. The header band floats over the top of the
    /// content rather than scrolling with it, so a row revealed at the top is
    /// parked one header height down — otherwise it would sit under the
    /// header. Writing the left clip view alone is enough: its
    /// bounds-changed notification mirrors the position onto the right pane
    /// and updates the shared scroller knob.
    private func revealRow(at index: Int) {
        let visible = leftScrollView.contentView.bounds
        guard visible.height > 0 else { return }
        let row = rowModel.rowRect(at: index, width: 0)
        let documentHeight = leftScrollView.documentView?.frame.height ?? visible.height
        var y = visible.origin.y
        if row.minY - rowModel.headerHeight < y {
            y = row.minY - rowModel.headerHeight
        } else if row.maxY > visible.maxY {
            y = row.maxY - visible.height
        }
        y = min(max(0, y), max(0, documentHeight - visible.height))
        guard y != visible.origin.y else { return }
        leftScrollView.contentView.scroll(to: CGPoint(x: visible.origin.x, y: y))
        leftScrollView.reflectScrolledClipView(leftScrollView.contentView)
    }

    private func updateVerticalScrollerKnob() {
        let documentHeight = leftScrollView.documentView?.frame.height ?? 0
        let visibleHeight = leftScrollView.contentView.bounds.height
        guard documentHeight > visibleHeight, documentHeight > 0 else {
            verticalScroller.knobProportion = 1
            verticalScroller.doubleValue = 0
            verticalScroller.isEnabled = false
            return
        }
        verticalScroller.isEnabled = true
        verticalScroller.knobProportion = visibleHeight / documentHeight
        let maxY = documentHeight - visibleHeight
        verticalScroller.doubleValue =
            maxY > 0 ? Double(leftScrollView.contentView.bounds.origin.y / maxY) : 0
    }

    @objc private func verticalScrollerMoved(_ sender: NSScroller) {
        let documentHeight = leftScrollView.documentView?.frame.height ?? 0
        let visibleHeight = leftScrollView.contentView.bounds.height
        let maxY = max(0, documentHeight - visibleHeight)
        var origin = leftScrollView.contentView.bounds.origin
        origin.y = CGFloat(sender.doubleValue) * maxY
        leftScrollView.contentView.scroll(to: origin)
        leftScrollView.reflectScrolledClipView(leftScrollView.contentView)
        // The bounds-changed notification this posts mirrors it to the right pane.
    }

    // MARK: - Divider

    private func dragDivider(to newSplitX: CGFloat) {
        // A small minimum keeps the divider grabbable even when the left pane
        // is emptied of columns (`15 §4.4`).
        splitX = max(24, newSplitX)
        leftWidthConstraint.constant = splitX
        divider.currentSplitX = splitX
    }

    private func persistSplitPosition() {
        containerDelegate?.detailsSplitPositionChanged(splitX)
    }

    /// Column visibility/order/width changed in either pane: persist both
    /// panes' current layout together (`15 §6`).
    private func persistColumns() {
        let left = leftPane.columns.map { DetailsViewEA.Column(id: $0.id, width: Double($0.width)) }
        // A relation scope's revealed column is **never** written to the
        // folder's saved layout (`38 §8`). Without this filter it would be:
        // this runs on any header interaction, so resizing an unrelated column
        // while a thread scope is up would pin IMAP's Folder column on for
        // good — a transient reveal quietly becoming permanent state.
        let right = rightPane.columns
            .filter { $0.id != autoRevealedRelationColumnID }
            .map { DetailsViewEA.Column(id: $0.id, width: Double($0.width)) }
        containerDelegate?.detailsColumnsChanged(left: left, right: right)
    }

    // MARK: - Public API

    /// Replaces the list contents and column/sort layout from the container's
    /// persisted `DetailsViewEA` (nil fields apply the class-wide default: the
    /// `visibleByDefault` universal columns, the provider's `visibleByDefault`
    /// columns, natural divider width, and the provider's declared `defaultSort`
    /// or Title ascending). A nil field only applies its default on the *first*
    /// load; afterward, absence means "not yet persisted" rather than "reset the
    /// in-session change" — the same rule the divider position already uses.
    ///
    /// `isLiveResultContainer` makes those two defaults container-aware (`48 §6`):
    /// a Search Folder or result group opens with Created/Updated visible and
    /// sorted Updated-descending. A persisted `DetailsViewEA` overrides it as
    /// always.
    func setObjects(
        _ objects: [WPObject],
        providerColumns: [DetailsColumnDescriptor],
        openObjectURIs: Set<ObjectURI>,
        details: DetailsViewEA?,
        revealColumnID: String? = nil,
        isLiveResultContainer: Bool = false,
        classDisplayNames: [String: String] = [:],
        providerDisplayNames: [String: String] = [:],
        tagLabels: [ObjectURI: [WPSTagLabel]] = [:],
        tagSuggestions: [ObjectURI: [WPTagSuggestion]] = [:],
        objectCommands: [ObjectURI: [ProviderObjectCommand]] = [:],
        summarizableObjects: Set<ObjectURI> = [],
        busyCommandObjects: Set<ObjectURI> = []
    ) {
        if let left = details?.left {
            leftPane.columns = DetailsListColumns.resolveLeftColumns(
                persisted: left, inLiveResultContainer: isLiveResultContainer)
        } else if !hasLoadedOnce {
            leftPane.columns = DetailsListColumns.universalColumns(
                inLiveResultContainer: isLiveResultContainer)
        }
        applyTagsAutoReveal(hasSuggestions: !tagSuggestions.isEmpty, details: details)
        if let right = details?.right {
            rightPane.columns = DetailsListColumns.resolveRightColumns(
                persisted: right, descriptors: providerColumns)
        } else if !hasLoadedOnce {
            rightPane.columns = DetailsListColumns.providerColumns(providerColumns)
        }
        applyRelationContextAutoReveal(
            columnID: revealColumnID, descriptors: providerColumns)
        leftPane.availableColumns = DetailsListColumns.availableUniversalColumns()
        rightPane.availableColumns = providerColumns.map(DetailsListColumn.provider)

        if let persistedSplitX = details?.splitX {
            splitX = CGFloat(persistedSplitX)
            leftWidthConstraint.constant = splitX
            divider.currentSplitX = splitX
        } else if !hasLoadedOnce, isLiveResultContainer, details?.left == nil {
            // A result window shows two more universal columns by default, so the
            // untouched divider has to make room for them — otherwise the whole
            // point of the defaults sits clipped behind it. Ordinary containers
            // keep the exact width they had.
            splitX = DetailsListColumns.naturalSplitX(inLiveResultContainer: true)
            leftWidthConstraint.constant = splitX
            divider.currentSplitX = splitX
        }

        let visibleSortableIDs = Set(
            (leftPane.columns + rightPane.columns).compactMap { column in
                column.kind == nil ? nil : column.id
            })
        let persistedCriteria = details?.resolvedSortCriteria
        let sourceCriteria: [DetailsViewEA.SortCriterion]
        if let persistedCriteria {
            sourceCriteria = persistedCriteria
        } else if !hasLoadedOnce {
            let defaultSort = DetailsListColumns.defaultSort(
                providerColumns: providerColumns,
                inLiveResultContainer: isLiveResultContainer)
            if visibleSortableIDs.contains(defaultSort.id) {
                sourceCriteria = [
                    .init(columnID: defaultSort.id, ascending: defaultSort.ascending)
                ]
            } else if visibleSortableIDs.contains(DetailsUniversalColumn.title.id) {
                sourceCriteria = [.init(columnID: DetailsUniversalColumn.title.id)]
            } else {
                sourceCriteria = []
            }
        } else {
            sourceCriteria = rowModel.sortCriteria
        }
        var seenSortColumnIDs = Set<String>()
        let sanitizedCriteria = sourceCriteria.filter { criterion in
            visibleSortableIDs.contains(criterion.columnID)
                && seenSortColumnIDs.insert(criterion.columnID).inserted
        }
        rowModel.configureSort(sanitizedCriteria)
        // Persist a pruned chain only when the provider's column universe is
        // actually known. During a pane container's initial view setup (e.g.
        // the IMAP Mail View) `setObjects` runs once with an empty
        // `providerColumns` before the first content load, so every persisted
        // *provider*-column sort criterion would momentarily fail to resolve.
        // Rewriting persistence there erased still-valid saved sorts (the
        // symptom: mailbox/Notion columns persisted but the sort chain did
        // not). We only rewrite when the pruning is genuine — the descriptor
        // set is loaded, or the only dropped criteria are universal columns,
        // which are always resolvable.
        let droppedProviderCriterion = sourceCriteria.contains { criterion in
            !sanitizedCriteria.contains(criterion)
                && DetailsUniversalColumn(rawValue: criterion.columnID) == nil
        }
        let columnUniverseKnown = !providerColumns.isEmpty
        if sanitizedCriteria != sourceCriteria
            && (columnUniverseKnown || !droppedProviderCriterion)
        {
            // Covers a provider withdrawing a column and legacy state that
            // sorted by a column which is now hidden.
            containerDelegate?.detailsSortChanged(sanitizedCriteria)
        }
        hasLoadedOnce = true

        rowModel.setObjects(
            objects, openObjectURIs: openObjectURIs, classDisplayNames: classDisplayNames,
            providerDisplayNames: providerDisplayNames,
            tagLabels: tagLabels, tagSuggestions: tagSuggestions,
            objectCommands: objectCommands, summarizableObjects: summarizableObjects,
            busyCommandObjects: busyCommandObjects)
        leftPane.reload()
        rightPane.reload()
        updateVerticalScrollerKnob()
    }

    /// Shows a relation's context column while a scope is active
    /// (`38 §8`) — IMAP's **Folder**, so a Sent reply interleaved into an INBOX
    /// listing says where it came from.
    ///
    /// Deliberately built on the `applyTagsAutoReveal` shape below, including
    /// its central rule: **never** call `persistColumns`. A column shown because
    /// of a transient scope must not become part of the folder's saved layout,
    /// and it goes away with the scope that justified it. A column the owner had
    /// already made visible is left alone — it was not auto-revealed, so it must
    /// not be auto-hidden.
    private func applyRelationContextAutoReveal(
        columnID: String?, descriptors: [DetailsColumnDescriptor]
    ) {
        if let columnID, let descriptor = descriptors.first(where: { $0.id == columnID }) {
            guard !rightPane.columns.contains(where: { $0.id == columnID }) else { return }
            rightPane.columns.append(DetailsListColumn.provider(descriptor))
            autoRevealedRelationColumnID = columnID
        } else if let revealed = autoRevealedRelationColumnID {
            rightPane.columns.removeAll { $0.id == revealed }
            autoRevealedRelationColumnID = nil
        }
    }

    /// Shows the Tags column **for this window session only** when the current
    /// listing produced suggestions, unless the user opted this container out
    /// by explicitly hiding it (`32 §6`). Deliberately does not call
    /// `persistColumns`: a suggestion once seen must never pin the column on.
    private func applyTagsAutoReveal(hasSuggestions: Bool, details: DetailsViewEA?) {
        let tagsColumnID = DetailsUniversalColumn.tags.id
        let index = leftPane.columns.firstIndex { $0.id == tagsColumnID }
        if hasSuggestions {
            guard index == nil, details?.suppressTagsAutoReveal != true else { return }
            leftPane.columns.append(
                DetailsListColumn.universal(.tags))
            autoRevealedTagsColumn = true
        } else {
            // The column comes and goes with the suggestions that justified it.
            if autoRevealedTagsColumn, let index { leftPane.columns.remove(at: index) }
            autoRevealedTagsColumn = false
        }
    }

    /// The columns currently visible in both panes, in display order, minus the
    /// value-less Icon column: the find bar's field universe (`36 §5`). Defined
    /// even while the window is showing Icon view or a provider pane, because
    /// `setObjects` runs for this view on every reload regardless of what is
    /// on screen — which is what lets a column criterion survive a view switch.
    var findableColumns: [DetailsListColumn] {
        (leftPane.columns + rightPane.columns).filter { $0.kind != nil }
    }

    var selectedObjects: [WPObject] { rowModel.selectedObjects }

    /// Restores a selection by URI (used when switching container views).
    func selectURIs(_ uris: Set<ObjectURI>) {
        rowModel.selectURIs(uris)
        leftPane.needsDisplay = true
        rightPane.needsDisplay = true
    }

    /// Begins inline rename of `uri` (e.g. after a template tear-off), mirroring
    /// `IconCanvasView.beginLabelEdit(for:)`. Falls back to Properties when the
    /// Title column isn't currently visible in the left pane (`15 §4.1`).
    func beginLabelEdit(for uri: ObjectURI) {
        rowModel.beginRename?(uri)
    }

    /// Applies one window open/close transition without reloading the list.
    func refreshOpenState(for uri: ObjectURI, isOpen: Bool) {
        rowModel.refreshOpenState(for: uri, isOpen: isOpen) { [weak self] index in
            guard let self else { return }
            self.leftPane.setNeedsDisplay(
                self.rowModel.rowRect(at: index, width: self.leftPane.totalColumnsWidth))
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: // Return, keypad Enter
            rowModel.resetTypeAhead()
            rowModel.openSelected()
        case 125: // Down arrow
            rowModel.resetTypeAhead()
            rowModel.moveSelection(by: 1, extending: event.modifierFlags.contains(.shift))
        case 126: // Up arrow
            rowModel.resetTypeAhead()
            rowModel.moveSelection(by: -1, extending: event.modifierFlags.contains(.shift))
        case 53: // Escape
            // Type-ahead first (it is the most local thing Escape can cancel),
            // then the window's relation scope (`38 §7`); anything else still
            // travels up the responder chain.
            if !rowModel.resetTypeAheadIfEscapable(),
                containerDelegate?.escapePressed() != true
            {
                super.keyDown(with: event)
            }
        case 51, 117: // Delete, Forward Delete
            if !rowModel.performDeleteKeyCommand(for: event) { super.keyDown(with: event) }
        default:
            if !rowModel.handleTypeAhead(event) { super.keyDown(with: event) }
        }
    }

    /// The Edit menu's ⌘A reaches whichever view is first responder; in a
    /// Details list that means every row, ready to be dragged onto a tag.
    override func selectAll(_ sender: Any?) {
        rowModel.resetTypeAhead()
        rowModel.selectAll()
    }

    // MARK: - Value formatting

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    static func displayString(for value: DetailsValue) -> String {
        switch value {
        case .text(let text): return text
        case .number(_, let display): return display
        case .byteSize(let bytes): return byteFormatter.string(fromByteCount: bytes)
        case .date(let date): return dateFormatter.string(from: date)
        case .none: return ""
        }
    }
}

extension DetailsListView: ContainerContentView {}
