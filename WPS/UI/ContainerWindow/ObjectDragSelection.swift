import AppKit
import WPSKit

/// Reading the object-URI side of a drag pasteboard. A multi-object drag
/// writes one `NSPasteboardItem` per object; `NSPasteboard.string(forType:)`
/// reads only the first item, so every destination goes through here instead.
enum ObjectDragPasteboard {
    static func uris(
        from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType
    ) -> [ObjectURI] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.compactMap { $0.string(forType: type).map(ObjectURI.init) }
    }
}

/// What a drag *out of* a container view carries. One rule shared by the icon
/// canvas and both Details panes, so a multi-row drag can never carry a
/// different set than the selection it started from — the bug where dropping a
/// ten-message selection onto a tag tagged exactly one message.
enum ObjectDragSelection {
    /// An object may leave its container when it is a template to tear off, an
    /// abstract to relocate (`DropOperation.moveObject`, ADR-0171 — shadows are
    /// abstracts, so this is the old shadow rule widened), or shadowable (so
    /// the destination can tag it or make a shadow of it). Everything else is
    /// grid/sort furniture and a drag on it means an in-canvas move, not an
    /// export.
    ///
    /// `WPAbstract` must **not** be narrowed to `.shadowable` here: whether a
    /// provider marks its account root shadowable varies (Slurm's and RT's are
    /// not), and gating the drag *session* on it silently turned the owner's
    /// move gesture into an in-canvas reposition — the drop machinery never
    /// even saw those drags.
    static func canDrag(_ object: WPObject) -> Bool {
        object.capabilities.contains(.template)
            || object is WPAbstract
            || object.capabilities.contains(.shadowable)
    }

    /// The drag payload: the whole selection when the pressed row belongs to
    /// it, else just the pressed row (Finder's rule — pressing an unselected
    /// row has already collapsed the selection onto it by the time a drag
    /// starts).
    ///
    /// `pressed` is always first, because the destination computes its hover
    /// proposal from the first pasteboard item. Members that cannot leave are
    /// dropped rather than cancelling the drag, so a mixed selection carries
    /// its draggable part.
    static func payload<Item: AnyObject>(
        pressed: Item, selection: [Item], object: (Item) -> WPObject
    ) -> [Item] {
        guard selection.contains(where: { $0 === pressed }) else { return [pressed] }
        return [pressed] + selection.filter { $0 !== pressed && canDrag(object($0)) }
    }
}
