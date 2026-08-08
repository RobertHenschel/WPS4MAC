import AppKit
import WPSKit

/// The WPS-hosted `WarpCenterDataSource` (`WarpCenter/00-Basics.md §12`): the
/// same strip and the same hand-drawn menu, answered by the shell's own object
/// graph instead of a directory read.
///
/// This is what closes the whole `§7` fidelity gap at once. The standalone
/// source sees seven directories with generic macOS icons; this one sees every
/// object the desktop window sees — the located abstract objects (accounts,
/// libraries, Search Folders, the Calendar View), the shadows, and the real WPS
/// icons: stock artwork, custom `org.wps.icon` art, the drawn Drives/Tags/Search
/// composites, and the template paper-stack composite, because
/// `WorkspaceController.icon(for:size:isOpen:)` is the one chokepoint that
/// applies all of them.
///
/// **The reference is weak in one direction on purpose.** The controller owns
/// the panel, the panel owns this source; a strong reference back would be a
/// cycle that outlives shutdown.
@MainActor
final class WarpCenterWorkspaceSource: WarpCenterDataSource {
    /// Icons are requested at 64 pt, not at the menu's 16 (`§12.4`). The drawn
    /// composites — Drives, Tags, Search Folder, Calendar View, the template
    /// stack — **rasterize at the requested size**, so asking for 16 would bake
    /// a 16-pixel badge that a Retina display then draws at 32 device pixels.
    /// The same size the snapshot store captures at
    /// (`WPSnapshotStore.capturedIconSize`), and `NSImage` scales down cleanly.
    private static let iconSize = CGFloat(64)

    private weak var workspace: WorkspaceController?

    init(workspace: WorkspaceController) {
        self.workspace = workspace
    }

    /// One `contents(of:)` per menu open — the same call the desktop window
    /// makes, so an object added to the desktop is in the next menu with no
    /// invalidation to get wrong.
    ///
    /// It is not free: it enumerates the directory, awakens every located
    /// abstract record, and upserts a display snapshot per child. All of it is
    /// local — awakening decodes a stored record, it never reaches a provider's
    /// network — so a click costs a directory read plus SQLite work, and no
    /// account being unreachable can stall the menu.
    func desktopEntries() async -> WarpCenterListing {
        guard let workspace else {
            return .unavailable(WarpCenterHostingRules.unavailable)
        }
        guard let desktop = workspace.desktopFolder else {
            return .unavailable(WarpCenterHostingRules.startingUp)
        }
        do {
            return .entries(try await entries(childrenOf: desktop))
        } catch {
            return .unavailable(WarpCenterHostingRules.failure(error))
        }
    }

    /// One expansion (`§13.2`). **Unlike the desktop read, this one can be
    /// slow**: a child container is any object on the desktop, so this reaches
    /// IMAP over the network, Notion's API, an `ssh` call, or — measured — a
    /// ~28-second first read of an agent-chat store. A Search Folder's children
    /// *are its results*, so expanding one runs the search. The menu therefore
    /// shows the level immediately with a loading row and fills it in when this
    /// returns (`§13.4`), and nothing here is memoized: an expansion is a fresh
    /// read, the same rule the root menu follows.
    ///
    /// The returned `refreshKey` is the **resolved** container's URI (`§16`) —
    /// resolved, because for a shadow that is the target the level actually
    /// shows, and the target is what IMAP's reconcile names when new mail
    /// lands. Set only here, so it exists exactly when there is a listing a
    /// change could go stale against; an expansion that ended in a message row
    /// answers nil and is never refreshed.
    private func levelContent(
        of object: WPObject, titled title: String
    ) async -> WarpCenterLevelContent {
        guard let workspace else {
            return WarpCenterLevelContent(
                listing: .unavailable(WarpCenterHostingRules.unavailable))
        }
        do {
            // A shadow expands into its **target's** children — that is what a
            // shadow of a mailbox means. Resolution may be the network call the
            // optimistic ► deferred (`WarpCenterHostingRules.expandsAsContainer`).
            let subject = object is WPShadow
                ? try await workspace.resolvedShadowTarget(for: object)
                : object
            guard let container = subject as? (WPObject & WPContainer),
                  WarpCenterHostingRules.isContainer(subject.capabilities)
            else {
                return WarpCenterLevelContent(
                    listing: .unavailable(WarpCenterHostingRules.notAContainer(title)))
            }
            return WarpCenterLevelContent(
                listing: .entries(try await entries(childrenOf: container)),
                refreshKey: container.uri.rawValue)
        } catch {
            return WarpCenterLevelContent(
                listing: .unavailable(
                    WarpCenterHostingRules.failure(error, expanding: title)))
        }
    }

