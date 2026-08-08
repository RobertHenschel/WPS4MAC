import WPSKit

/// The composition rule for the "Open" area of an object's right-click menu
/// (`33 §20.1`), extracted pure so it is testable (the `TagMenuModel`
/// precedent).
///
/// Historically open variants and Open As were either/or, which was latent-
/// only — no container declared an open variant until the Tracker issue's
/// **Web View**. The rule now: a container's **Open As** submenu lists the two
/// shell views, then provider pane views, then — separated — its open-variant
/// commands. Non-containers keep the legacy shapes byte-for-byte: an "Open ▸"
/// submenu of variants (URL bookmarks, Slack permalinks), else a plain Open.
enum OpenAsMenuModel {
    enum Entry: Equatable {
        case mode(ContainerViewMode, title: String)
        case separator
        case command(ProviderObjectCommand)
    }

    enum Plan: Equatable {
        /// A container: the Open As submenu with these entries.
        case openAs([Entry])
        /// A leaf with open variants: the "Open ▸" submenu of just those.
        case openVariants([ProviderObjectCommand])
        /// A plain leaf: the single Open item.
        case plainOpen
    }

    static func plan(
        opensAsContainer: Bool,
        paneEntries: [(id: String, title: String)],
        openVariants: [ProviderObjectCommand]
    ) -> Plan {
        guard opensAsContainer else {
            return openVariants.isEmpty ? .plainOpen : .openVariants(openVariants)
        }
        var entries: [Entry] = [
            .mode(.icon, title: "Icon View"),
            .mode(.details, title: "Details View"),
        ]
        entries += paneEntries.map { .mode(.pane($0.id), title: $0.title) }
        if !openVariants.isEmpty {
            entries.append(.separator)
            entries += openVariants.map { .command($0) }
        }
        return .openAs(entries)
    }
}
