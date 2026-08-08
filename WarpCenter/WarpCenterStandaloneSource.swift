import AppKit

/// The standalone source: a plain directory read, no WPSKit and no provider
/// (ADR-0166). Only real files and directories are visible; located abstract
/// objects and shadows are not, and icons are generic file-type icons — the
/// accepted trade documented in `00-Basics.md §7`.
///
/// **Standalone-only on purpose** (`00-Basics.md §12.6`): this file is compiled
/// into the `WarpCenter` app target and into `WPSTests` (which exercises
/// `listing(of:)` over a real temp directory), but **not** into the WPS app
/// target — the shell has `WPSDesktopLocation` and `WarpCenterWorkspaceSource`,
/// and compiling this file there would put an unused copy of the duplicated
/// desktop-path rule beside the real one.
@MainActor
struct FileSystemDesktopSource: WarpCenterDataSource {
    /// `$WPS_DESKTOP_PATH` when set, else `~/WPDesktop`.
    ///
    /// This **duplicates the rule in `WPSKit/DesktopLocation.swift`** because
    /// this target deliberately links no kit. Three lines, knowingly copied:
    /// if the rule ever changes, change it in both places.
    static var desktopURL: URL {
        if let path = ProcessInfo.processInfo.environment["WPS_DESKTOP_PATH"],
           !path.isEmpty
        {
            return URL(filePath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("WPDesktop", isDirectory: true)
    }

    /// Reads the desktop directory on the main actor. A local directory of a
    /// few dozen entries is microseconds, and the click that triggers it is
    /// already blocking on the menu that follows — the seam is `async` for the
    /// WPS-hosted source's sake, not this one's.
    func desktopEntries() async -> WarpCenterListing {
        Self.listing(
            of: Self.desktopURL,
            unreadable: { "WPDesktop not found at \($0.path)" })
    }

    /// One directory as menu rows, with every subdirectory carrying a closure
    /// that reads *it* the same way — which is the whole cascade for the
    /// standalone app (`§13.2`).
    static func listing(
        of directory: URL,
        unreadable: (URL) -> String = { "Could not read \($0.lastPathComponent)" }
    ) -> WarpCenterListing {
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])
        } catch {
            return .unavailable(unreadable(directory))
        }

        let workspace = NSWorkspace.shared
        let entries = contents.map { url in
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?
                .isDirectory ?? false
            return WarpCenterEntry(
                title: FileManager.default.displayName(atPath: url.path),
                icon: workspace.icon(forFile: url.path),
                isContainer: isDirectory,
                url: url,
                // Standalone there is no shell to route through, so "default
                // open action" means what Finder would do — which for a
                // directory is open the folder, the analogue of the hosted
                // container's default view (`§14.2`).
                openAction: { @MainActor in workspace.open(url) },
                // `@MainActor in` is required, not decoration: the seam's
                // closure type is main-actor-isolated (and so implicitly
                // `@Sendable`), and an unannotated literal is neither.
                //
                // No `refreshKey`: the standalone host has no change reporting,
                // so a key would promise a refresh that can never arrive (`§16`).
                children: isDirectory
                    ? { @MainActor in WarpCenterLevelContent(listing: listing(of: url)) }
                    : nil)
        }
        return .entries(entries.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        })
    }
}
