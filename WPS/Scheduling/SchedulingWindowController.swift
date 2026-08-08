import AppKit
import Foundation
import WPSKit

/// The Scheduling Window (`43 §9.2`).
///
/// One shared instance, repopulated on each open — the Operations-panel
/// lifecycle. Always live: nothing here is cached and Refresh re-runs the whole
/// query, because a fresh answer *is* the product (ADR-0050 discipline).
///
/// This is the first surface reached from a detection card, and it is reached
/// **only by an explicit click** — the rule that a selection change may raise
/// neither a window nor a dialog (`42 §7.1`, `§14.5`) is untouched.
@MainActor
final class SchedulingWindowController: NSWindowController {
    private let service: SchedulingAvailabilityService
    private let openObject: (ObjectURI) -> Void

    private let heading = NSTextField(labelWithString: "")
    private let subheading = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    private let content = NSStackView()
    private let scroll = NSScrollView()

    private var slots: [DetectionSlot] = []
    /// Guards a Refresh pressed while one query is still running, and keeps a
    /// stale answer from painting over a newer one.
    private var generation = 0
    private var isChecking = false

    init(
        service: SchedulingAvailabilityService,
        openObject: @escaping (ObjectURI) -> Void
    ) {
        self.service = service
        self.openObject = openObject
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Scheduling"
        window.minSize = NSSize(width: 420, height: 320)
        window.tabbingMode = .disallowed
        // No new persistence surface: a standard frame autosave and nothing else.
        window.setFrameAutosaveName("org.wps.scheduling.window")

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        heading.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold)
        heading.lineBreakMode = .byTruncatingTail
        heading.translatesAutoresizingMaskIntoConstraints = false

        subheading.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subheading.textColor = .secondaryLabelColor
        subheading.lineBreakMode = .byTruncatingTail
        subheading.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        refresh.bezelStyle = .rounded
        refresh.controlSize = .regular
        refresh.translatesAutoresizingMaskIntoConstraints = false

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.distribution = .fill
        content.translatesAutoresizingMaskIntoConstraints = false

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = SchedulingFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        scroll.documentView = document

