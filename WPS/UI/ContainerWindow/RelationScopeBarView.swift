import AppKit

/// The relation scope bar (`38 §7`): a slim strip in the same slot the ⌘F find
/// bar occupies, saying that the window is deliberately showing a subset and
/// offering the one gesture that undoes it.
///
/// ```
/// Thread: “Re: Budget question”   7 messages · 3 from other folders   [Show All Messages]  ✕
/// ```
///
/// It is a permanent on-screen reminder, which is the point: a folder narrowed
/// automatically on selection must never look like a folder that is simply
/// missing mail. It knows nothing about objects — it is told a label and a
/// count, and reports one gesture.
@MainActor
final class RelationScopeBarView: NSVisualEffectView {
    /// ✕ or **Show All Messages** — identical to Escape, one path (`38 §7`).
    var onClear: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let clearButton = NSButton()
    private let closeButton = NSButton()
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .headerView
        blendingMode = .withinWindow
        state = .active
        installSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func installSubviews() {
        titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        countLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        countLabel.textColor = .secondaryLabelColor
        countLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        clearButton.bezelStyle = .texturedRounded
        clearButton.controlSize = .small
        clearButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        clearButton.target = self
        clearButton.action = #selector(clearClicked(_:))

        closeButton.bezelStyle = .texturedRounded
        closeButton.controlSize = .small
        closeButton.image = NSImage(
            systemSymbolName: "xmark", accessibilityDescription: "Show everything again")
        closeButton.imagePosition = .imageOnly
        closeButton.target = self
        closeButton.action = #selector(clearClicked(_:))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [titleLabel, spacer, countLabel, clearButton, closeButton] {
            stack.addArrangedSubview(view)
        }

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        addSubview(separator)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// `relationName` is the provider's word ("Thread"), `anchorTitle` the
    /// selected object's title — never the key, which for IMAP is a bare
    /// Message-ID and would read as a bug.
    func present(relationName: String, anchorTitle: String, clearTitle: String) {
        let title = anchorTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = title.isEmpty
            ? relationName : "\(relationName): “\(title)”"
        clearButton.title = clearTitle
    }

    func setCount(_ phrase: String) {
        countLabel.stringValue = phrase
    }

    /// Shown while the provider is still finding members elsewhere, so a bar
    /// that says "2 messages" and then "7 messages" a second later explains
    /// itself instead of looking like a glitch.
    func setSearching(_ searching: Bool) {
        countLabel.textColor = searching ? .tertiaryLabelColor : .secondaryLabelColor
    }

    @objc private func clearClicked(_ sender: Any?) {
        onClear?()
    }
}
