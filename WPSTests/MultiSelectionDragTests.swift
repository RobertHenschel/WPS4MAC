import AppKit
import XCTest
import WPSKit

/// The two pure halves of multi-row selection and multi-object drag in the
/// Details view: the anchor/cursor range math that Shift-click and Shift-arrow
/// share, and the rule deciding what a drag actually carries plus how a
/// destination reads it back off the pasteboard. The views themselves (row
/// drawing, drag images, the drop into a tag) are owner-verified (ADR-0009).
final class MultiSelectionDragTests: XCTestCase {

    // MARK: - ListSelectionRange

    func testARangeIsTheClosedSpanBetweenAnchorAndCursorInEitherOrder() {
        XCTAssertEqual(Array(ListSelectionRange.indices(anchor: 2, cursor: 5)), [2, 3, 4, 5])
        XCTAssertEqual(Array(ListSelectionRange.indices(anchor: 5, cursor: 2)), [2, 3, 4, 5])
    }

    func testASingleRowIsARangeOfOne() {
        XCTAssertEqual(Array(ListSelectionRange.indices(anchor: 3, cursor: 3)), [3])
    }

    /// The pre-existing unshifted-arrow behavior, preserved: with nothing
    /// selected, Down starts at the top and Up at the bottom.
    func testWithNoCursorAnArrowEntersTheListFromTheMatchingEnd() {
        XCTAssertEqual(ListSelectionRange.movedCursor(from: nil, by: 1, count: 4), 0)
        XCTAssertEqual(ListSelectionRange.movedCursor(from: nil, by: -1, count: 4), 3)
    }

    func testTheCursorClampsAtBothEndsRatherThanWrapping() {
        XCTAssertEqual(ListSelectionRange.movedCursor(from: 3, by: 1, count: 4), 3)
        XCTAssertEqual(ListSelectionRange.movedCursor(from: 0, by: -1, count: 4), 0)
        XCTAssertEqual(ListSelectionRange.movedCursor(from: 1, by: 1, count: 4), 2)
    }

    func testAnEmptyListHasNoCursorToMove() {
        XCTAssertNil(ListSelectionRange.movedCursor(from: nil, by: 1, count: 0))
        XCTAssertNil(ListSelectionRange.movedCursor(from: 0, by: 1, count: 0))
    }

    /// Reversing direction has to *shrink* the range, which is exactly what
    /// keeping the anchor fixed while the cursor moves gives you.
    func testShiftArrowDownThenUpShrinksTheSameRange() {
        let anchor = 2
        var cursor = anchor
        cursor = ListSelectionRange.movedCursor(from: cursor, by: 1, count: 6)!
        cursor = ListSelectionRange.movedCursor(from: cursor, by: 1, count: 6)!
        XCTAssertEqual(Array(ListSelectionRange.indices(anchor: anchor, cursor: cursor)), [2, 3, 4])
        cursor = ListSelectionRange.movedCursor(from: cursor, by: -1, count: 6)!
        XCTAssertEqual(Array(ListSelectionRange.indices(anchor: anchor, cursor: cursor)), [2, 3])
    }

    /// Crossing the anchor flips the range rather than emptying it.
    func testShiftArrowPastTheAnchorSelectsTheOtherSide() {
        let anchor = 3
        var cursor = anchor
        for _ in 0..<5 { cursor = ListSelectionRange.movedCursor(from: cursor, by: -1, count: 6)! }
        XCTAssertEqual(cursor, 0)
        XCTAssertEqual(Array(ListSelectionRange.indices(anchor: anchor, cursor: cursor)), [0, 1, 2, 3])
    }

    // MARK: - ObjectDragSelection

    private final class Row {
        let object: WPObject
        init(_ object: WPObject) { self.object = object }
    }

    private func object(
        _ name: String, capabilities: ObjectCapabilities = [.shadowable]
    ) -> WPObject {
        WPObject(
            uri: ObjectURI("test://\(name)"), className: "org.wps.test",
            providerID: "org.wps.provider.test", title: name, capabilities: capabilities)
    }

    func testShadowableTemplateAndShadowObjectsMayLeaveTheirContainer() {
        XCTAssertTrue(ObjectDragSelection.canDrag(object("a", capabilities: [.shadowable])))
        XCTAssertTrue(ObjectDragSelection.canDrag(object("b", capabilities: [.template])))
    }