        for view in [heading, subheading, separator, scroll, spinner, status, refresh] {
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            heading.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            subheading.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 2),
            subheading.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            subheading.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            separator.topAnchor.constraint(equalTo: subheading.bottomAnchor, constant: 9),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: refresh.topAnchor, constant: -9),
            refresh.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            refresh.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            spinner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            spinner.centerYAnchor.constraint(equalTo: refresh.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
            status.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 7),
            status.centerYAnchor.constraint(equalTo: refresh.centerYAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: refresh.leadingAnchor, constant: -10),
            document.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: 12),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -16),
            // **Equal**, so the document view's height *is* the section stack's
            // height; with an inequality nothing determines it and there is
            // nothing to scroll (the `DetectionPanelView` pattern).
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -14),
        ])
        window.contentView = root
        super.init(window: window)
        refresh.target = self
        refresh.action = #selector(refreshPressed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Repopulates and raises the one window (Operations-panel lifecycle), then
    /// starts the query. The window appears immediately and fills in — the
    /// fan-out latency lives behind the spinner, never in front of the click.
    func present(card: DetectionCard, messageTitle: String?) {
        heading.stringValue = card.title.isEmpty ? card.ruleName : card.title
        subheading.stringValue = messageTitle ?? ""
        subheading.isHidden = (messageTitle ?? "").isEmpty
        slots = card.slots
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        check()
    }

    @objc private func refreshPressed() { check() }

    private func check() {
        guard !isChecking, !slots.isEmpty else { return }
        isChecking = true
        generation += 1
        let generation = generation
        refresh.isEnabled = false
        spinner.startAnimation(nil)
        status.stringValue = "Checking your calendars…"
        let slots = slots
        Task { [weak self] in
            guard let self else { return }
            let report = await service.checkAvailability(slots: slots) { [weak self] accounts in
                guard let self, generation == self.generation else { return }
                status.stringValue = accounts == 1
                    ? "Checking 1 calendar account…"
                    : "Checking \(accounts) calendar accounts…"
            }
            guard generation == self.generation else { return }
            isChecking = false
            refresh.isEnabled = true
            spinner.stopAnimation(nil)
            apply(report)
        }
    }

    private func apply(_ report: SchedulingReport) {
        for view in content.arrangedSubviews {
            content.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        status.stringValue = report.queried.map { SchedulingSlotText.queried($0) } ?? ""
        if let statement = report.note {
            add(note(statement, color: .secondaryLabelColor))
        }
        for availability in report.slots { add(section(for: availability)) }
        // Attributable failure, never silence: every other account still
        // answered, and this one names the fix (`43 §10`).
        for failure in report.failures {
            add(note(
                "\(failure.accountTitle) — \(failure.message)", color: .systemOrange))
        }
    }

    private func add(_ view: NSView) {
        content.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }

    private func note(_ text: String, color: NSColor) -> NSView {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = color
        label.maximumNumberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func section(for availability: SchedulingSlotAvailability) -> NSView {
        let slot = availability.slot
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 3
        rows.distribution = .fill
        rows.translatesAutoresizingMaskIntoConstraints = false

        func append(_ view: NSView) {
            rows.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }

        if !slot.phrase.isEmpty {
            let quote = NSTextField(wrappingLabelWithString: "“\(slot.phrase)”")
            quote.font = .systemFont(ofSize: NSFont.systemFontSize).italic
            quote.maximumNumberOfLines = 0
            quote.translatesAutoresizingMaskIntoConstraints = false
            append(quote)
        }
        guard slot.isResolved else {
            // The unresolved row: the phrase and the reason, and no verdict —
            // visible failure beats a confident wrong date (`43 §12`).
            append(note(
                slot.unresolvedReason ?? "This proposal could not be resolved to a date.",
                color: .tertiaryLabelColor))
            return rows
        }
        let resolved = NSTextField(wrappingLabelWithString: SchedulingSlotText.interval(slot))
        resolved.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        resolved.maximumNumberOfLines = 0
        resolved.translatesAutoresizingMaskIntoConstraints = false
        append(resolved)

        let assumptions = SchedulingSlotText.assumptions(slot)
        if !assumptions.isEmpty { append(note(assumptions, color: .tertiaryLabelColor)) }

        let verdict = NSTextField(labelWithString: SchedulingSlotText.verdict(availability))
        verdict.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold)
        verdict.textColor = availability.isBlocked ? .systemRed : .systemGreen
        verdict.translatesAutoresizingMaskIntoConstraints = false
        rows.addArrangedSubview(verdict)

        let zone = slot.timeZoneIdentifier.flatMap { TimeZone(identifier: $0) } ?? .current
        for event in availability.events { append(eventRow(event, zone: zone)) }
        return rows
    }

    private func eventRow(_ event: ProviderCalendarEvent, zone: TimeZone) -> NSView {
        let time = NSTextField(labelWithString: SchedulingSlotText.eventTime(event, in: zone))
        time.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        time.textColor = .secondaryLabelColor
        time.alignment = .right
        time.lineBreakMode = .byTruncatingTail
        time.translatesAutoresizingMaskIntoConstraints = false

        var titleText = event.title
        let labels = SchedulingVerdict.labels(for: event)
        if !labels.isEmpty { titleText += "  (" + labels.joined(separator: ", ") + ")" }
        let title = NSTextField(wrappingLabelWithString: titleText)
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        title.maximumNumberOfLines = 0
        title.translatesAutoresizingMaskIntoConstraints = false

        let source = NSTextField(labelWithString: SchedulingSlotText.eventSource(event))
        source.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1)
        source.textColor = .tertiaryLabelColor
        source.lineBreakMode = .byTruncatingTail
        source.translatesAutoresizingMaskIntoConstraints = false

        let text = NSStackView(views: [title, source])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        text.distribution = .fill
        text.translatesAutoresizingMaskIntoConstraints = false
        title.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        source.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true

        let row = SchedulingEventRowView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.toolTip = event.uri == nil
            ? nil : "Double-click to open this event"
        if let uri = event.uri {
            row.onDoubleClick = { [weak self] in self?.openObject(uri) }
        }
        row.addSubview(time)
        row.addSubview(text)
        NSLayoutConstraint.activate([
            time.topAnchor.constraint(equalTo: row.topAnchor, constant: 1),
            time.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
            time.widthAnchor.constraint(equalToConstant: 124),
            text.topAnchor.constraint(equalTo: row.topAnchor),
            text.leadingAnchor.constraint(equalTo: time.trailingAnchor, constant: 10),
            text.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -4),
            text.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -2),
        ])
        return row
    }
}

/// A scroll view's document view must be flipped for content to grow downward
/// from the top. `nonisolated` for the reason ADR-0121 records: AppKit polls
/// `isFlipped` from a dispatch worker while converting a multi-item drag's frames
/// up the ancestor chain, and a `@MainActor` override traps there.
private final class SchedulingFlippedView: NSView {
    override nonisolated var isFlipped: Bool { true }
}

/// One blocking event. Double-clicking it opens the event through the ordinary
/// shell open path, so its provider decides what "open" means (`43 §9.2`).
@MainActor
private final class SchedulingEventRowView: NSView {
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount >= 2, let onDoubleClick else {
            super.mouseDown(with: event)
            return
        }
        onDoubleClick()
    }
}

private extension NSFont {
    /// The window quotes the proposal as written, in italic. Built from the
    /// descriptor rather than a named face so it follows the system font.
    var italic: NSFont {
        NSFont(descriptor: fontDescriptor.withSymbolicTraits(.italic), size: pointSize) ?? self
    }
}
