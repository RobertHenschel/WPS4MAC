import Foundation
import WPSKit

/// What an open request does when the container already has windows on
/// screen. The rule is **one window per (container, displayed view)** — the
/// OS/2 concurrent-views model: a plain open raises the container's existing
/// window (any view), while an "Open As" raises the window already showing
/// the requested view and otherwise opens an *additional* window alongside
/// the existing ones, so an Icon view and a Timeline view of the same tag
/// can be on screen together. The in-window View menu still switches a
/// window in place; only the open path consults this rule.
enum ContainerOpenAction: Equatable {
    /// Raise the already-open window at this index of the container's
    /// window list.
    case raise(Int)
    /// Open a new window. `cascade` is true when other windows of this
    /// container are already open, so the new one offsets from its newest
    /// sibling instead of landing exactly on top of it.
    case create(cascade: Bool)
}

enum ContainerWindowRouting {
    /// `existingModes` lists the displayed view of each open window of the
    /// container, in creation order; `requested` is the "Open As" override,
    /// nil for a plain open.
    static func action(
        existingModes: [ContainerViewMode],
        requested: ContainerViewMode?
    ) -> ContainerOpenAction {
        guard let requested else {
            return existingModes.isEmpty ? .create(cascade: false) : .raise(0)
        }
        if let index = existingModes.firstIndex(of: requested) {
            return .raise(index)
        }
        return .create(cascade: !existingModes.isEmpty)
    }
}
