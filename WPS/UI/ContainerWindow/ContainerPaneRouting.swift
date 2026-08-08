import Foundation
import WPSKit

/// The dependency-free half of provider-pane routing and pane selection
/// feeding (`34-mail-view-in-tag-groups.md §3`, `§6`).
///
/// `WorkspaceController` and `ContainerWindowController` both live in the app
/// target and cannot be compiled into the test bundle, so the two decisions
/// that carry real rules — *which* provider may contribute panes for a
/// homogeneous container, and *what* a split pane should be shown for a given
/// selection — live here as pure functions, the `WPTagGrouping` /
/// `TypeAheadMatcher` precedent.
enum ContainerPaneRouting {
    /// The additional provider to ask for container panes, beyond the
    /// container's own.
    ///
    /// A tag's by-type group is shell-owned but filled with shadows of one
    /// provider class, so that class's provider gets to offer views for it.
    /// Returns nil when the container is not homogeneous (`memberClassName`
    /// nil — the Unresolved group), when the member class is not registered,
    /// or when the member class belongs to the container's own provider (which
    /// was already asked).
    static func memberProviderID(
        memberClassName: String?,
        memberClassProviderID: String?,
        ownProviderID: String?
    ) -> String? {
        guard memberClassName != nil,
            let memberClassProviderID,
            memberClassProviderID != ownProviderID
        else { return nil }
        return memberClassProviderID
    }

    /// Own-provider panes first, foreign panes appended, first declaration of
    /// any descriptor id winning. A container that both owns panes *and* is
    /// homogeneous must keep its own view on an id collision.
    static func merge(
        own: [ProviderContainerPane], foreign: [ProviderContainerPane]
    ) -> [ProviderContainerPane] {
        var seenIDs = Set<String>()
        return (own + foreign).filter { seenIDs.insert($0.descriptor.id).inserted }
    }

    /// What the split pane below the details list should be shown.
    enum ShowPlan: Equatable {
        /// No object, or several — the pane shows its placeholder.
        case placeholder
        /// The selected row is the provider's own object; hand it over as is.
        case direct(ObjectURI)
        /// The selected row is a shadow whose target still needs resolving;
        /// the pane shows its placeholder until the target arrives.
        case resolve(ObjectURI)
    }

    /// A mailbox window's rows are real messages and take `direct`. A tag
    /// group's rows are shadows: a warm one (already resolved in the
    /// background, `30 §4`) takes `direct` on its *target* with no await, a
    /// cold one takes `resolve`.
    static func showPlan(for selection: [WPObject]) -> ShowPlan {
        guard selection.count == 1 else { return .placeholder }
        guard let shadow = selection[0] as? WPShadow else {
            return .direct(selection[0].uri)
        }
        if let target = shadow.target { return .direct(target.uri) }
        return .resolve(shadow.uri)
    }

    /// Whether a completed background resolution may still be shown: nothing
    /// newer was requested, and the shadow it was started for is still the
    /// single selected row. Without both checks a slow resolve could clobber a
    /// newer selection — `displayLoadedObjects` re-shows after every container
    /// reload, so this ordering really does occur.
    static func resolutionIsCurrent(
        startedGeneration: Int, currentGeneration: Int,
        shadowURI: ObjectURI, selection: [WPObject]
    ) -> Bool {
        startedGeneration == currentGeneration
            && selection.count == 1
            && selection[0].uri == shadowURI
    }
}
