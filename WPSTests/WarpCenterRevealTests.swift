import AppKit
import XCTest

/// The hot corner's testable half (`WarpCenter/00-Basics.md §15.5`): where the
/// trigger sits, what counts as still using the strip, and when a revealed strip
/// is allowed to go away.
///
/// The trigger panel, the tracking area and the two timers are the part
/// `VERIFY.md` covers — they are AppKit and a live pointer. What is here is the
/// arithmetic, and it is worth pinning because two of these rules are invisible
/// until someone has a Dock: the trigger is anchored on the **physical** corner
/// while the strip lands on the **visible** frame, and the region that keeps the
/// strip alive has to span the gap between them.
final class WarpCenterRevealTests: XCTestCase {
    /// A screen with a 45 pt Dock along the bottom, so `frame` and `visibleFrame`
    /// genuinely disagree — the case the rules exist for.
    private let screenFrame = NSRect(x: 0, y: 0, width: 1000, height: 800)
    private let dockHeight = CGFloat(45)

    private var side: CGFloat { WarpCenterRevealRules.triggerSide }

    /// Where `WarpCenterPanelController.positionOnScreen` puts the strip: the
    /// bottom-left of the *visible* frame, above the Dock.
    private func strip(aboveDock: Bool) -> NSRect {
        NSRect(
            x: 0, y: aboveDock ? dockHeight : 0,
            width: 71, height: 24)
    }

    // MARK: - The trigger

    /// **The physical corner, not the visible one.** That is where the pointer
    /// pins when you push it into the corner; a trigger sitting above a Dock
    /// would never be reached by a real push.
    func testTriggerSitsOnThePhysicalScreenCorner() {
        let trigger = WarpCenterRevealRules.triggerFrame(screenFrame: screenFrame)
        XCTAssertEqual(trigger.origin, NSPoint(x: 0, y: 0))
        XCTAssertEqual(trigger.size, NSSize(width: side, height: side))
    }

    /// A secondary display's origin is not zero, and the corner has to follow it.
    func testTriggerFollowsAScreenWhoseOriginIsNotZero() {
        let trigger = WarpCenterRevealRules.triggerFrame(
            screenFrame: NSRect(x: -1440, y: -200, width: 1440, height: 900))
        XCTAssertEqual(trigger.origin, NSPoint(x: -1440, y: -200))
    }

    /// The pinned pointer sits exactly on the corner, so the boundary case *is*
    /// the normal case.
    func testPointerPinnedExactlyInTheCornerReveals() {
        let trigger = WarpCenterRevealRules.triggerFrame(screenFrame: screenFrame)
        XCTAssertTrue(
            WarpCenterRevealRules.shouldReveal(pointer: NSPoint(x: 0, y: 0), trigger: trigger))
    }

    /// A pointer that has already left mid-dwell must not reveal anything —
    /// otherwise sweeping the pointer across the corner on the way somewhere else
    /// flashes the strip a fifth of a second later.
    func testPointerThatLeftDuringTheDwellDoesNotReveal() {
        let trigger = WarpCenterRevealRules.triggerFrame(screenFrame: screenFrame)
        XCTAssertFalse(
            WarpCenterRevealRules.shouldReveal(pointer: NSPoint(x: 40, y: 40), trigger: trigger))
    }

    // MARK: - The keep-alive region

    /// With a Dock, the pointer is pinned *below* the strip and in neither
    /// rectangle for the whole trip up to it. The union is what covers that
    /// corridor — without it the strip hides in the owner's face while they
    /// travel to it.
    func testKeepAliveSpansTheCorridorBetweenCornerAndStripOverADock() {
        let trigger = WarpCenterRevealRules.triggerFrame(screenFrame: screenFrame)
        let region = WarpCenterRevealRules.keepAliveRegion(
            strip: strip(aboveDock: true), trigger: trigger)
        XCTAssertEqual(region, NSRect(x: 0, y: 0, width: 71, height: dockHeight + 24))
        // Halfway up the Dock band, heading for the strip.
        XCTAssertTrue(region.contains(NSPoint(x: 20, y: 22)))
    }

