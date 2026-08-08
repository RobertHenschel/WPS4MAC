import CoreGraphics

struct GridSlot: Hashable, Sendable {
    let column: Int
    let row: Int

    init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }
}

struct GridOffset: Hashable, Sendable {
    let column: Int
    let row: Int
}

/// Pure V2 icon-grid geometry and collision policy. Presentation persistence and
/// live view state deliberately remain outside this value type.
struct IconGridLayout: Sendable {
    static let margin: CGFloat = 14

    let iconSize: CGFloat

    var cellSize: CGSize {
        CGSize(width: max(88, iconSize + 42), height: iconSize + 36)
    }

    func slot(for point: CGPoint) -> GridSlot {
        GridSlot(
            column: max(0, Int(round((point.x - Self.margin) / cellSize.width))),
            row: max(0, Int(round((point.y - Self.margin) / cellSize.height))))
    }

    func origin(for slot: GridSlot) -> CGPoint {
        CGPoint(
            x: Self.margin + CGFloat(slot.column) * cellSize.width,
            y: Self.margin + CGFloat(slot.row) * cellSize.height)
    }

    func visibleColumns(for width: CGFloat) -> Int {
        max(1, Int((width - Self.margin * 2) / cellSize.width))
    }

    func occupiedSlots<S: Sequence>(for points: S) -> Set<GridSlot>
    where S.Element == CGPoint {
        Set(points.map(slot(for:)))
    }

    func firstAvailableSlot(columns: Int, occupied: Set<GridSlot>) -> GridSlot {
        let safeColumns = max(1, columns)
        // Among N + 1 row-major cells, at least one is free when N cells are occupied.
        for index in 0...occupied.count {
            let candidate = GridSlot(
                column: index % safeColumns, row: index / safeColumns)
            if !occupied.contains(candidate) { return candidate }
        }
        // Unreachable by the pigeonhole argument above.
        return GridSlot(column: 0, row: occupied.count + 1)
    }

    func nearestAvailableSlot(
        to proposed: GridSlot, occupied: Set<GridSlot>
    ) -> GridSlot {
        if !occupied.contains(proposed) { return proposed }

        // A square ring of this radius contains more candidates than a finite
        // occupied set can cover. Candidate ordering supplies stable tie-breaking.
        for radius in 1...max(1, occupied.count + 1) {
            for candidate in ring(around: proposed, radius: radius)
            where !occupied.contains(candidate) {
                return candidate
            }
        }
        return firstAvailableSlot(columns: 1, occupied: occupied)
    }

    func nearestAvailableGroup(
        anchor proposed: GridSlot,
        offsets: [GridOffset],
        occupied: Set<GridSlot>
    ) -> GridSlot? {
        guard !offsets.isEmpty, Set(offsets).count == offsets.count else { return nil }

        func isValid(_ anchor: GridSlot) -> Bool {
            let destinations = offsets.map {
                GridSlot(column: anchor.column + $0.column, row: anchor.row + $0.row)
            }
            return destinations.allSatisfy {
                $0.column >= 0 && $0.row >= 0 && !occupied.contains($0)
            } && Set(destinations).count == destinations.count
        }

        if isValid(proposed) { return proposed }
        let span = offsets.reduce(0) {
            max($0, abs($1.column), abs($1.row))
        }
        for radius in 1...max(1, occupied.count + span + 1) {
            if let candidate = ring(around: proposed, radius: radius)
                .first(where: isValid)
            {
                return candidate
            }
        }

        // A row wholly below every occupied cell is a deterministic guaranteed
        // fallback for any valid shape, including sparse or unusually wide ones.
        let minimumColumn = offsets.map(\.column).min() ?? 0
        let minimumRow = offsets.map(\.row).min() ?? 0
        let occupiedBottom = occupied.map(\.row).max() ?? -1
        let fallback = GridSlot(
            column: max(0, -minimumColumn),
            row: max(0, occupiedBottom + 1 - minimumRow))
        return isValid(fallback) ? fallback : nil
    }

    /// Reserves every saved point before assigning any unsaved object. Saved
    /// points remain exact rendering inputs; only their occupied slots are rounded.
    func flow<ID: Hashable>(
        _ objects: [ID], manualPositions: [ID: CGPoint], columns: Int
    ) -> [ID: CGPoint] {
        var occupied = occupiedSlots(for: manualPositions.values)
        var result: [ID: CGPoint] = [:]
        for object in objects {
            if let saved = manualPositions[object] {
                result[object] = saved
                continue
            }
            let free = firstAvailableSlot(columns: columns, occupied: occupied)
            occupied.insert(free)
            result[object] = origin(for: free)
        }
        return result
    }

    private func ring(around center: GridSlot, radius: Int) -> [GridSlot] {
        var candidates: [GridSlot] = []
        for rowOffset in -radius...radius {
            for columnOffset in -radius...radius
            where max(abs(columnOffset), abs(rowOffset)) == radius {
                let candidate = GridSlot(
                    column: center.column + columnOffset,
                    row: center.row + rowOffset)
                if candidate.column >= 0, candidate.row >= 0 {
                    candidates.append(candidate)
                }
            }
        }
        return candidates.sorted { lhs, rhs in
            let lhsDistance = abs(lhs.column - center.column) + abs(lhs.row - center.row)
            let rhsDistance = abs(rhs.column - center.column) + abs(rhs.row - center.row)
            if lhsDistance != rhsDistance { return lhsDistance < rhsDistance }
            if lhs.row != rhs.row { return lhs.row < rhs.row }
            return lhs.column < rhs.column
        }
    }
}
