import AppKit

/// The hot corner's arithmetic (`00-Basics.md §3.6`), kept pure so it is
/// unit-tested rather than owner-verified — the same split the rest of this
/// component uses for `WarpCenterRowAction` and `WarpCenterSubmenuGeometry`
/// (`§4.4`). Everything here is a function of rectangles and a pointer; the
/// windows and the timers live in `WarpCenterRevealController`.
enum WarpCenterRevealRules {
    /// The trigger square's side. Deliberately tiny: this is a **real** corner
    /// push, and every point of it is a point where a click is swallowed
    /// (`§15.2`) — the price of an event-driven trigger rather than a poll.
    static let triggerSide = CGFloat(6)

    /// How long the pointer must stay in the corner before the strip appears.
    /// Short enough not to feel like a wait, long enough that sweeping down to
    /// the Dock does not flash the strip.
    static let dwell = TimeInterval(0.2)

    /// How often a **revealed** strip re-checks the pointer, and how long the
    /// pointer must be away before it goes. This timer exists only while the
    /// strip is on screen, which is the whole reason the reveal side could stay
    /// event-driven: see `§15.3` for why the exit cannot be a tracking area.
    static let watchInterval = TimeInterval(0.25)
    static let lingerBeforeHiding = TimeInterval(0.5)

    /// The trigger, anchored at the screen's **physical** bottom-left corner
    /// (`frame`, not `visibleFrame`): that is where the pointer pins when you
    /// push, Dock or no Dock. The strip itself still lands on `visibleFrame`, so
    /// with a bottom Dock the two are not the same point — `keepAliveRegion`
    /// is what bridges them.
    static func triggerFrame(screenFrame: NSRect) -> NSRect {
        NSRect(
            x: screenFrame.minX, y: screenFrame.minY,
            width: triggerSide, height: triggerSide)
    }

    /// Where the pointer may be without the strip going away: the bounding box
    /// of the corner you pushed and the strip that appeared.
    ///
    /// **The union, not either rectangle**, and that is the whole trick. With a
    /// bottom Dock the strip sits above the Dock while the pointer is pinned in
    /// the corner *below* it, so the pointer is in neither rectangle for the
    /// whole trip up to the strip. The bounding box covers that corridor. With
    /// no Dock the trigger is inside the strip and this degenerates to the
    /// strip's own frame.
    static func keepAliveRegion(strip: NSRect, trigger: NSRect) -> NSRect {
        strip.union(trigger)
    }

    /// Confirmation after the dwell: the pointer entered the corner and is
    /// **still there**. A pointer that has already left mid-dwell must not
    /// reveal anything.
    static func shouldReveal(pointer: NSPoint, trigger: NSRect) -> Bool {
        trigger.contains(pointer)
    }

    /// One tick of the revealed strip's watch.
    ///
    /// `outsideFor` is accumulated by the caller in `watchInterval` steps rather
    /// than read off a clock — the decision stays a pure function of its
    /// arguments, and timer coalescing can only make it conservative.
    ///
    /// **An open menu is never interrupted.** A cascade flies right and up, far
    /// from the strip, and the strip's `hide()` dismisses the menu — so hiding
    /// on a pointer that has merely travelled into a submenu would tear the
    /// cascade down mid-use (`§15.3`).
    static func shouldHide(
        pointer: NSPoint, keepAlive: NSRect, isMenuOpen: Bool, outsideFor: TimeInterval
    ) -> Bool {
        guard !isMenuOpen else { return false }
        guard !keepAlive.contains(pointer) else { return false }
        return outsideFor >= lingerBeforeHiding
    }
}

/// The invisible trigger sitting in the corner. It reports the pointer arriving
/// and leaving, and treats a click as an immediate reveal — the click has to be
/// swallowed either way (`§15.2`), so it may as well do the thing the pointer
/// came for.
final class WarpCenterTriggerView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        // `.activeAlways`, for the reason the menu's tracking has it: WPS is
        // very often not the active app when you reach for the corner, and a
        // trigger that only worked while the shell was frontmost would be
        // useless.
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }

    override func mouseExited(with event: NSEvent) { onExit?() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { onEnter?() }
}

/// Owns the corner: the invisible trigger panel, the dwell before revealing, and
/// the watch that takes the strip away again (`00-Basics.md §3.6`).
///
/// It knows nothing about the strip beyond four injected closures, the same way
/// the panel knows nothing about its two hosts — so this is testable in
/// principle and, more usefully, cannot grow a dependency on the shell.
@MainActor
final class WarpCenterRevealController {
    private let panel: NSPanel
    private let triggerView = WarpCenterTriggerView()

    private let reveal: () -> Void
    private let conceal: () -> Void
    /// The strip's frame while it is on screen, nil while it is not.
    private let stripFrame: () -> NSRect?
    /// True while the cascade is open, which suspends hiding entirely.
    private let isMenuOpen: () -> Bool