    /// With no Dock the trigger is inside the strip, and the rule has to
    /// degenerate to exactly the strip rather than growing some margin of its own.
    func testKeepAliveWithNoDockIsJustTheStrip() {
        let trigger = WarpCenterRevealRules.triggerFrame(screenFrame: screenFrame)
        let strip = strip(aboveDock: false)
        XCTAssertEqual(
            WarpCenterRevealRules.keepAliveRegion(strip: strip, trigger: trigger), strip)
    }

    /// Above the strip is *outside*: the corridor runs from the corner up to the
    /// strip and stops there.
    func testKeepAliveDoesNotExtendAboveTheStrip() {
        let trigger = WarpCenterRevealRules.triggerFrame(screenFrame: screenFrame)
        let region = WarpCenterRevealRules.keepAliveRegion(
            strip: strip(aboveDock: true), trigger: trigger)
        XCTAssertFalse(region.contains(NSPoint(x: 20, y: dockHeight + 25)))
    }

    // MARK: - Hiding

    private func keepAlive() -> NSRect {
        WarpCenterRevealRules.keepAliveRegion(
            strip: strip(aboveDock: true),
            trigger: WarpCenterRevealRules.triggerFrame(screenFrame: screenFrame))
    }

    private let away = NSPoint(x: 500, y: 400)

    func testStripHidesOnceThePointerHasBeenAwayLongEnough() {
        XCTAssertTrue(WarpCenterRevealRules.shouldHide(
            pointer: away, keepAlive: keepAlive(), isMenuOpen: false,
            outsideFor: WarpCenterRevealRules.lingerBeforeHiding))
    }

    /// The grace period: brushing off the edge and coming straight back must not
    /// cost the strip.
    func testStripStaysWhileThePointerHasOnlyJustLeft() {
        XCTAssertFalse(WarpCenterRevealRules.shouldHide(
            pointer: away, keepAlive: keepAlive(), isMenuOpen: false,
            outsideFor: WarpCenterRevealRules.lingerBeforeHiding / 2))
    }

    func testStripStaysWhileThePointerIsStillOnIt() {
        XCTAssertFalse(WarpCenterRevealRules.shouldHide(
            pointer: NSPoint(x: 20, y: dockHeight + 10), keepAlive: keepAlive(),
            isMenuOpen: false, outsideFor: 10))
    }

    /// **The rule that matters most.** A cascade flies right and up, far from the
    /// strip, so by the time the owner is three levels deep the pointer has been
    /// "away" for a long time — and `hide()` dismisses the menu. Hiding here would
    /// tear the cascade down mid-use.
    func testAnOpenMenuSuspendsHidingNoMatterHowLongThePointerHasBeenAway() {
        XCTAssertFalse(WarpCenterRevealRules.shouldHide(
            pointer: away, keepAlive: keepAlive(), isMenuOpen: true, outsideFor: 60))
    }

    /// And it resumes the moment the menu closes, without the pointer having to
    /// come back and leave again to re-arm anything.
    func testHidingResumesAsSoonAsTheMenuCloses() {
        XCTAssertTrue(WarpCenterRevealRules.shouldHide(
            pointer: away, keepAlive: keepAlive(), isMenuOpen: false, outsideFor: 60))
    }

    // MARK: - Constants

    /// Not decoration: a zero dwell makes the corner fire on a passing sweep, and
    /// a linger shorter than one watch tick can never be observed, so the strip
    /// would hide on the first tick after the pointer left.
    func testTimingsAreCoherent() {
        XCTAssertGreaterThan(WarpCenterRevealRules.dwell, 0)
        XCTAssertGreaterThan(WarpCenterRevealRules.watchInterval, 0)
        XCTAssertGreaterThanOrEqual(
            WarpCenterRevealRules.lingerBeforeHiding, WarpCenterRevealRules.watchInterval)
    }
}
