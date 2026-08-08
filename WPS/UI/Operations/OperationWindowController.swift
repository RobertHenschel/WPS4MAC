import AppKit
import OSLog
import WPSKit

/// One shell-wide, newest-first operation log. A single text view is used
/// deliberately: it is a dependable NSScrollView document view and lets
/// provider and shell phases interleave in the order the user experiences them.
@MainActor
final class OperationWindowController: NSWindowController {
    @MainActor private final class State {
        var title: String
        var lastMessage: String?
        var isCancellable: Bool

        init(title: String, isCancellable: Bool) {
            self.title = title
            self.isCancellable = isCancellable
        }
    }

    private let logger = Logger(subsystem: "org.wps.app", category: "operations")
    private let root = NSView()
    private let status = NSTextField(labelWithString: "No active operations")
    private let spinner = NSProgressIndicator()
    private let cancel = NSButton(title: "Cancel Active", target: nil, action: nil)
    private let logScroll = NSScrollView()
    private let logView = NSTextView()
    private var states: [UUID: State] = [:]
    private var activeOrder: [UUID] = []
    private let onCancel: (UUID) -> Void

    init(onCancel: @escaping (UUID) -> Void) {
        self.onCancel = onCancel
        let panel = NSPanel(
            contentRect: NSRect(x: 240, y: 240, width: 720, height: 430),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false)
        panel.title = "Operations"
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.tabbingMode = .disallowed
        panel.minSize = NSSize(width: 520, height: 260)

        root.translatesAutoresizingMaskIntoConstraints = false
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        cancel.bezelStyle = .roundRect
        cancel.controlSize = .small
        cancel.isEnabled = false
        cancel.translatesAutoresizingMaskIntoConstraints = false

        logView.frame = NSRect(x: 0, y: 0, width: 690, height: 380)
        logView.minSize = NSSize(width: 0, height: 380)
        logView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        logView.isEditable = false
        logView.isSelectable = true
        logView.drawsBackground = true
        logView.backgroundColor = .textBackgroundColor
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.textColor = .textColor
        logView.textContainerInset = NSSize(width: 8, height: 8)
        logView.isHorizontallyResizable = false
        logView.isVerticallyResizable = true
        logView.autoresizingMask = [.width]
        logView.textContainer?.containerSize = NSSize(
            width: 690,
            height: CGFloat.greatestFiniteMagnitude)
        logView.textContainer?.widthTracksTextView = true
        logView.string = "[Ready] Waiting for an operation. Newest messages appear first.\n"

        logScroll.documentView = logView
        logScroll.hasVerticalScroller = true
        logScroll.autohidesScrollers = false
        logScroll.borderType = .bezelBorder
        logScroll.translatesAutoresizingMaskIntoConstraints = false

        for view in [spinner, status, cancel, logScroll] {
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            spinner.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            status.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            status.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 7),
            status.trailingAnchor.constraint(lessThanOrEqualTo: cancel.leadingAnchor, constant: -10),
            cancel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            cancel.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            logScroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 9),
            logScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            logScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            logScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])
        panel.contentView = root
        super.init(window: panel)
        cancel.target = self
        cancel.action = #selector(cancelActive(_:))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// `presenting: false` logs the phase without bringing the panel forward —
    /// for work the owner did not ask for by name (an automatic detection pass
    /// reading a message, `42 §14.5`). An already-open panel still updates, so
    /// nothing becomes invisible to someone who is watching.
    func setOperation(
        _ token: ProviderOperationToken, update: ProviderOperationUpdate?,
        presenting: Bool = true
    ) {
        guard let update else {
            states[token.id] = nil
            activeOrder.removeAll { $0 == token.id }
            refreshControls()
            return
        }

        let state: State
        if let existing = states[token.id] {
            state = existing
        } else {
            state = State(title: update.title, isCancellable: update.isCancellable)
            states[token.id] = state
            activeOrder.insert(token.id, at: 0)
        }
        state.title = update.title
        state.isCancellable = update.isCancellable
        let message = progressMessage(update)
        if message != state.lastMessage {
            state.lastMessage = message
            prepend(title: update.title, message: message)
        }
        refreshControls()
        guard presenting else { return }
        showWindow(nil)
        window?.orderFrontRegardless()
    }

    func markCancellationRequested(_ tokenID: UUID) {
        guard let state = states[tokenID] else { return }
        state.isCancellable = false
        state.lastMessage = "Canceling…"
        prepend(title: state.title, message: "Canceling…")
        refreshControls()
    }

    private func prepend(title: String, message: String) {
        let timestamp = Date.now.formatted(
            .dateTime.hour(.twoDigits(amPM: .abbreviated)).minute(.twoDigits).second(.twoDigits))
        let entry = "[\(timestamp)] [\(title)] \(message)\n"
        logView.textStorage?.replaceCharacters(
            in: NSRange(location: 0, length: 0),
            with: entry)
        logView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        logScroll.contentView.scroll(to: .zero)
        logScroll.reflectScrolledClipView(logScroll.contentView)
        logger.info("\(title, privacy: .public): \(message, privacy: .public)")
    }

    private func refreshControls() {
        let count = activeOrder.count
        status.stringValue = count == 0
            ? "No active operations — history retained below"
            : "\(count) active operation\(count == 1 ? "" : "s") — newest messages first"
        if count == 0 {
            spinner.stopAnimation(nil)
        } else {
            spinner.startAnimation(nil)
        }
        let cancellable = activeOrder.first { states[$0]?.isCancellable == true }
        cancel.isEnabled = cancellable != nil
        cancel.identifier = cancellable.map {
            NSUserInterfaceItemIdentifier($0.uuidString)
        }
    }

    @objc private func cancelActive(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let tokenID = UUID(uuidString: raw)
        else { return }
        markCancellationRequested(tokenID)
        onCancel(tokenID)
    }

    private func progressMessage(_ update: ProviderOperationUpdate) -> String {
        guard let completed = update.completedBytes else { return update.message }
        var result = update.message + " — "
            + ByteCountFormatter.string(fromByteCount: completed, countStyle: .file)
        if let total = update.totalBytes {
            result += " of " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        }
        return result
    }
}