    private var dwellTimer: Timer?
    private var watchTimer: Timer?
    private var outsideFor = TimeInterval(0)
    private var screenObserver: (any NSObjectProtocol)?

    private(set) var isArmed = false

    init(
        reveal: @escaping () -> Void,
        conceal: @escaping () -> Void,
        stripFrame: @escaping () -> NSRect?,
        isMenuOpen: @escaping () -> Bool
    ) {
        self.reveal = reveal
        self.conceal = conceal
        self.stripFrame = stripFrame
        self.isMenuOpen = isMenuOpen
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isFloatingPanel = true
        // One below the strip, so where the two overlap — which is *always*,
        // when there is no Dock to separate them — the strip wins the click and
        // the trigger cannot eat the gesture that opens the menu. Still above
        // the Dock's own level (20), or a bottom Dock would cover the corner
        // and the pinned pointer would never arrive.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.hasShadow = false
        panel.isOpaque = false
        // **Not `.clear`.** The window server hit-tests a non-opaque window
        // against its alpha channel, so a fully transparent panel receives no
        // mouse events at all and the tracking area never fires. 1% black is
        // invisible on screen and solid to the event system (`LEARNINGS.md`).
        panel.backgroundColor = NSColor(white: 0, alpha: 0.01)
        panel.contentView = triggerView

        triggerView.onEnter = { [weak self] in self?.pointerEnteredCorner() }
        triggerView.onExit = { [weak self] in self?.cancelDwell() }
    }

    // MARK: - Arming

    /// Turns the corner on. The strip is **not** shown — that is the whole
    /// point; it appears when the corner is pushed.
    func arm() {
        guard !isArmed else { return }
        isArmed = true
        positionTrigger()
        panel.orderFrontRegardless()
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.positionTrigger() }
            }
        }
        // Arming with the pointer already parked in the corner produces no
        // `mouseEntered` — the window appeared under it rather than the other
        // way round — so the corner would be dead until the pointer left and
        // came back.
        if WarpCenterRevealRules.shouldReveal(
            pointer: NSEvent.mouseLocation, trigger: panel.frame) {
            pointerEnteredCorner()
        }
    }

    /// Turns the feature off: the corner stops listening and the strip goes
    /// away if it is up.
    func disarm() {
        guard isArmed else { return }
        isArmed = false
        cancelDwell()
        stopWatching()
        panel.orderOut(nil)
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        conceal()
    }

    /// Told by the panel controller whenever the strip goes on or off screen —
    /// by the corner, by the right-click Hide, or by the master switch — so the
    /// watch cannot drift out of step with what is actually visible.
    func stripVisibilityChanged(isVisible: Bool) {
        if isVisible { startWatching() } else { stopWatching() }
    }

    private func positionTrigger() {
        guard let screen = NSScreen.screens.first else { return }
        panel.setFrame(
            WarpCenterRevealRules.triggerFrame(screenFrame: screen.frame), display: false)
    }

    // MARK: - Revealing

    private func pointerEnteredCorner() {
        guard isArmed, stripFrame() == nil else { return }
        cancelDwell()
        dwellTimer = scheduled(after: WarpCenterRevealRules.dwell, repeats: false) { [weak self] in
            self?.dwellElapsed()
        }
    }

    private func dwellElapsed() {
        cancelDwell()
        guard isArmed,
              WarpCenterRevealRules.shouldReveal(
                pointer: NSEvent.mouseLocation, trigger: panel.frame)
        else { return }
        reveal()
    }

    private func cancelDwell() {
        dwellTimer?.invalidate()
        dwellTimer = nil
    }

    // MARK: - Hiding

    private func startWatching() {
        guard watchTimer == nil else { return }
        outsideFor = 0
        watchTimer = scheduled(
            after: WarpCenterRevealRules.watchInterval, repeats: true
        ) { [weak self] in
            self?.watchTick()
        }
    }

    private func stopWatching() {
        watchTimer?.invalidate()
        watchTimer = nil
        outsideFor = 0
    }

    private func watchTick() {
        guard isArmed, let strip = stripFrame() else { return stopWatching() }
        let keepAlive = WarpCenterRevealRules.keepAliveRegion(
            strip: strip, trigger: panel.frame)
        let pointer = NSEvent.mouseLocation
        if keepAlive.contains(pointer) {
            outsideFor = 0
        } else {
            outsideFor += WarpCenterRevealRules.watchInterval
        }
        if WarpCenterRevealRules.shouldHide(
            pointer: pointer, keepAlive: keepAlive,
            isMenuOpen: isMenuOpen(), outsideFor: outsideFor) {
            conceal()
        }
    }

    // MARK: - Timers

    /// **`.common`, not the default mode.** A timer on the default mode stops
    /// firing while an `NSMenu` is tracking or a window is being dragged, which
    /// is exactly when the right-click menu is up and the watch must keep
    /// running.
    private func scheduled(
        after interval: TimeInterval, repeats: Bool, _ body: @escaping @MainActor () -> Void
    ) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            MainActor.assumeIsolated { body() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
}
