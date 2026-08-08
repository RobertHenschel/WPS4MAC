import CoreGraphics

/// Where a properties notebook opens (`09-properties-notebook.md §12`).
///
/// The rule is per object and only per object (ADR-0140): an object that has
/// been moved or resized reopens exactly where it was left, and an object with
/// nothing saved gets the fixed default position, cascaded so several freshly
/// opened notebooks do not land on top of each other. A saved frame is never
/// cascaded — that offset would drift the window a little further every time it
/// was opened.
enum NotebookWindowGeometry {
    static let defaultSize = CGSize(width: 560, height: 470)
    static let defaultOrigin = CGPoint(x: 260, y: 200)
    /// One rule for both the `minSize` the user feels and the smallest frame a
    /// restore may produce, the ADR-0138 lesson: `minSize` guards only *user*
    /// resizing, so a frame persisted while a layout bug collapsed the window
    /// would otherwise be restored collapsed forever.
    static let minimumSize = CGSize(width: 480, height: 400)
    /// Distinct cascade slots before the offset returns to zero.
    static let cascadeSlots = 8
    static let cascadeStride: CGFloat = 26

    /// The frame to open at. `saved` is the object's persisted notebook frame;
    /// `cascadeStep` is a monotonically increasing counter of default-placed
    /// notebooks and is ignored when a saved frame exists.
    static func frame(saved: CGRect?, cascadeStep: Int) -> CGRect {
        if let saved {
            return CGRect(
                origin: saved.origin,
                size: CGSize(
                    width: max(saved.width, minimumSize.width),
                    height: max(saved.height, minimumSize.height)))
        }
        let offset = CGFloat(cascadeStep % cascadeSlots) * cascadeStride
        return CGRect(
            origin: CGPoint(x: defaultOrigin.x + offset, y: defaultOrigin.y - offset),
            size: defaultSize)
    }
}
