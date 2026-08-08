import AppKit
import Foundation
import WPSKit

/// What a window's panel is currently pointed at (`42 §8.3`). The distinction
/// between "nothing selected" and "this object cannot be read" is the panel's to
/// make; the engine only ever sees a subject.
enum DetectionTarget {
    case none
    case unsupported
    case subject(DetectionSubject)
}

/// The right-hand strip beside the reading pane (`42 §8`). Always visible in
/// split-pane mode, and always says what it is doing: negative outcomes are the
/// point in phase one, so nothing here auto-hides.
@MainActor
final class DetectionPanelView: NSView {
    static let defaultWidth: CGFloat = 240
    static let minimumWidth: CGFloat = 150

    /// The first **action** on a detection card (`43 §9.1`), which is what amends
    /// plan 42's decision 6. Present only on a card whose event carries at least
    /// one slot; cards themselves stay inert.
    var onCheckAvailability: ((DetectionCard) -> Void)?
    /// Card views are rebuilt on every `apply`, so the button carries an index
    /// into this list rather than a captured card.
    private var buttonCards: [DetectionCard] = []

    private let title = NSTextField(labelWithString: "Detected")
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let content = NSStackView()
    private let scroll = NSScrollView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 0
        status.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.distribution = .fill
        content.translatesAutoresizingMaskIntoConstraints = false

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // Flipped, or a document shorter than the clip view is parked at the
        // *bottom* of it — AppKit's default bottom-left origin.
        let document = DetectionFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        scroll.documentView = document

