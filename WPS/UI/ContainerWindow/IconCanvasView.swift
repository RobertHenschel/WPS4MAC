import AppKit
import WPSKit

@MainActor
private final class CanvasItem {
    let object: WPObject
    var frame: CGRect = .zero
    var icon: NSImage?
    var iconRequested = false
    var iconLoadedForOpenState = false
    var dragImage: NSImage?
    var selected = false
    var externalDropTarget = false

    init(_ object: WPObject) { self.object = object }
}

/// Spatial icon surface. A plain drag repositions icons within the folder; a
/// drag that leaves the window tears off a template product, relocates a shadow,
/// or (with Ctrl+Shift on a shadowable object) creates a shadow. General
/// move/copy-by-drag of ordinary objects between folders is not yet wired
/// (see `Outstanding-Tasks.md`).
@MainActor
final class IconCanvasView: NSView {
    static let objectURIPasteboardType = WPSPasteboardType.objectURI
    static let shadowIntentPasteboardType = NSPasteboard.PasteboardType(
        "org.wps.shadow-link-intent")

    weak var containerDelegate: (any ContainerViewDelegate)?

    private var items: [CanvasItem] = []
    private var objectCommands: [ObjectURI: [ProviderObjectCommand]] = [:]
    private var summarizableObjects: Set<ObjectURI> = []
    private var busyCommandObjects: Set<ObjectURI> = []
    private var openObjectURIs: Set<ObjectURI> = []
    private(set) var iconSize: CGFloat = 48
    private let margin = IconGridLayout.margin
    private var dragAnchor: CGPoint?
    private var dragItem: CanvasItem?
    private var dragFrames: [ObjectIdentifier: CGRect] = [:]
    private var dragged = false
    private var mouseDownEvent: NSEvent?
    private var activeFilePromiseDrag = false

    private var hoverDropURI: ObjectURI?
    private var hoverDropOperation: DropOperation?

    private var labelEditor: NSTextField?
    private var labelEditItem: CanvasItem?

    private var typeAhead = TypeAheadMatcher()

    /// True while a find filter is reducing this window: the canvas is showing
    /// a temporary reflow rather than the container's saved positions, so
    /// repositioning *within* it is suppressed and no position is ever written
    /// (`36 §4`). Dragging an icon out of the window stays unaffected.
    var isTemporaryLayout = false

    /// Strongly holds the context-menu builder while a menu is up: its items
    /// target it, and `NSMenuItem.target` is weak, so without this the builder
    /// deallocates the instant `menu(for:)` returns and every item validates
    /// as disabled.
    private var activeContextMenu: ObjectContextMenu?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(
            [Self.objectURIPasteboardType] + ExternalDropPasteboard.registeredTypes
                + WPSFilePromisePasteboard.readableTypes)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// `nonisolated` for the same reason as `DetailsPaneView.isFlipped`: AppKit
    /// converts a multi-item drag's frames off the main thread, so a
    /// main-actor-isolated getter traps there.
    override nonisolated var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = item(at: point) else { return super.menu(for: event) }

        // Right-clicking *inside* an existing selection keeps it, so a
        // selection-wide item (the Tag submenu) acts on what the owner
        // selected; clicking outside it still collapses to the clicked icon.
        // This is `DetailsListView.menu(for:)`'s rule, adopted here so the two
        // views' right-click behavior stays identical (`27 §16`).
        if !hit.selected {
            for item in items { item.selected = item === hit }
            needsDisplay = true
        }

