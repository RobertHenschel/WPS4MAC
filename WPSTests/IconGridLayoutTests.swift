import CoreGraphics
import XCTest

final class IconGridLayoutTests: XCTestCase {
    func testGeometryAndPointSlotBoundariesForEveryIconSize() {
        let expectations: [(CGFloat, CGSize)] = [
            (32, CGSize(width: 88, height: 68)),
            (48, CGSize(width: 90, height: 84)),
            (64, CGSize(width: 106, height: 100)),
        ]
        for (iconSize, expectedCell) in expectations {
            let layout = IconGridLayout(iconSize: iconSize)
            XCTAssertEqual(layout.cellSize, expectedCell)
            XCTAssertEqual(layout.origin(for: GridSlot(column: 0, row: 0)), CGPoint(x: 14, y: 14))
            XCTAssertEqual(layout.slot(for: CGPoint(x: -100, y: -100)), GridSlot(column: 0, row: 0))
            XCTAssertEqual(
                layout.slot(for: CGPoint(
                    x: 14 + expectedCell.width * 0.49,
                    y: 14 + expectedCell.height * 0.49)),
                GridSlot(column: 0, row: 0))
            XCTAssertEqual(
                layout.slot(for: CGPoint(
                    x: 14 + expectedCell.width * 0.51,
                    y: 14 + expectedCell.height * 0.51)),
                GridSlot(column: 1, row: 1))
            let sample = GridSlot(column: 3, row: 4)
            XCTAssertEqual(layout.slot(for: layout.origin(for: sample)), sample)
        }
    }

    func testVisibleColumnsNeverFallsBelowOne() {
        let layout = IconGridLayout(iconSize: 48)
        XCTAssertEqual(layout.visibleColumns(for: 0), 1)
        XCTAssertEqual(layout.visibleColumns(for: 117), 1)
        XCTAssertEqual(layout.visibleColumns(for: 208), 2)
    }

    func testFlowReservesAllSavedSlotsBeforeUnsavedObjects() {
        let layout = IconGridLayout(iconSize: 48)
        let first = layout.origin(for: GridSlot(column: 0, row: 0))
        let offGridNearSecond = CGPoint(x: 108, y: 18)
        let result = layout.flow(
            ["unsaved-a", "saved-a", "unsaved-b", "saved-b"],
            manualPositions: ["saved-a": first, "saved-b": offGridNearSecond],
            columns: 3)

        XCTAssertEqual(result["saved-a"], first)
        XCTAssertEqual(result["saved-b"], offGridNearSecond)
        XCTAssertEqual(result["unsaved-a"], layout.origin(for: GridSlot(column: 2, row: 0)))
        XCTAssertEqual(result["unsaved-b"], layout.origin(for: GridSlot(column: 0, row: 1)))
        XCTAssertEqual(Set(result.values.map(layout.slot(for:))).count, 4)
    }

    func testNearestFreeUsesStableManhattanRowColumnTieBreak() {
        let layout = IconGridLayout(iconSize: 48)
        let proposed = GridSlot(column: 1, row: 1)
        XCTAssertEqual(
            layout.nearestAvailableSlot(to: proposed, occupied: []), proposed)
        XCTAssertEqual(
            layout.nearestAvailableSlot(to: proposed, occupied: [proposed]),
            GridSlot(column: 1, row: 0))
        XCTAssertEqual(
            layout.nearestAvailableSlot(
                to: proposed,
                occupied: [proposed, GridSlot(column: 1, row: 0)]),
            GridSlot(column: 0, row: 1))
    }

    func testFirstFreeWrapsDenseRowsAndRepeatedCreationStaysUnique() {
        let layout = IconGridLayout(iconSize: 48)
        var occupied: Set<GridSlot> = [
            GridSlot(column: 0, row: 0),
            GridSlot(column: 1, row: 0),
            GridSlot(column: 2, row: 0),
        ]
        XCTAssertEqual(
            layout.firstAvailableSlot(columns: 3, occupied: occupied),
            GridSlot(column: 0, row: 1))
        for _ in 0..<20 {
            let next = layout.firstAvailableSlot(columns: 3, occupied: occupied)
            XCTAssertFalse(occupied.contains(next))
            occupied.insert(next)
        }
        XCTAssertEqual(occupied.count, 23)
    }

    func testExcludingMovingItemLetsItReuseItsFormerSlot() {
        let layout = IconGridLayout(iconSize: 48)
        let moving = GridSlot(column: 1, row: 0)
        let all: Set<GridSlot> = [GridSlot(column: 0, row: 0), moving]
        let stationary = all.subtracting([moving])
        XCTAssertEqual(
            layout.nearestAvailableSlot(to: moving, occupied: stationary), moving)
    }

    func testGroupPlacementPreservesOffsetsAndAvoidsStationaryCells() {
        let layout = IconGridLayout(iconSize: 48)
        let offsets = [
            GridOffset(column: 0, row: 0),
            GridOffset(column: 1, row: 0),
            GridOffset(column: 0, row: 1),
        ]
        let occupied: Set<GridSlot> = [GridSlot(column: 2, row: 1)]
        let anchor = layout.nearestAvailableGroup(
            anchor: GridSlot(column: 1, row: 1), offsets: offsets, occupied: occupied)
        XCTAssertEqual(anchor, GridSlot(column: 1, row: 0))
        let destinations = offsets.map {
            GridSlot(
                column: anchor!.column + $0.column,
                row: anchor!.row + $0.row)
        }
        XCTAssertEqual(Set(destinations).count, offsets.count)
        XCTAssertTrue(Set(destinations).isDisjoint(with: occupied))
    }

    func testGroupRejectsNegativeAndDuplicateFormations() {
        let layout = IconGridLayout(iconSize: 48)
        XCTAssertEqual(
            layout.nearestAvailableGroup(
                anchor: GridSlot(column: 0, row: 0),
                offsets: [GridOffset(column: -1, row: 0), GridOffset(column: 0, row: 0)],
                occupied: []),
            GridSlot(column: 1, row: 0))
        XCTAssertNil(layout.nearestAvailableGroup(
            anchor: GridSlot(column: 2, row: 2),
            offsets: [GridOffset(column: 0, row: 0), GridOffset(column: 0, row: 0)],
            occupied: []))
    }

    func testDenseGroupSearchUsesGuaranteedCollisionFreeFallback() {
        let layout = IconGridLayout(iconSize: 64)
        let occupied = Set((0..<80).map {
            GridSlot(column: $0 % 8, row: $0 / 8)
        })
        let offsets = [
            GridOffset(column: 0, row: 0),
            GridOffset(column: 3, row: 0),
            GridOffset(column: 1, row: 2),
        ]
        let anchor = layout.nearestAvailableGroup(
            anchor: GridSlot(column: 3, row: 4), offsets: offsets, occupied: occupied)
        XCTAssertNotNil(anchor)
        let destinations = offsets.map {
            GridSlot(column: anchor!.column + $0.column, row: anchor!.row + $0.row)
        }
        XCTAssertTrue(destinations.allSatisfy { $0.column >= 0 && $0.row >= 0 })
        XCTAssertTrue(Set(destinations).isDisjoint(with: occupied))
    }
}
