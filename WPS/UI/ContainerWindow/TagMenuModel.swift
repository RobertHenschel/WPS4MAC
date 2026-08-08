import Foundation

/// The pure decision half of the right-click **Tag** submenu (`27-tags.md §16`):
/// which objects in a selection the submenu acts on, what checkmark each tag
/// row wears, and whether clicking that row applies the tag or removes it.
///
/// Kept dependency-free (no AppKit, no shell service) so the multi-selection
/// rules — the part with real failure modes — are testable without the service
/// graph, the `TimelineChipSelection`/`ContainerWindowRouting` precedent.
enum TagMenuModel {
    /// A tag row's checkmark for the current selection.
    enum State: Sendable, Hashable {
        /// No selected object carries the tag.
        case off
        /// Some, but not all, carry it. Drawn as a dash.
        case mixed
        /// Every selected object carries it.
        case on
    }

    struct Item: Sendable, Hashable {
        let entry: WPTagMenuEntry
        let state: State

        /// Clicking applies unless *every* selected object already has the tag —
        /// so a mixed selection completes the tag rather than clearing it, and
        /// only a fully-tagged selection is untagged. Without this rule the
        /// obvious gesture on a partially-tagged selection ("tag the rest")
        /// would silently untag the ones that were already right.
        var applies: Bool { state != .on }
    }

    /// `appliedRecordIDs` is one set of tag record IDs per taggable object, in
    /// any order; an empty selection yields no items, because a submenu whose
    /// every row is a no-op is worse than no submenu.
    static func items(
        entries: [WPTagMenuEntry], appliedRecordIDs: [Set<String>]
    ) -> [Item] {
        guard !appliedRecordIDs.isEmpty else { return [] }
        return entries.map { entry in
            let carrying = appliedRecordIDs.filter { $0.contains(entry.recordID) }.count
            let state: State
            if carrying == 0 {
                state = .off
            } else if carrying == appliedRecordIDs.count {
                state = .on
            } else {
                state = .mixed
            }
            return Item(entry: entry, state: state)
        }
    }

    /// An object in a right-click selection, reduced to what decides whether the
    /// Tag submenu may act on it.
    struct Candidate: Sendable, Hashable {
        let isTemplate: Bool
        let isShadowable: Bool
        let isShadow: Bool
    }

    /// The same rule `WorkspaceController.performDrop` re-checks per object when
    /// a selection is dropped onto a tag, so the menu can never offer a tagging
    /// the drop path would refuse: a template that rode along in the selection is
    /// skipped, and a shadow qualifies because tagging one tags its target
    /// (`27` decision 8).
    static func isTaggable(_ candidate: Candidate) -> Bool {
        guard !candidate.isTemplate else { return false }
        return candidate.isShadowable || candidate.isShadow
    }
}