        addSubview(title)
        addSubview(spinner)
        addSubview(separator)
        addSubview(status)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            spinner.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            spinner.leadingAnchor.constraint(
                greaterThanOrEqualTo: title.trailingAnchor, constant: 6),
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            spinner.widthAnchor.constraint(equalToConstant: 12),
            spinner.heightAnchor.constraint(equalToConstant: 12),
            separator.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            status.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -10),
            // **Equal**, so the document view's height *is* the card stack's
            // height — with an inequality nothing determines it and the scroll
            // view has nothing to scroll (the `TagRulesNotebookPage` pattern).
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -10),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func apply(_ state: DetectionState) {
        status.stringValue = DetectionPanelText.status(for: state)
        let checking: Bool
        if case .checking = state { checking = true } else { checking = false }
        spinner.isHidden = !checking
        if checking { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        for view in content.arrangedSubviews {
            content.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        buttonCards.removeAll()
        let outcome: DetectionOutcome?
        switch state {
        case .checking(let progress): outcome = progress.outcome
        case .done(let done): outcome = done
        default: outcome = nil
        }
        guard let outcome else { return }
        for card in outcome.cards { add(cardView(for: card)) }
        // Attributable silence (`42 §8.2`): a rule that found nothing, or broke,
        // says so. Phase one is about observing rule behavior.
        for rule in outcome.rules {
            switch rule.result {
            case .detected: continue
            case .none: add(noteView(text: "\(rule.ruleName) — none", detail: nil))
            case .failed(let reason):
                add(noteView(text: "\(rule.ruleName) — rule failed", detail: reason))
            }
        }
    }

    private func add(_ view: NSView) {
        content.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }

    /// A card is a plain view, not an `NSBox`: `NSBox` does not reliably take its
    /// height from a custom content view's constraints (the `TagRulesNotebookPage`
    /// lesson), and a plain view with its subview pinned on four edges has
    /// exactly one possible height.
    private func cardView(for card: DetectionCard) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        container.layer?.borderColor = NSColor.separatorColor.cgColor
        container.layer?.borderWidth = 1
        container.layer?.cornerRadius = 6

        let symbol = NSImageView()
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.image = DetectionPanelView.symbolImage(named: card.symbolName)
        symbol.contentTintColor = .controlAccentColor
        symbol.imageScaling = .scaleProportionallyUpOrDown
        symbol.toolTip = card.ruleName

        let headline = NSTextField(wrappingLabelWithString: card.title)
        headline.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        headline.maximumNumberOfLines = 0
        headline.translatesAutoresizingMaskIntoConstraints = false

        let rows = NSStackView(views: [headline])
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 3
        rows.distribution = .fill
        rows.translatesAutoresizingMaskIntoConstraints = false
        if !card.detail.isEmpty {
            let detail = NSTextField(wrappingLabelWithString: card.detail)
            detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            detail.textColor = .secondaryLabelColor
            detail.maximumNumberOfLines = 0
            detail.translatesAutoresizingMaskIntoConstraints = false
            rows.addArrangedSubview(detail)
            detail.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        headline.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true

        container.addSubview(symbol)
        container.addSubview(rows)
        var constraints = [
            symbol.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            symbol.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            symbol.widthAnchor.constraint(equalToConstant: 16),
            symbol.heightAnchor.constraint(equalToConstant: 16),
            rows.topAnchor.constraint(equalTo: container.topAnchor, constant: 7),
            rows.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: 7),
            rows.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ]
        // The slot gate (`43 §9.1`): a card with slots — resolved or not — grows
        // the button, because an all-unresolved card opens a window that says
        // *why* nothing could be checked, which beats a missing button.
        if card.slots.isEmpty {
            constraints.append(
                rows.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8))
        } else {
            let check = NSButton(
                image: DetectionPanelView.symbolImage(named: "calendar.badge.clock")
                    ?? NSImage(),
                target: self, action: #selector(checkAvailability(_:)))
            check.bezelStyle = .rounded
            check.controlSize = .small
            check.imagePosition = .imageOnly
            check.toolTip = "Check availability…"
            check.setAccessibilityLabel("Check availability")
            check.tag = buttonCards.count
            check.translatesAutoresizingMaskIntoConstraints = false
            buttonCards.append(card)
            container.addSubview(check)
            constraints += [
                check.topAnchor.constraint(equalTo: container.topAnchor, constant: 5),
                check.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
                rows.trailingAnchor.constraint(equalTo: check.leadingAnchor, constant: -6),
            ]
        }
        NSLayoutConstraint.activate(constraints)
        return container
    }

    @objc private func checkAvailability(_ sender: NSButton) {
        guard buttonCards.indices.contains(sender.tag) else { return }
        onCheckAvailability?(buttonCards[sender.tag])
    }

    private func noteView(text: String, detail: String?) -> NSView {
        let line = NSTextField(wrappingLabelWithString: text)
        line.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        line.textColor = .tertiaryLabelColor
        line.maximumNumberOfLines = 0
        line.translatesAutoresizingMaskIntoConstraints = false
        guard let detail, !detail.isEmpty else { return line }
        line.toolTip = detail
        let reason = NSTextField(
            wrappingLabelWithString: DetectionContract.cap(detail, to: 300))
        reason.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        reason.textColor = .tertiaryLabelColor
        reason.maximumNumberOfLines = 0
        reason.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: [line, reason])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        reason.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    /// A rule's symbol is user-typed, so an unknown name is ordinary input, not
    /// an error: it falls back to a generic glyph.
    static func symbolImage(named name: String) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(
            pointSize: 13, weight: .regular)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        return image?.withSymbolConfiguration(configuration)
    }
}

/// A scroll view's document view must be flipped for content to grow downward
/// from the top. `nonisolated` for the reason ADR-0121 records: AppKit polls
/// `isFlipped` from a dispatch worker while converting a multi-item drag's
/// frames up the ancestor chain, and a `@MainActor` override traps there.
private final class DetectionFlippedView: NSView {
    override nonisolated var isFlipped: Bool { true }
}

