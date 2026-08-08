import AppKit

/// One row of the WarpCenter menu: an object on the WPS desktop, reduced to
/// exactly what the menu draws.
///
/// `url` is unused by the menu itself; it is what a later click-to-open needs
/// from the standalone source (`00-Basics.md §3.2`).
struct WarpCenterEntry {
    var title: String
    var icon: NSImage
    /// Drawn with the ► and sorted into the upper group. **Means "expandable"**,
    /// which for an ordinary object is the same thing as being a container, and
    /// for a shadow is a question about its target (`00-Basics.md §13.3`).
    var isContainer: Bool
    var url: URL?
    /// This row's **default open action** (`§14`): what a double-click on the
    /// object would do in a container window. Nil when the object cannot be
    /// opened at all, in which case the gesture does nothing rather than
    /// reporting a failure.
    ///
    /// Reached by a **left** click on a leaf and a **right** click on anything —
    /// a container's left click is spoken for by the cascade, so the secondary
    /// button is the only way to open the container itself.
    var openAction: (@MainActor () async -> Void)?
    /// This row's contents, fetched when the row is clicked (`§13`). Nil is a
    /// leaf: a left click opens it instead.
    ///
    /// **A closure rather than an id the seam could look up**: it keeps both
    /// hosts kit-free (the WPS one closes over a `WPObject`, which the
    /// standalone target cannot name), it needs no registry of live nodes and no
    /// cache to invalidate, and recursion falls out for free — the entries it
    /// returns carry their own closures. Called on every expansion, never
    /// memoized: a folder opened twice is read twice, deliberately, the same
    /// rule the root menu already follows. It may also be called again *while
    /// the level is open*, when the host reports that the container it came
    /// from changed (`§16`) — which is why it returns a `WarpCenterLevelContent`
    /// and not a bare listing.
    var children: (@MainActor () async -> WarpCenterLevelContent)?
}

/// What one expansion produced: the rows, plus the opaque key of the container
/// they came from (`§16`).
///
/// The key rides the expansion **result**, not the entry, for a reason that
/// only shows up with shadows: a shadow's row is built before its target is
/// resolved (`WPShadow.targetState` is immutable on the captured instance), so
/// at entry-build time the hosted source cannot know which container the level
/// will actually show. The expansion closure resolves the target and therefore
/// can. Nil means "not refreshable" — the standalone source, whose host has no
/// change reporting, and any expansion that ended in a message row.
struct WarpCenterLevelContent {
    var listing: WarpCenterListing
    var refreshKey: String?

    init(listing: WarpCenterListing, refreshKey: String? = nil) {
        self.listing = listing
        self.refreshKey = refreshKey
    }
}

/// What one look at the desktop found. The three cases are the menu's three
/// shapes: rows, "(empty)", and a named failure.
///
/// `.entries([])` and `.unavailable` are deliberately distinct: an empty
/// desktop and an unreadable one look identical through a bare array, and
/// `00-Basics.md §3.2` asks for different wording for each.
enum WarpCenterListing {
    case entries([WarpCenterEntry])
    case unavailable(String)
}

/// Where the menu's rows come from.
///
/// The whole point of the seam (`00-Basics.md §4`): the panel is written
/// against this and nothing else. Two implementations exist, one per host —
/// `FileSystemDesktopSource` (`WarpCenterStandaloneSource.swift`, the
/// standalone target's plain directory read) and `WarpCenterWorkspaceSource`
/// (`WPS/UI/WarpCenterHosting.swift`, backed by
/// `WorkspaceController.contents(of:)`). `async` is for the hosted source's
/// sake — the filesystem one does not need it.
@MainActor
protocol WarpCenterDataSource {
    func desktopEntries() async -> WarpCenterListing
}