        guard let containerDelegate else { return nil }
        let commands = objectCommands[hit.object.uri] ?? []
        let isBusy = busyCommandObjects.contains(hit.object.uri)
        let contextMenu = ObjectContextMenu(
            object: hit.object, selection: selectedObjects, commands: commands,
            canSummarize: summarizableObjects.contains(hit.object.uri), isBusy: isBusy,
            delegate: containerDelegate,
            beginRename: { [weak self] uri in self?.beginLabelEdit(for: uri) })
        activeContextMenu = contextMenu
        return contextMenu.makeMenu()
    }

    var selectedObjects: [WPObject] {
        items.filter(\.selected).map(\.object)
    }

    private var cellSize: CGSize {
        gridLayout.cellSize
    }

    private var gridLayout: IconGridLayout { IconGridLayout(iconSize: iconSize) }

    func setObjects(
        _ objects: [WPObject],
        iconSize: CGFloat,
        manualPositions: [ObjectURI: CGPoint],
        openObjectURIs: Set<ObjectURI>,
        objectCommands: [ObjectURI: [ProviderObjectCommand]] = [:],
        summarizableObjects: Set<ObjectURI> = [],
        busyCommandObjects: Set<ObjectURI> = []
    ) {
        let selectedURIs = Set(items.filter(\.selected).map { $0.object.uri })
        let editingURI = labelEditItem?.object.uri
        self.iconSize = iconSize
        self.openObjectURIs = openObjectURIs
        self.objectCommands = objectCommands
        self.summarizableObjects = summarizableObjects
        self.busyCommandObjects = busyCommandObjects
        items = objects.map(CanvasItem.init)

        let layout = gridLayout
        let columns = layout.visibleColumns(for: visibleWidth)
        let origins = layout.flow(
            objects.map(\.uri), manualPositions: manualPositions, columns: columns)
        for item in items {
            let origin = origins[item.object.uri] ?? layout.origin(
                for: GridSlot(column: 0, row: 0))
            item.frame = CGRect(origin: origin, size: cellSize)
            item.selected = selectedURIs.contains(item.object.uri)
        }
        if let editingURI, let replacement = items.first(where: { $0.object.uri == editingURI }) {
            labelEditItem = replacement
            positionLabelEditor()
        } else if labelEditor != nil {
            endLabelEdit(commit: false)
        }
        prefetchDragImages()
        updateContentSize()
        refreshToolTips()
        needsDisplay = true
    }

    private func refreshToolTips() {
        removeAllToolTips()
        for item in items
        where (item.object as? WPShadow)?.isUnverified == true {
            addToolTip(item.frame, owner: self, userData: nil)
        }
    }

    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        guard let shadow = item(at: point)?.object as? WPShadow,
              shadow.isUnverified
        else { return "" }
        return "Not verified — \(shadow.targetProviderID ?? "provider") unreachable"
    }

    func updateIconSize(_ size: CGFloat, manualPositions: [ObjectURI: CGPoint]) {
        setObjects(
            items.map(\.object),
            iconSize: size,
            manualPositions: manualPositions,
            openObjectURIs: openObjectURIs,
            objectCommands: objectCommands,
            summarizableObjects: summarizableObjects,
            busyCommandObjects: busyCommandObjects)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        for item in items where item.frame.intersects(dirtyRect) {
            draw(item)
        }
    }

    private func draw(_ item: CanvasItem) {
        if item.selected || item.externalDropTarget {
            let highlight = NSBezierPath(
                roundedRect: item.frame.insetBy(dx: 4, dy: 2), xRadius: 6, yRadius: 6)
            NSColor.selectedContentBackgroundColor.withAlphaComponent(0.25).setFill()
            highlight.fill()
        }

        let iconRect = CGRect(
            x: item.frame.midX - iconSize / 2,
            y: item.frame.minY + 5,
            width: iconSize,
            height: iconSize)
        if isItemOpen(item) {
            drawOpenStateHatching(in: iconRect)
        }
        if let icon = item.icon {
            let fraction: CGFloat = (item.object as? WPShadow)?.isStale == true ? 0.42 : 1
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: fraction,
                      respectFlipped: true, hints: nil)
        } else {
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(roundedRect: iconRect, xRadius: 5, yRadius: 5).fill()
            requestIcon(for: item)
        }
        if (item.object as? WPShadow)?.isUnverified == true {
            let badge = CGRect(
                x: iconRect.maxX - 7, y: iconRect.minY + 1,
                width: 6, height: 6)
            NSColor.systemGray.setFill()
            NSBezierPath(ovalIn: badge).fill()
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let labelColor: NSColor
        if let shadow = item.object as? WPShadow {
            labelColor = shadow.isStale ? .disabledControlTextColor : .secondaryLabelColor
        } else {
            labelColor = .labelColor
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: labelColor,
            .paragraphStyle: paragraph,
        ]
        guard labelEditItem !== item else { return }
        let labelRect = CGRect(
            x: item.frame.minX + 2,
            y: iconRect.maxY + 3,
            width: item.frame.width - 4,
            height: 20)
        (item.object.title as NSString).draw(in: labelRect, withAttributes: attributes)
    }

    private func requestIcon(for item: CanvasItem) {
        guard !item.iconRequested else { return }
        item.iconRequested = true
        let object = item.object
        let requestedSize = iconSize
        let isOpen = isItemOpen(item)
        item.iconLoadedForOpenState = isOpen
        Task { [weak self, weak item] in
            guard let self else { return }
            let icon = await self.containerDelegate?.icon(
                for: object, size: requestedSize, isOpen: isOpen)
            guard let item, self.items.contains(where: { $0 === item }) else { return }
            guard item.iconLoadedForOpenState == isOpen else { return }
            item.icon = icon
            self.needsDisplay = true
        }
    }

    private func isItemOpen(_ item: CanvasItem) -> Bool {
        let uri = (item.object as? WPShadow)?.target?.uri ?? item.object.uri
        return openObjectURIs.contains(uri)
    }

    /// OS/2-style open-object emphasis: a clipped diagonal hatch behind the
    /// provider-supplied open-state icon, ported from V1's canvas renderer.
    private func drawOpenStateHatching(in rect: CGRect) {
        let hatchRect = rect.insetBy(dx: -3, dy: -3).integral
        let clip = NSBezierPath(roundedRect: hatchRect, xRadius: 3, yRadius: 3)
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()

        NSColor.controlAccentColor.withAlphaComponent(0.09).setFill()
        hatchRect.fill()

        let stripePath = NSBezierPath()
        stripePath.lineWidth = 1
        let spacing: CGFloat = 6
        var x = hatchRect.minX
        while x <= hatchRect.maxX + hatchRect.height {
            stripePath.move(to: CGPoint(x: x, y: hatchRect.minY))
            stripePath.line(to: CGPoint(x: x - hatchRect.height, y: hatchRect.maxY))
            x += spacing
        }
        NSColor.tertiaryLabelColor.withAlphaComponent(0.45).setStroke()
        stripePath.stroke()

        NSGraphicsContext.restoreGraphicsState()
    }

    /// Applies one window transition without repopulating the canvas. The next
    /// draw lazily requests the icon variant for the new open state.
    func refreshOpenState(for uri: ObjectURI, isOpen: Bool) {
        if isOpen {
            openObjectURIs.insert(uri)
        } else {
            openObjectURIs.remove(uri)
        }
        for item in items where item.object.uri == uri
            || (item.object as? WPShadow)?.target?.uri == uri
        {
            let previousState = item.iconLoadedForOpenState
            item.iconLoadedForOpenState = isOpen
            guard previousState != isOpen else {
                setNeedsDisplay(item.frame)
                continue
            }
            item.icon = nil
            item.iconRequested = false
            setNeedsDisplay(item.frame.insetBy(dx: -3, dy: -3))
        }
    }

    // MARK: - Type-ahead

    /// Typing the first letters of a title selects that icon and scrolls it
    /// into view, matching the Details view. Nothing else is claimed from the
    /// responder chain: the canvas is spatial, so arrow navigation stays out.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Escape
            if !typeAhead.resetIfActive() { super.keyDown(with: event) }
            return
        }
        if performDeleteKeyCommand(for: event) { return }
        guard let input = TypeAheadMatcher.input(from: event) else {
            super.keyDown(with: event)
            return
        }
        guard let index = typeAhead.match(
            input: input, at: event.timestamp, titles: items.map(\.object.title))
        else { return }
        let match = items[index]
        for item in items { item.selected = item === match }
        needsDisplay = true
        scrollToVisible(match.frame.insetBy(dx: -margin, dy: -margin))
    }

    /// The Details view's Delete-key behavior, unchanged, on the canvas —
    /// object behavior must not fork between the two views (`15 §5`).
    private func performDeleteKeyCommand(for event: NSEvent) -> Bool {
        guard DeleteKeyBinding.isDeleteKey(
            keyCode: event.keyCode, modifiers: event.modifierFlags),
            let containerDelegate
        else { return false }
        let selection = selectedObjects
        guard let command = DeleteKeyBinding.command(
            for: selection, commands: objectCommands, busy: busyCommandObjects)
        else { return false }
        typeAhead.reset()
        for object in selection { containerDelegate.performCommand(command, on: object) }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        endLabelEdit(commit: true)
        typeAhead.reset()
        window?.makeFirstResponder(self)
        mouseDownEvent = event
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = item(at: point) else {
            for item in items { item.selected = false }
            dragAnchor = nil
            dragItem = nil
            needsDisplay = true
            return
        }

        if event.clickCount == 2 {
            containerDelegate?.openObject(hit.object)
            return
        }
        if !hit.selected {
            for item in items { item.selected = false }
            hit.selected = true
        }
        dragAnchor = point
        dragItem = hit
        dragFrames = Dictionary(uniqueKeysWithValues: items.filter(\.selected).map {
            (ObjectIdentifier($0), $0.frame)
        })
        dragged = false
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = dragAnchor else { return }
        let point = convert(event.locationInWindow, from: nil)
        let delta = CGPoint(x: point.x - anchor.x, y: point.y - anchor.y)
        guard dragged || hypot(delta.x, delta.y) > 3 else { return }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shadowIntent = modifiers.contains(.control) && modifiers.contains(.shift)
            && (dragItem?.object.capabilities.contains(.shadowable) == true
                || dragItem?.object is WPShadow)
        if let dragItem,
           let promise = containerDelegate?.filePromise(for: dragItem.object)
        {
            beginFilePromiseDragSession(for: dragItem, promise: promise)
            self.dragItem = nil
            dragAnchor = nil
            dragFrames = [:]
            dragged = false
            return
        }
        if let dragItem, ObjectDragSelection.canDrag(dragItem.object) {
            beginObjectDragSession(for: dragItem, createShadow: shadowIntent)
            self.dragItem = nil
            dragAnchor = nil
            dragFrames = [:]
            dragged = false
            return
        }
        // While a find filter is reducing the window the layout is a temporary
        // reflow, not the saved one, so an in-canvas move must not happen at
        // all — a temporary position can never be mistaken for an intentional
        // one (`36 §4`). Dragging *out* of the window is unaffected: both
        // exit paths above have already returned.
        guard !isTemporaryLayout else { return }
        dragged = true
        for item in items where item.selected {
            guard let original = dragFrames[ObjectIdentifier(item)] else { continue }
            item.frame.origin = CGPoint(
                x: max(0, original.origin.x + delta.x),
                y: max(0, original.origin.y + delta.y))
        }
        updateContentSize()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragAnchor = nil
            dragItem = nil
            dragFrames = [:]
            dragged = false
            mouseDownEvent = nil
        }
        guard dragged else { return }
        let movedItems = items.filter(\.selected)
        snapMovedItems(movedItems, anchor: dragItem)
        updateContentSize()
        needsDisplay = true
        let positions = movedItems.map { ($0.object, $0.frame.origin) }
        containerDelegate?.positionsDidChange(positions)
    }

    // MARK: - Template drag source

    private func prefetchDragImages() {
        for item in items where item.object.capabilities.contains(.template)
            || item.object.capabilities.contains(.shadowable)
            || item.object is WPShadow
        {
            let size = iconSize
            Task { [weak self, weak item] in
                guard let self, let item else { return }
                let image = await self.containerDelegate?.dragImage(
                    for: item.object, size: size)
                guard self.items.contains(where: { $0 === item }) else { return }
                item.dragImage = image
            }
        }
    }

    /// Carries the whole (rubber-band) selection out of the canvas, one
    /// pasteboard item per object, so dropping it on a tag tags all of them.
    /// Unlike the Details view each icon keeps its own canvas position, which
    /// is already a compact arrangement.
    private func beginObjectDragSession(for item: CanvasItem, createShadow: Bool) {
        guard let event = mouseDownEvent else { return }
        let payload = ObjectDragSelection.payload(
            pressed: item, selection: items.filter(\.selected), object: \.object)
        let draggingItems = payload.map { dragged -> NSDraggingItem in
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(
                dragged.object.uri.rawValue, forType: Self.objectURIPasteboardType)
            if createShadow {
                pasteboardItem.setString("1", forType: Self.shadowIntentPasteboardType)
            }
            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)

            let image = dragged.dragImage ?? dragged.icon ?? NSImage(
                size: NSSize(width: iconSize, height: iconSize))
            let dragImage = (image.copy() as? NSImage) ?? image
            dragImage.size = NSSize(width: iconSize, height: iconSize)
            let imageFrame = CGRect(
                x: dragged.frame.midX - iconSize / 2,
                y: dragged.frame.minY + 5,
                width: iconSize,
                height: iconSize)
            draggingItem.setDraggingFrame(imageFrame, contents: dragImage)
            return draggingItem
        }
        beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    private func beginFilePromiseDragSession(
        for item: CanvasItem, promise: WPSFilePromise
    ) {
        guard let event = mouseDownEvent else { return }
        let provider = WPSFilePromiseDragWriter(promise: promise).makeProvider()
        let draggingItem = NSDraggingItem(pasteboardWriter: provider)
        let image = item.icon ?? NSImage(size: NSSize(width: iconSize, height: iconSize))
        let imageFrame = CGRect(
            x: item.frame.midX - iconSize / 2,
            y: item.frame.minY + 5,
            width: iconSize,
            height: iconSize)
        draggingItem.setDraggingFrame(imageFrame, contents: image)
        activeFilePromiseDrag = true
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    // MARK: - Template drop destination

    /// Every object URI on the pasteboard, in drag order (see
    /// `ObjectDragPasteboard`); the first is the row/icon the pointer pressed,
    /// which is what the hover proposal describes.
    private func draggedURIs(from sender: any NSDraggingInfo) -> [ObjectURI] {
        ObjectDragPasteboard.uris(
            from: sender.draggingPasteboard, type: Self.objectURIPasteboardType)
    }

    private func draggedURI(from sender: any NSDraggingInfo) -> ObjectURI? {
        draggedURIs(from: sender).first
    }

    private func localItem(for uri: ObjectURI?) -> CanvasItem? {
        guard let uri else { return nil }
        return items.first { $0.object.uri == uri }
    }

    private func isShadowIntent(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.string(forType: Self.shadowIntentPasteboardType) != nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if canReceiveFilePromises(sender) { return .copy }
        guard let uri = draggedURI(from: sender) else {
            updateExternalDrop(sender)
            return []
        }
        let createShadow = isShadowIntent(sender)
        if localItem(for: uri) != nil, !createShadow { return .generic }
        hoverDropURI = uri
        hoverDropOperation = nil
        Task { [weak self] in
            guard let self else { return }
            let operation = await self.containerDelegate?.dropProposal(
                for: uri, createShadow: createShadow)
            guard self.hoverDropURI == uri else { return }
            self.hoverDropOperation = operation
        }
        return []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if canReceiveFilePromises(sender) { return .copy }
        let uri = draggedURI(from: sender)
        if uri == nil {
            updateExternalDrop(sender)
            switch hoverDropOperation {
            case .acceptContent?, .createFromTemplate?: return .copy
            default: return []
            }
        }
        let createShadow = isShadowIntent(sender)
        if localItem(for: uri) != nil, !createShadow { return .generic }
        if case .createFromTemplate? = hoverDropOperation { return .copy }
        if case .createShadow? = hoverDropOperation { return .link }
        if case .tagObject? = hoverDropOperation { return .link }
        if case .moveShadow? = hoverDropOperation { return .move }
        if case .moveObject? = hoverDropOperation { return .move }
        return []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        clearExternalDropHighlight()
        hoverDropURI = nil
        hoverDropOperation = nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer {
            hoverDropURI = nil
            hoverDropOperation = nil
        }
        let receivers = promisedFileReceivers(sender)
        if !receivers.isEmpty, containerDelegate?.acceptsFilePromises == true {
            containerDelegate?.receiveFilePromises(receivers)
            clearExternalDropHighlight()
            return true
        }
        guard draggedURI(from: sender) != nil else {
            let location = convert(sender.draggingLocation, from: nil)
            let hitTarget = item(at: location)?.object.uri
            let candidates = ExternalDropPasteboard.candidates(
                from: sender.draggingPasteboard, readImageData: true)
            guard !candidates.isEmpty else {
                clearExternalDropHighlight()
                return false
            }
            defer { clearExternalDropHighlight() }
            switch hoverDropOperation {
            case .acceptContent?:
                // Item-targeted: mutates the hovered object in place, no new
                // object, no spatial placement.
                containerDelegate?.performDrop(ofExternal: candidates, onto: hitTarget, at: nil)
                return true
            case .createFromTemplate?:
                // Container-level: creates a new object at the drop point,
                // regardless of which (declining) item happened to be under
                // the cursor (`17-url.md §12`).
                let proposed = CGPoint(
                    x: max(0, location.x - cellSize.width / 2),
                    y: max(0, location.y - cellSize.height / 2))
                containerDelegate?.performDrop(ofExternal: candidates, onto: nil, at: proposed)
                return true
            default:
                return false
            }
        }
        let location = convert(sender.draggingLocation, from: nil)
        let proposed = CGPoint(
            x: max(0, location.x - cellSize.width / 2),
            y: max(0, location.y - cellSize.height / 2))

        let createShadow = isShadowIntent(sender)
        let draggedItems = draggedURIs(from: sender).compactMap { localItem(for: $0) }
        if let pressed = draggedItems.first, !createShadow {
            // Same rule as the in-canvas move (`36 §4`): a filtered canvas
            // shows a temporary reflow, so relocating within it is refused
            // rather than persisted.
            guard !isTemporaryLayout else { return false }
            // The rest of the dragged selection keeps its relative offset from
            // the icon actually under the pointer, then snaps like it does.
            let delta = CGPoint(
                x: proposed.x - pressed.frame.origin.x, y: proposed.y - pressed.frame.origin.y)
            for item in draggedItems {
                let target = CGPoint(
                    x: max(0, item.frame.origin.x + delta.x),
                    y: max(0, item.frame.origin.y + delta.y))
                item.frame.origin = availableGridOrigin(near: target, excluding: item.object.uri)
            }
            updateContentSize()
            needsDisplay = true
            containerDelegate?.positionsDidChange(
                draggedItems.map { ($0.object, $0.frame.origin) })
            return true
        }
        switch hoverDropOperation {
        case .createFromTemplate?, .createShadow?, .moveShadow?, .moveObject?, .tagObject?:
            containerDelegate?.performDrop(
                of: draggedURIs(from: sender), createShadow: createShadow, at: proposed)
        default:
            return false
        }
        return true
    }

    private func promisedFileReceivers(
        _ sender: any NSDraggingInfo
    ) -> [NSFilePromiseReceiver] {
        WPSFilePromisePasteboard.receivers(from: sender.draggingPasteboard)
    }

    private func canReceiveFilePromises(_ sender: any NSDraggingInfo) -> Bool {
        containerDelegate?.acceptsFilePromises == true
            && !promisedFileReceivers(sender).isEmpty
    }

    private func updateExternalDrop(_ sender: any NSDraggingInfo) {
        let sequence = sender.draggingSequenceNumber
        let location = convert(sender.draggingLocation, from: nil)
        let targetItem = item(at: location)
        let targetURI = targetItem?.object.uri
        let cacheKey = ObjectURI("external-drop://\(sequence)/\(targetURI?.rawValue ?? "container")")
        guard hoverDropURI != cacheKey else { return }
        hoverDropURI = cacheKey
        hoverDropOperation = nil
        clearExternalDropHighlight()
        let candidates = ExternalDropPasteboard.candidates(
            from: sender.draggingPasteboard, readImageData: false)
        guard !candidates.isEmpty else { return }
        Task { [weak self, weak targetItem] in
            guard let self else { return }
            let proposal = await self.containerDelegate?.dropProposal(
                forExternal: candidates, onto: targetURI)
            guard self.hoverDropURI == cacheKey else { return }
            self.hoverDropOperation = proposal?.operation
            if case .acceptContent? = proposal?.operation, let targetItem {
                targetItem.externalDropTarget = true
                self.setNeedsDisplay(targetItem.frame)
            }
        }
    }

    private func clearExternalDropHighlight() {
        for item in items where item.externalDropTarget {
            item.externalDropTarget = false
            setNeedsDisplay(item.frame)
        }
    }

    /// Chooses a nearby open spatial cell for a created product or local move.
    ///
    /// `alsoOccupying` reserves points that no canvas item holds *yet* — the
    /// earlier members of a multi-object drop, which are placed before the
    /// canvas reloads. Without it every object of the drop would snap to the
    /// same free slot.
    func availableGridOrigin(
        near proposed: CGPoint, excluding excludedURI: ObjectURI? = nil,
        alsoOccupying reserved: [CGPoint] = []
    ) -> CGPoint {
        let layout = gridLayout
        let occupied = liveOccupiedSlots(excluding: excludedURI, alsoOccupying: reserved)
        return layout.origin(for: layout.nearestAvailableSlot(
            to: layout.slot(for: proposed), occupied: occupied))
    }

    func firstAvailableGridOrigin(
        excluding excludedURI: ObjectURI? = nil, alsoOccupying reserved: [CGPoint] = []
    ) -> CGPoint {
        let layout = gridLayout
        let slot = layout.firstAvailableSlot(
            columns: layout.visibleColumns(for: visibleWidth),
            occupied: liveOccupiedSlots(excluding: excludedURI, alsoOccupying: reserved))
        return layout.origin(for: slot)
    }

    private func liveOccupiedSlots(
        excluding excludedURI: ObjectURI?, alsoOccupying reserved: [CGPoint] = []
    ) -> Set<GridSlot> {
        let layout = gridLayout
        return Set(items.compactMap { item in
            item.object.uri == excludedURI ? nil : layout.slot(for: item.frame.origin)
        }).union(reserved.map(layout.slot(for:)))
    }

    private func snapMovedItems(_ movedItems: [CanvasItem], anchor: CanvasItem?) {
        guard !movedItems.isEmpty, let anchor else { return }
        let layout = gridLayout
        let movedIDs = Set(movedItems.map(ObjectIdentifier.init))
        var occupied = Set(items.compactMap { item -> GridSlot? in
            movedIDs.contains(ObjectIdentifier(item)) ? nil : layout.slot(for: item.frame.origin)
        })
        let proposedAnchor = layout.slot(for: anchor.frame.origin)
        var offsets = movedItems.map { item in
            let slot = layout.slot(for: item.frame.origin)
            return GridOffset(
                column: slot.column - proposedAnchor.column,
                row: slot.row - proposedAnchor.row)
        }

        // Independent edge clamping can collapse live rounded slots at the top or
        // left edge. Fall back to the drag-start formation in that rare case.
        if Set(offsets).count != offsets.count,
            let anchorStart = dragFrames[ObjectIdentifier(anchor)]
        {
            let startAnchor = layout.slot(for: anchorStart.origin)
            offsets = movedItems.map { item in
                let start = dragFrames[ObjectIdentifier(item)] ?? item.frame
                let slot = layout.slot(for: start.origin)
                return GridOffset(
                    column: slot.column - startAnchor.column,
                    row: slot.row - startAnchor.row)
            }
        }

        if let chosen = layout.nearestAvailableGroup(
            anchor: proposedAnchor, offsets: offsets, occupied: occupied)
        {
            for (item, offset) in zip(movedItems, offsets) {
                item.frame.origin = layout.origin(for: GridSlot(
                    column: chosen.column + offset.column,
                    row: chosen.row + offset.row))
            }
            return
        }

        // Legacy overlapping saved points can make a relative shape invalid.
        // Explicit movement still commits every member to a distinct free slot.
        for item in movedItems {
            let chosen = layout.nearestAvailableSlot(
                to: layout.slot(for: item.frame.origin), occupied: occupied)
            occupied.insert(chosen)
            item.frame.origin = layout.origin(for: chosen)
        }
    }

    // MARK: - Inline label editing

    func beginLabelEdit(for uri: ObjectURI) {
        endLabelEdit(commit: false)
        guard let item = items.first(where: { $0.object.uri == uri }) else { return }
        for other in items { other.selected = other === item }
        labelEditItem = item

        let editor = NSTextField(string: item.object.title)
        editor.font = NSFont.systemFont(ofSize: 11)
        editor.alignment = .center
        editor.isBordered = true
        editor.focusRingType = .none
        editor.delegate = self
        addSubview(editor)
        labelEditor = editor
        positionLabelEditor()

        scrollToVisible(item.frame)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(editor)
        editor.currentEditor()?.selectAll(nil)
        needsDisplay = true
    }

    /// Restores a selection by URI (used when switching container views, and
    /// to focus the objects a drop just created).
    func selectURIs(_ uris: Set<ObjectURI>) {
        for item in items { item.selected = uris.contains(item.object.uri) }
        needsDisplay = true
    }

    private func positionLabelEditor() {
        guard let editor = labelEditor, let item = labelEditItem else { return }
        editor.frame = CGRect(
            x: item.frame.minX + 2,
            y: item.frame.minY + 5 + iconSize + 3,
            width: item.frame.width - 4,
            height: 18)
    }

    private func endLabelEdit(commit: Bool) {
        guard let editor = labelEditor, let item = labelEditItem else { return }
        labelEditor = nil
        labelEditItem = nil
        let newName = editor.stringValue
        editor.removeFromSuperview()
        if commit, !newName.isEmpty, newName != item.object.title {
            containerDelegate?.renameObject(item.object, to: newName)
        }
        needsDisplay = true
    }

    private var visibleWidth: CGFloat {
        enclosingScrollView?.contentView.bounds.width ?? max(bounds.width, 500)
    }

    private func updateContentSize() {
        let maxX = items.map { $0.frame.maxX }.max() ?? 0
        let maxY = items.map { $0.frame.maxY }.max() ?? 0
        let viewport = enclosingScrollView?.contentView.bounds.size ?? CGSize(width: 700, height: 450)
        setFrameSize(CGSize(
            width: max(viewport.width, maxX + margin),
            height: max(viewport.height, maxY + margin)))
    }

    private func item(at point: CGPoint) -> CanvasItem? {
        items.reversed().first { $0.frame.contains(point) }
    }
}

extension IconCanvasView: ContainerContentView {}

extension IconCanvasView: @preconcurrency NSDraggingSource {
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

extension IconCanvasView: @preconcurrency NSTextFieldDelegate {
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
