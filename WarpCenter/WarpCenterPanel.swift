import AppKit

/// The clickable strip itself: the Warp logo, a left click that asks for the
/// menu, and a right click that asks for the quit menu.
///
/// Drawn directly rather than hosted in an `NSImageView` so there is no
/// subview to intercept the click. `acceptsFirstMouse` is the load-bearing
/// override — the panel is non-activating, so without it the first click on an
/// inactive app is swallowed as an activation click and the menu never opens.
final class WarpCenterButtonView: NSView {
    var onLeftClick: (() -> Void)?
    var onRightClick: ((NSEvent) -> Void)?

    private let image: NSImage

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(
            in: bounds, from: .zero, operation: .copy, fraction: 1,
            respectFlipped: true, hints: nil)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { onLeftClick?() }

    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }
}

/// What the right-click menu's one live item does. Injected because the two
/// hosts differ and the panel must know neither (`00-Basics.md §12.3`):
/// standalone the app *is* the strip, so the item quits it (`LSUIElement`, no
/// other quit path); hosted inside WPS the strip is one of the shell's windows,
/// so it hides instead — terminating the shell from its own furniture would be
/// a trap.
@MainActor
struct WarpCenterCommand {
    var title: String
    var action: () -> Void
}

/// Owns the floating panel in the lower-left corner, the hot corner that reveals
/// it (`00-Basics.md §3.6`), and the two menus.
@MainActor
final class WarpCenterPanelController {
    /// Used when the menu bar is auto-hidden and its height measures zero.
    private static let fallbackButtonHeight = CGFloat(24)

    private let dataSource: any WarpCenterDataSource
    private let command: WarpCenterCommand
    private let panel: NSPanel
    private let buttonView: WarpCenterButtonView
    private let imageAspect: CGFloat
    private let menu = WarpCenterMenuController()
    /// Held so a hide/show cycle cannot register a second observer for the same
    /// notification. Load-bearing now that the hot corner re-enters `show()` on
    /// **every reveal** (`§3.6`) rather than once at startup — without the guard
    /// the observers would accumulate one per push.
    private var screenObserver: (any NSObjectProtocol)?

    /// The hot corner (`00-Basics.md §3.6`). Lazy because its four closures
    /// close over `self`; nothing touches it until the strip is armed, and the
    /// two hosts arm it at startup.
    private lazy var revealer = WarpCenterRevealController(
        reveal: { [weak self] in self?.show() },
        conceal: { [weak self] in self?.hide() },
        stripFrame: { [weak self] in
            guard let self, self.panel.isVisible else { return nil }
            return self.panel.frame
        },
        isMenuOpen: { [weak self] in self?.menu.isOpen == true })

    init(
        dataSource: any WarpCenterDataSource,
        image: NSImage,
        command: WarpCenterCommand
    ) {
        self.dataSource = dataSource
        self.command = command
        imageAspect = image.size.height > 0 ? image.size.width / image.size.height : 3
        buttonView = WarpCenterButtonView(image: image)
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.isOpaque = true
        panel.hasShadow = true
        panel.contentView = buttonView

        buttonView.onLeftClick = { [weak self] in self?.showDesktopMenu() }
        buttonView.onRightClick = { [weak self] event in self?.showCommandMenu(with: event) }
    }

    var isVisible: Bool { panel.isVisible }

    /// Whether the corner is listening. This — not `isVisible` — is what the
    /// **View ▸ WarpCenter** master switch reflects (`§15.4`): with the hot
    /// corner armed the strip is off screen almost all of the time, so a
    /// checkmark tracking visibility would spend its life unchecked.
    var isArmed: Bool { revealer.isArmed }

    /// Turns the feature on: the corner starts listening, and the strip appears
    /// when the pointer is pushed into it. Does **not** show the strip.
    func arm() {
        revealer.arm()
    }

    /// Turns the feature off entirely — the corner stops listening and the
    /// strip goes away if it happens to be up.
    func disarm() {
        revealer.disarm()
    }

    /// The host reports one container's contents changed (`§16`); an open
    /// cascade level showing that container re-reads in place. A no-op while no
    /// menu is open, which is almost always — the hosted funnel calls this on
    /// every change in the workspace. The standalone host never calls it.
    func containerContentsChanged(key: String) {
        menu.containerContentsChanged(key: key)
    }

    func show() {
        positionOnScreen()
        panel.orderFrontRegardless()
        // Told on every route in, not just the corner's own: the strip is also
        // shown by `arm()`-then-push and hidden by the right-click item, and a
        // watch that disagreed with what is on screen would either leak a timer
        // or strand the strip.
        revealer.stripVisibilityChanged(isVisible: true)
        // A resolution change, a second display, or the Dock moving to the
        // bottom all invalidate the corner we computed — without this the
        // strip is left floating in the middle of nowhere.
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.positionOnScreen() }
        }
    }

    /// Takes the strip away, popup included — the open menu belongs to the strip
    /// and would otherwise be left floating behind it.
    ///
    /// With the corner armed this is a **nudge, not an off switch**: the next
    /// push brings the strip back. Turning the feature off is `disarm()`, which
    /// hosted is the View-menu item.
    func hide() {
        menu.dismiss()
        panel.orderOut(nil)
        revealer.stripVisibilityChanged(isVisible: false)
    }

    /// Bottom-left of the primary screen's **visible** frame, so a bottom Dock
    /// pushes the strip above it rather than under it; height = the live
    /// menu-bar height (`00-Basics.md §3.1`).
    private func positionOnScreen() {
        guard let screen = NSScreen.screens.first else { return }
        let measured = screen.frame.maxY - screen.visibleFrame.maxY
        let height = measured > 0 ? measured : Self.fallbackButtonHeight
        panel.setFrame(
            NSRect(
                x: screen.visibleFrame.minX,
                y: screen.visibleFrame.minY,
                width: (height * imageAspect).rounded(),
                height: height),
            display: true)
    }

    // MARK: - Menus

    /// Rebuilt from a fresh read on every click — no caching, so a file added
    /// to the desktop shows up the next time the menu opens. A click while it
    /// is open toggles it shut instead (the open menu's own monitor swallows
    /// that click, so this handler never runs for it).
    private func showDesktopMenu() {
        guard !menu.isOpen else { return menu.dismiss() }
        Task { @MainActor in
            let rows = WarpCenterMenuRow.rows(from: await self.dataSource.desktopEntries())
            self.menu.present(rows: rows, above: self.panel)
        }
    }

    /// The one place an `NSMenu` is still right: this is a system affordance,
    /// not part of the WarpCenter's look.
    private func showCommandMenu(with event: NSEvent) {
        menu.dismiss()
        let commandMenu = NSMenu()
        commandMenu.autoenablesItems = false
        let caption = NSMenuItem(
            title: "WarpCenter (prototype)", action: nil, keyEquivalent: "")
        caption.isEnabled = false
        commandMenu.addItem(caption)
        commandMenu.addItem(.separator())
        // The action is a closure on the injected command, so the item targets
        // this controller rather than `NSApp` — the panel knows what the item is
        // called and nothing about what it does (`00-Basics.md §12.3`).
        let item = NSMenuItem(
            title: command.title, action: #selector(performCommand), keyEquivalent: "")
        item.target = self
        item.isEnabled = true
        commandMenu.addItem(item)
        commandMenu.popUp(
            positioning: nil, at: NSPoint(x: 0, y: buttonView.bounds.maxY), in: buttonView)
    }

    @objc private func performCommand() {
        command.action()
    }
}
