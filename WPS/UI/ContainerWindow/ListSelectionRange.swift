import Foundation

/// The pure index math behind Details-view range selection: a stable *anchor*
/// (where the range began) and a moving *cursor* (the row Shift-click or a
/// Shift-arrow keystroke landed on), yielding the closed range between them.
///
/// Kept out of the view so the pointer and the keyboard can never disagree
/// about what "extend the selection" means, and so it is testable without
/// AppKit — the `TypeAheadMatcher` / `DeleteKeyBinding` precedent.
enum ListSelectionRange {
    /// The closed index range between `anchor` and `cursor`, in either order.
    static func indices(anchor: Int, cursor: Int) -> ClosedRange<Int> {
        min(anchor, cursor)...max(anchor, cursor)
    }

    /// Where the cursor lands after an arrow keystroke of `delta` rows in a
    /// list of `count` rows. With no cursor yet, a downward step starts at the
    /// top and an upward one at the bottom (the pre-existing `moveSelection`
    /// behavior); otherwise the step is clamped to the list, so holding an
    /// arrow at either end neither wraps nor deselects. Nil only for an empty
    /// list.
    static func movedCursor(from cursor: Int?, by delta: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let cursor else { return delta > 0 ? 0 : count - 1 }
        return min(max(0, cursor + delta), count - 1)
    }
}