    /// One object's **default open action** (`§14.2`) — whatever a double-click on
    /// it would do in a container window, because this goes through the very same
    /// `WorkspaceController.open(_:)` the icon view's double-click calls. Shadows
    /// resolve to their target, `.container` opens a window in the object's
    /// persisted view mode, `.external` runs the provider's own action, and
    /// `.notebook` opens properties — none of it reimplemented here.
    ///
    /// **The activation is the one thing this call site has to add.** Every other
    /// open path assumes WPS is already the active app and ends at
    /// `makeKeyAndOrderFront`; the strip is the one piece of WPS you click
    /// *without* activating it (that is what the non-activating panel and
    /// `acceptsFirstMouse` are for), so without this the window would be ordered
    /// front *within* WPS and left behind whatever app you were in — and a failure
    /// alert would run modally in a background app. Done here rather than inside
    /// `open(_:)` so the existing double-click behaviour is untouched.
    private func open(_ object: WPObject, titled title: String) async {
        guard let workspace else { return }
        NSApp.activate()
        do {
            try await workspace.open(object)
        } catch {
            workspace.presentError("Could not open \(title)", error)
        }
    }

    /// The shared mapping: objects → drawn rows, each expandable row carrying
    /// the closure that reads *it*. Recursion lives in the closure, so depth
    /// costs nothing until someone clicks.
    private func entries(
        childrenOf container: WPObject & WPContainer
    ) async throws -> [WarpCenterEntry] {
        guard let workspace else { return [] }
        let objects = try await sorted(
            try await workspace.contents(of: container), in: container)
        var entries: [WarpCenterEntry] = []
        entries.reserveCapacity(objects.count)
        for object in objects {
            let icon = await workspace.icon(
                for: object, size: Self.iconSize, isOpen: false)
            let expandable = WarpCenterHostingRules.expandsAsContainer(
                capabilities: object.capabilities,
                isShadow: object is WPShadow,
                resolvedTargetCapabilities: (object as? WPShadow)?.target?.capabilities)
            let title = object.title
            // Spelled out rather than written inline, for three reasons the
            // compiler insists on: `@MainActor in` (the seam's closure type is
            // main-actor-isolated, hence implicitly `@Sendable`, and an
            // unannotated literal is neither); an `if` rather than a ternary (a
            // multi-statement closure literal in one branch of a `?:` is
            // "ambiguous without a type annotation" even with the annotation
            // present); and the enum spelled in full, since a multi-statement
            // closure gives `.unavailable(…)` nothing to infer from.
            var expand: (@MainActor () async -> WarpCenterLevelContent)?
            if expandable {
                expand = { @MainActor [weak self] in
                    guard let self else {
                        return WarpCenterLevelContent(
                            listing: .unavailable(WarpCenterHostingRules.unavailable))
                    }
                    return await self.levelContent(of: object, titled: title)
                }
            }
            var open: (@MainActor () async -> Void)?
            if WarpCenterHostingRules.opens(object.capabilities) {
                open = { @MainActor [weak self] in
                    await self?.open(object, titled: title)
                }
            }
            entries.append(WarpCenterEntry(
                title: title,
                // An object is allowed to answer no icon, and the drawn row
                // needs something. Every object on a real desktop answers one —
                // a shadow falls back to its captured snapshot icon — so this is
                // a genuine last resort rather than a routine path.
                icon: icon ?? NSWorkspace.shared.icon(for: .item),
                isContainer: expandable,
                // Deliberately nil: a hosted click-to-open will carry the
                // object's `ObjectURI` through a host-supplied action, not a
                // file URL that half these objects do not have (`§8`).
                url: nil,
                openAction: open,
                children: expand))
        }
        return entries
    }

    /// One level's order (`53 §9`): whatever the container is sorted by, which
    /// for a mailbox nobody has configured is the Date column IMAP declares.
    /// Until plan 53 every level was sorted by title unconditionally, which is
    /// why drilling into the INBOX listed mail alphabetically by subject.
    ///
    /// `.manual` becomes Name ascending (`ObjectSortRules.menuSort`) — a menu
    /// has one dimension and no saved icon positions, so the desktop level and
    /// every plain folder read exactly as they did before.
    ///
    /// Two local reads per expansion: the container's presentation and its
    /// column universe. Both are in-process — `refresh` is an xattr read or an
    /// INI-store point read — and dwarfed by the enumeration this level has
    /// already paid for. `refresh` rather than the synchronous `settings(for:)`
    /// because a `WPTransient` container's stored presentation only exists
    /// behind the async read.
    private func sorted(
        _ objects: [WPObject], in container: WPObject & WPContainer
    ) async -> [WPObject] {
        guard let workspace else { return objects }
        let settings = (try? await workspace.presentation.refresh(container))
            ?? workspace.presentation.settings(for: container)
        let columns = await workspace.detailsColumns(for: container, children: objects)
        let key = ObjectSortRules.menuSort(
            ObjectSortRules.resolve(
                sortKey: settings.sortKey,
                ascending: settings.sortAscending,
                columns: columns,
                isLiveResultContainer: container is any WPLiveResultContainer))
        return ObjectSortRules.ordered(objects, by: key)
    }
}