    /// The ADR-0171 follow-up bug: `WPSlurmCluster`/`WPRTAccount` are not
    /// `.shadowable` (whether a provider marks its root shadowable varies), so
    /// gating the drag *session* on that capability silently turned the owner's
    /// move gesture into an in-canvas reposition — the drop machinery never saw
    /// those drags. Any abstract may leave; it can always at least be moved.
    func testAnAbstractWithoutShadowableMayStillLeaveToBeMoved() {
        let account = WPAbstract(
            recordID: "rec-1",
            uri: WPIdentity.abstract(recordID: "rec-1").uri,
            className: "org.wps.slurm.cluster",
            providerID: "org.wps.provider.slurm",
            title: "Quartz",
            capabilities: [.open, .container, .refresh, .properties, .rename, .delete])
        XCTAssertTrue(ObjectDragSelection.canDrag(account))
    }

    func testAnObjectWithNeitherCapabilityStaysPut() {
        XCTAssertFalse(ObjectDragSelection.canDrag(object("c", capabilities: [.open])))
        XCTAssertFalse(ObjectDragSelection.canDrag(object("d", capabilities: [])))
    }

    /// The bug this whole change exists for: a drag started on a row inside a
    /// multi-selection carries every selected row.
    func testADragInsideTheSelectionCarriesTheWholeSelection() {
        let rows = [Row(object("a")), Row(object("b")), Row(object("c"))]
        let payload = ObjectDragSelection.payload(
            pressed: rows[1], selection: rows, object: \.object)
        XCTAssertEqual(payload.count, 3)
        XCTAssertTrue(payload[0] === rows[1], "the pressed row must be first")
        XCTAssertEqual(
            Set(payload.map { $0.object.uri }), Set(rows.map { $0.object.uri }))
    }

    func testADragOnARowOutsideTheSelectionCarriesOnlyThatRow() {
        let rows = [Row(object("a")), Row(object("b"))]
        let loner = Row(object("z"))
        let payload = ObjectDragSelection.payload(
            pressed: loner, selection: rows, object: \.object)
        XCTAssertEqual(payload.count, 1)
        XCTAssertTrue(payload[0] === loner)
    }

    /// A mixed selection drags its draggable members instead of nothing — but
    /// the pressed row is carried regardless, since the caller already decided
    /// it can be dragged.
    func testUndraggableMembersAreDroppedFromThePayload() {
        let pressed = Row(object("a"))
        let stuck = Row(object("b", capabilities: [.open]))
        let payload = ObjectDragSelection.payload(
            pressed: pressed, selection: [pressed, stuck], object: \.object)
        XCTAssertEqual(payload.map { $0.object.title }, ["a"])
    }

    func testASingleSelectedRowIsUnchanged() {
        let row = Row(object("a"))
        let payload = ObjectDragSelection.payload(
            pressed: row, selection: [row], object: \.object)
        XCTAssertEqual(payload.map { $0.object.title }, ["a"])
    }

    // MARK: - ObjectDragPasteboard

    private func pasteboard(
        _ uris: [String], type: NSPasteboard.PasteboardType
    ) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(rawValue: "org.wps.test.\(UUID())"))
        pasteboard.clearContents()
        pasteboard.writeObjects(uris.map { uri in
            let item = NSPasteboardItem()
            item.setString(uri, forType: type)
            return item
        })
        return pasteboard
    }

    /// `NSPasteboard.string(forType:)` reads only the first item, which is what
    /// made a multi-message drop tag exactly one message.
    func testEveryPasteboardItemIsRead() {
        let type = WPSPasteboardType.objectURI
        let board = pasteboard(["test://a", "test://b", "test://c"], type: type)
        XCTAssertEqual(
            ObjectDragPasteboard.uris(from: board, type: type).map(\.rawValue),
            ["test://a", "test://b", "test://c"],
            "order matters: the destination proposes on the first (pressed) object")
        XCTAssertEqual(board.string(forType: type), "test://a")
    }

    func testAPasteboardWithoutObjectURIsYieldsNothing() {
        let board = pasteboard(["test://a"], type: .string)
        XCTAssertTrue(ObjectDragPasteboard.uris(from: board, type: WPSPasteboardType.objectURI).isEmpty)
    }
}