/// Owns one window's panel: what it is pointed at, and the engine publications
/// it is allowed to paint.
@MainActor
final class DetectionPanelController: NSObject, DetectionEngineObserver, NSSplitViewDelegate {
    let view: DetectionPanelView
    /// Reports the panel's width whenever the divider settles, so the window can
    /// persist it. Zero means the owner collapsed the panel.
    var onPanelWidthChanged: ((CGFloat) -> Void)?
    /// A slot-bearing card's button was clicked: the card plus the title of the
    /// object it was found in, which is all the Scheduling Window's header needs
    /// (`43 §9.1`).
    var onCheckAvailability: ((DetectionCard, String?) -> Void)?
    private let engine: DetectionEngine
    /// The displayed object's title, kept beside `shownURI` so the window's
    /// subheading names the message the card came from.
    private var shownTitle: String?
    /// The URI this panel is showing. A pass that completes after the owner has
    /// moved on must still cache, but must never paint the wrong message's cards
    /// — the `shownURI` guard from `IMAPPaneController.resolveAddressPills`.
    private var shownURI: ObjectURI?
    /// Guards the re-entrant `setPosition` inside `splitViewDidResizeSubviews`.
    private var isHealingSplit = false

    init(engine: DetectionEngine) {
        self.engine = engine
        view = DetectionPanelView()
        super.init()
        engine.addObserver(self)
        view.onCheckAvailability = { [weak self] card in
            guard let self else { return }
            onCheckAvailability?(card, shownTitle)
        }
        view.apply(.noSelection)
    }

    func show(_ target: DetectionTarget, objectTitle: String? = nil) {
        shownTitle = objectTitle
        switch target {
        case .none:
            shownURI = nil
            view.apply(.noSelection)
        case .unsupported:
            shownURI = nil
            view.apply(.unsupported)
        case .subject(let subject):
            shownURI = subject.uri
            // Paint whatever is already known (a cache hit repaints instantly),
            // then ask; `detect` publishes its own first state synchronously.
            if let state = engine.state(for: subject.uri) { view.apply(state) }
            engine.detect(subject)
        }
    }

    func detectionEngine(_ engine: DetectionEngine, didUpdateStateFor uri: ObjectURI) {
        guard uri == shownURI, let state = engine.state(for: uri) else { return }
        view.apply(state)
    }

    // MARK: - NSSplitViewDelegate

    /// A `.thin` divider draws as a hairline, and AppKit's grab area is the drawn
    /// rect — about a point wide, which is why the divider felt fixed. Widening
    /// the *effective* rect to 5 pt each side makes it comfortably draggable
    /// without changing how it looks (`42 §14.3`).
    func splitView(
        _ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
        forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int
    ) -> NSRect {
        drawnRect.insetBy(dx: -5, dy: 0)
    }

    /// The reading pane keeps a usable minimum, and so does the panel; both are
    /// clamped against the actual width so a narrow window stays draggable.
    func splitView(
        _ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        max(proposedMinimumPosition, min(240, splitView.bounds.width * 0.4))
    }

    func splitView(
        _ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        min(proposedMaximumPosition, max(0, splitView.bounds.width - DetectionPanelView.minimumWidth))
    }

    /// Only the panel may collapse. The reading pane must never be the one that
    /// disappears — which is what `canCollapseSubview` says, and what the two
    /// constrain methods enforce **while dragging**.
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === view
    }

    /// Heals a degenerate divider position, whatever produced it.
    ///
    /// The constrain methods above only apply to a *drag*: a restored autosave, a
    /// re-parenting after a full-window pane, or an `isHidden` collapse can all
    /// leave the reading pane at zero width, and AppKit will then happily
    /// autosave that. This is the backstop that makes such a state
    /// self-correcting instead of sticky (`42 §14.2`).
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard let splitView = notification.object as? NSSplitView, !isHealingSplit else { return }
        let panes = splitView.arrangedSubviews
        guard panes.count == 2, panes[1] === view else { return }
        let total = splitView.bounds.width
        // Too narrow to judge, and nothing sensible to move the divider to.
        guard total > DetectionPanelView.minimumWidth + 200 else { return }
        let readingWidth = panes[0].frame.width
        let panelWidth = panes[1].frame.width
        // A collapsed *panel* is a legitimate gesture; a collapsed reading pane
        // never is.
        guard readingWidth < 120, panelWidth > 1 else {
            onPanelWidthChanged?(panelWidth)
            return
        }
        isHealingSplit = true
        defer { isHealingSplit = false }
        splitView.setPosition(total - DetectionPanelView.defaultWidth, ofDividerAt: 0)
        onPanelWidthChanged?(DetectionPanelView.defaultWidth)
    }
}
