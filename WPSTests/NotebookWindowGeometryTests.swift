import CoreGraphics
import Foundation
import XCTest
@testable import WPSKit

/// Where a properties notebook opens (`09-properties-notebook.md §12`,
/// ADR-0140). `NotebookWindowController` lives in the app target and is not
/// compiled into this bundle, so the placement rule it applies lives in
/// `NotebookWindowGeometry` and is exercised directly here.
final class NotebookWindowGeometryTests: XCTestCase {
    func testASavedFrameIsRestoredExactly() {
        let saved = CGRect(x: 812, y: 96, width: 900, height: 640)
        XCTAssertEqual(NotebookWindowGeometry.frame(saved: saved, cascadeStep: 0), saved)
    }

    /// The cascade must never apply to a saved frame: it would walk the window
    /// a little further down-right on every single open.
    func testASavedFrameIsNeverCascaded() {
        let saved = CGRect(x: 300, y: 300, width: 700, height: 500)
        for step in 0..<20 {
            XCTAssertEqual(
                NotebookWindowGeometry.frame(saved: saved, cascadeStep: step), saved)
        }
    }

    /// The ADR-0138 lesson applied to the notebook: `minSize` only guards user
    /// resizing, so a frame persisted while a layout bug collapsed the window
    /// would otherwise restore collapsed forever. The origin is left alone.
    func testACollapsedSavedFrameIsHealedToTheMinimumSize() {
        let healed = NotebookWindowGeometry.frame(
            saved: CGRect(x: 140, y: 60, width: 300, height: 22), cascadeStep: 0)
        XCTAssertEqual(healed.origin, CGPoint(x: 140, y: 60))
        XCTAssertEqual(healed.size, NotebookWindowGeometry.minimumSize)

        // Only the deficient dimension is grown.
        let tall = NotebookWindowGeometry.frame(
            saved: CGRect(x: 0, y: 0, width: 320, height: 900), cascadeStep: 0)
        XCTAssertEqual(tall.width, NotebookWindowGeometry.minimumSize.width)
        XCTAssertEqual(tall.height, 900)
    }

    func testNoSavedFrameOpensAtTheDefaultSize() {
        let frame = NotebookWindowGeometry.frame(saved: nil, cascadeStep: 0)
        XCTAssertEqual(frame.origin, NotebookWindowGeometry.defaultOrigin)
        XCTAssertEqual(frame.size, NotebookWindowGeometry.defaultSize)
    }

    func testDefaultedNotebooksCascadeAndWrap() {
        let first = NotebookWindowGeometry.frame(saved: nil, cascadeStep: 0)
        let second = NotebookWindowGeometry.frame(saved: nil, cascadeStep: 1)
        XCTAssertEqual(
            second.origin,
            CGPoint(
                x: first.minX + NotebookWindowGeometry.cascadeStride,
                y: first.minY - NotebookWindowGeometry.cascadeStride))
        XCTAssertEqual(second.size, NotebookWindowGeometry.defaultSize)

        // The offset returns to zero rather than marching off the screen.
        XCTAssertEqual(
            NotebookWindowGeometry.frame(
                saved: nil, cascadeStep: NotebookWindowGeometry.cascadeSlots),
            first)
    }
}
