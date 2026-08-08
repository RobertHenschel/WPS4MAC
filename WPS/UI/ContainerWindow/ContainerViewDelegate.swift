import AppKit
import WPSKit

@MainActor
protocol ContainerViewDelegate: AnyObject {
    var isTagContainer: Bool { get }
    func openObject(_ object: WPObject)
    /// "Open As": opens/raises `object` (a container) forcing `mode` for that
    /// window, without rewriting its persisted default (`15-details-view.md §9`).
    func openObjectAs(_ object: WPObject, mode: ContainerViewMode)
    /// Provider views already prefetched for an object shown in this window;
    /// used to populate its synchronous right-click Open As submenu.
    func containerPaneDescriptors(for object: WPObject) -> [ContainerPaneDescriptor]
    func performCommand(_ command: ProviderObjectCommand, on object: WPObject)
    func summarizeObject(_ object: WPObject)
    func showProperties(for object: WPObject)
    func positionsDidChange(_ positions: [(WPObject, CGPoint)])
    func icon(for object: WPObject, size: CGFloat, isOpen: Bool) async -> NSImage?
    func dragImage(for template: WPObject, size: CGFloat) async -> NSImage?
    func filePromise(for object: WPObject) -> WPSFilePromise?
    var acceptsFilePromises: Bool { get }
    func receiveFilePromises(_ receivers: [NSFilePromiseReceiver])
    /// Proposed for the *pressed* object of a drag — the first pasteboard item.
    /// A multi-object drag out of one container view is homogeneous in
    /// practice (one listing, one class), so one proposal describes the drop.
    func dropProposal(for uri: ObjectURI, createShadow: Bool) async -> DropOperation
    /// Drops every dragged object, in drag order, as one operation: tagging a
    /// ten-message selection must be one batch, not ten independent drops each
    /// reloading every open window.
    ///
    /// `position` is the spatial drop point for the icon canvas; nil for
    /// non-spatial views (Details), which just pick the first available
    /// grid slot so a later switch to icon view has somewhere to show it.
    func performDrop(of uris: [ObjectURI], createShadow: Bool, at position: CGPoint?)
    func dropProposal(
        forExternal candidates: [ExternalDropContent], onto targetURI: ObjectURI?
    ) async -> ExternalDropProposal?
    /// `position` is the spatial drop point for a container-level (`targetURI
    /// == nil`) creation in the icon canvas; nil for item-targeted drops and
    /// for non-spatial views (Details), matching `performDrop(of:createShadow:at:)`.
    func performDrop(
        ofExternal candidates: [ExternalDropContent], onto targetURI: ObjectURI?, at position: CGPoint?
    )
    /// The Color submenu picked a palette entry, or Default (nil)
    /// (`31-tag-colors.md §7`).
    func setTagColor(_ color: WPSColor?, for tag: WPTag)
    /// "Other…": opens the shared colour panel on `tag` and applies live. The
    /// panel outlives the menu that opened it, so the window controller owns
    /// it rather than the per-popup `ObjectContextMenu`.
    func chooseTagColor(for tag: WPTag)
    func createShadow(of object: WPObject)
    func removeShadow(_ shadow: WPShadow)
    func deleteObject(_ object: WPObject)
    func renameObject(_ object: WPObject, to newName: String)
    /// The Details-view divider was dragged to a new position (points from the
    /// left edge); persisted to `FolderEA.details.splitX` (`15 §6`).
    func detailsSplitPositionChanged(_ splitX: CGFloat)
    /// A pane's column visibility, order, or width changed (hide/add/reorder/
    /// resize); persisted to `FolderEA.details.left`/`.right` (`15 §6`).
    func detailsColumnsChanged(left: [DetailsViewEA.Column], right: [DetailsViewEA.Column])
    /// The ordered Details-view sort chain changed (header click or column
    /// removal, either pane); persisted to `FolderEA.details.sortCriteria`.
    func detailsSortChanged(_ criteria: [DetailsViewEA.SortCriterion])
    /// Every tag that exists, most recently used first, for the right-click
    /// **Tag** submenu (`27-tags.md §16`). Read synchronously while the menu is
    /// being built, from the map the window's last tag walk already produced —
    /// `NSMenu` construction cannot await.
    var tagMenuEntries: [WPTagMenuEntry] { get }
    /// The record IDs of the tags that already contain `object`, from the same
    /// walk, so the submenu's checkmarks can never disagree with its pills.
    func appliedTagRecordIDs(for object: WPObject) -> Set<String>
    /// A Tag submenu row was clicked: apply that tag to every selected object
    /// that lacks it, or — when all of them already carry it — remove it from
    /// all of them, as one batched membership change.
    func setTag(recordID: String, on objects: [WPObject], apply: Bool)
    /// A `+ name` suggestion pill was clicked: apply that tag to the object
    /// through the ordinary `applyTag` path (`32-tag-suggestion-rules.md §6`).
    func applySuggestedTag(recordID: String, to object: WPObject)
    /// "Don't Suggest … for This Object": records a permanent dismissal.
    func dismissSuggestedTag(recordID: String, for object: WPObject)
    /// The user explicitly showed or hid the Tags column, which sets or clears
    /// this container's suggestion auto-reveal opt-out (`32 §6`).
    func tagsColumnVisibilityChanged(_ visible: Bool)
    /// A Details header's "Find in …" item: open the find bar, or retarget an
    /// open one, at `columnID` (`36 §6`).
    func findRequested(columnID: String, columnTitle: String)
    /// Escape reached a container view and nothing more local consumed it.
    /// Returns whether the window used it (clearing a relation scope, `38 §7`);
    /// false leaves the keystroke to the responder chain.
    func escapePressed() -> Bool
}

/// The container content views (icon canvas, details list) share this minimal
/// surface so `ContainerWindowController` can swap between them while
/// preserving the current selection (`15-details-view.md §5`).
@MainActor
protocol ContainerContentView: AnyObject {
    var selectedObjects: [WPObject] { get }
    func selectURIs(_ uris: Set<ObjectURI>)
}
