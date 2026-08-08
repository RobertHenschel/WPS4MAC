import AppKit
import WPSKit

/// The shell-side decisions behind the WPS-hosted WarpCenter listing
/// (`WarpCenter/00-Basics.md §12`), kept pure so they can be tested without a
/// live `WorkspaceController`: what counts as a container, what order the rows
/// arrive in, and what the three no-rows states say.
///
/// The grouping itself (containers above the rule) is **not** here — that lives
/// with the drawing, in `WarpCenterMenuRow.rows(from:)` (`§11`).
enum WarpCenterHostingRules {
    /// A row carries the submenu triangle, and sorts into the upper group, iff
    /// the object is a container.
    ///
    /// Keyed on the **capability**, never on the class or the provider: an IMAP
    /// account, a Search Folder and a real directory are containers for the same
    /// reason, and a class list would go stale the next time a provider ships a
    /// new one. This is also why a shadow of a folder reads as a leaf — its own
    /// capabilities are the shadow's, and resolving the target to ask is a
    /// listing-time cost the menu deliberately does not pay (`§12.4`).
    static func isContainer(_ capabilities: ObjectCapabilities) -> Bool {
        capabilities.contains(.container)
    }

    /// Whether a row offers its default open action at all (`§14.2`). An object
    /// without `.open` gets no action, so the gesture does nothing instead of
    /// routing into a guaranteed failure alert.
    static func opens(_ capabilities: ObjectCapabilities) -> Bool {
        capabilities.contains(.open)
    }

    /// Whether a row expands — the ►, the upper group, and now a fetch when it
    /// is clicked (`§13.3`).
    ///
    /// A **shadow** is the whole reason this is not just `isContainer`: its own
    /// capabilities are the shadow's, never the target's, so `INBOX` and the two
    /// Slack shadows would read as leaves though they point at containers.
    /// Resolving every shadow just to decide whether to draw a triangle is a
    /// network round trip per row at listing time, so:
    ///
    /// - target **already resolved** (background resolution has run, which
    ///   `contents(of:)` enqueues) → ask the *target*, so a shadow of a file
    ///   correctly gets no ►;
    /// - not resolved yet → **assume expandable** and find out on click. The
    ///   triangle can therefore appear on the second open of a menu; that is
    ///   optimism, not a bug, and expanding an unresolvable or non-container
    ///   target says so in a message row.
    static func expandsAsContainer(
        capabilities: ObjectCapabilities,
        isShadow: Bool,
        resolvedTargetCapabilities: ObjectCapabilities?
    ) -> Bool {
        guard isShadow else { return isContainer(capabilities) }
        guard let resolvedTargetCapabilities else { return true }
        return isContainer(resolvedTargetCapabilities)
    }

    // Ordering used to live here as an unconditional title sort. It is now the
    // container's own resolved sort (`ObjectSortRules`, plan 53), applied to
    // the **objects** in `WarpCenterWorkspaceSource.sorted(_:in:)` before they
    // become entries — a title sort cannot express "the Date column IMAP
    // declares", and an entry has no details values to read. A container with
    // nothing to declare still resolves to Name ascending, so the desktop level
    // and every plain folder are unchanged.
    //
    // The standalone `FileSystemDesktopSource` keeps its own local title sort;
    // it links no kit and never sees a provider object.

    /// Before the desktop object exists there is nothing to enumerate — the
    /// providers are still loading. Distinct from a failure: nothing is wrong.
    static let startingUp = "The WPS desktop is still starting\u{2026}"

    /// The shell is going away; the strip may still be up and clickable.
    static let unavailable = "The WPS desktop is not available."

    /// An enumeration that actually failed. The reason is carried through
    /// verbatim rather than flattened to a generic line — a desktop that cannot
    /// be read is exactly the case `§3.2` wants worded.
    static func failure(_ error: any Error) -> String {
        "Could not read the WPS desktop: \(error.localizedDescription)"
    }

    /// A container one level down that could not be read (`§13.4`). Named,
    /// because "Cendio Slack" failing and the desktop failing are different
    /// events and a menu row is the only place either is ever reported.
    static func failure(_ error: any Error, expanding title: String) -> String {
        "Could not read \(title): \(error.localizedDescription)"
    }

    /// A shadow whose target turned out not to be a container after all — the
    /// price of the optimistic ► above. Never reached for a resolved target,
    /// whose real capabilities are known before the row is drawn.
    static func notAContainer(_ title: String) -> String {
        "\(title) is not a container."
    }
}
