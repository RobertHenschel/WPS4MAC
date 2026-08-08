import AppKit
import Foundation
import WPSKit

/// The **Detections** page on LLM Settings (`42 §12` slice 5): the editor for
/// the shell's detection rules.
///
/// Instant-apply like every other V2 notebook page — there is no Save button.
/// Name, symbol and Enabled commit as they change; the prompt text view commits
/// when typing settles or focus leaves, because every commit bumps the store's
/// revision and clearing the detection cache is exactly the owner's test loop
/// (edit the prompt, reselect the message).
///
/// Nothing on this page knows what any rule detects.
@MainActor
final class DetectionNotebookPage: NSObject, NotebookPageController, NSTableViewDataSource,
    NSTableViewDelegate, NSTextViewDelegate, NSTextFieldDelegate
{
    let view: NSView

    private let store: DetectionRuleStore
    private let table = NSTableView()
    private let removeButton: NSButton
    private let nameField = NSTextField(string: "")
    private let symbolField = NSTextField(string: "")
    private let symbolPreview = NSImageView()
    private let enabledCheckbox: NSButton
    private let promptView = NSTextView()
    private let effectiveView = NSTextView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let contractWarning = NSTextField(wrappingLabelWithString: "")
    private var restoreContractButton = NSButton()
    private let editor = NSView()

    private var rules: [DetectionRule] = []
    private var selectedRuleID: String?
    private var promptCommit: Task<Void, Never>?
    /// True while a store change is being applied to the table. `reloadData` and
    /// a programmatic `selectRowIndexes` both fire the selection delegate, and
    /// that callback would otherwise commit the editor against a row the owner
    /// never left — or, mid-edit, clear the editor entirely.
    private var isApplyingStoreChange = false
    /// The rule whose prompt is currently *in* `promptView`. A commit is only
    /// ever written back to that rule.
    ///
    /// **Load-bearing.** Without it, the programmatic row selection during the
    /// first `reload()` committed a still-empty text view over the selected
    /// rule's real prompt — which is exactly how the seeded rule lost its
    /// criteria on first open. A text view's content may only be written to the
    /// rule it was loaded from.
    private var loadedPromptRuleID: String?
    private static let promptSettleDelay = Duration.milliseconds(700)

    init(store: DetectionRuleStore) {
        self.store = store

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        scroll.translatesAutoresizingMaskIntoConstraints = false
        table.usesAlternatingRowBackgroundColors = true
        for (title, width) in [("Symbol", 60.0), ("Name", 220.0), ("Enabled", 70.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }

        let add = NSButton(title: "Add Rule", target: nil, action: #selector(addRule))
        let remove = NSButton(title: "Remove Rule", target: nil, action: #selector(removeRule))
        remove.isEnabled = false
        removeButton = remove
        let actions = NSStackView(views: [add, remove])
        actions.orientation = .horizontal
        actions.spacing = 8

        let enabled = NSButton(
            checkboxWithTitle: "Enabled", target: nil, action: #selector(enabledChanged))
        enabledCheckbox = enabled

        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        status.translatesAutoresizingMaskIntoConstraints = false

        symbolPreview.translatesAutoresizingMaskIntoConstraints = false
        symbolPreview.contentTintColor = .controlAccentColor
        symbolPreview.imageScaling = .scaleProportionallyUpOrDown

        nameField.translatesAutoresizingMaskIntoConstraints = false
        symbolField.translatesAutoresizingMaskIntoConstraints = false
        symbolField.placeholderString = "SF Symbol name"

        let promptScroll = Self.textScroll(for: promptView, editable: true)
        // Editable (`42 §14.6`): a rule whose answer is a list, not a yes/no
        // verdict, needs to say so in the contract as well as the criteria.
        let effectiveScroll = Self.textScroll(for: effectiveView, editable: true)

        let identity = NSStackView(views: [
            Self.label("Name"), nameField, Self.label("Symbol"), symbolField, symbolPreview,
        ])
        identity.orientation = .horizontal
        identity.alignment = .centerY
        identity.spacing = 6

        let promptCaption = Self.label("Detection criteria — what this rule looks for:")
        let restoreContract = NSButton(
            title: "Restore Default", target: nil, action: #selector(restoreContract))
        restoreContract.bezelStyle = .rounded
        restoreContract.controlSize = .small
        restoreContractButton = restoreContract
        let effectiveCaption = NSStackView(views: [
            Self.label("Response contract, appended to the criteria:"), restoreContract,
        ])
        effectiveCaption.orientation = .horizontal
        effectiveCaption.alignment = .centerY
        effectiveCaption.spacing = 8
        contractWarning.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        contractWarning.textColor = .systemOrange
        contractWarning.maximumNumberOfLines = 2
        contractWarning.translatesAutoresizingMaskIntoConstraints = false

        let editorRows = NSStackView(views: [
            identity, enabled, promptCaption, promptScroll, effectiveCaption, effectiveScroll,
            contractWarning,
        ])
        editorRows.orientation = .vertical
        editorRows.alignment = .leading
        editorRows.spacing = 6
        editorRows.distribution = .fill
        editorRows.translatesAutoresizingMaskIntoConstraints = false
        editor.translatesAutoresizingMaskIntoConstraints = false
        editor.addSubview(editorRows)

        let root = NSView()
        root.addSubview(scroll)
        root.addSubview(actions)
        root.addSubview(editor)
        root.addSubview(status)
        actions.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            scroll.heightAnchor.constraint(equalToConstant: 120),
            actions.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            actions.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            editor.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 10),
            editor.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            editor.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            editorRows.topAnchor.constraint(equalTo: editor.topAnchor),
            editorRows.leadingAnchor.constraint(equalTo: editor.leadingAnchor),
            editorRows.trailingAnchor.constraint(equalTo: editor.trailingAnchor),
            editorRows.bottomAnchor.constraint(equalTo: editor.bottomAnchor),
            identity.widthAnchor.constraint(equalTo: editorRows.widthAnchor),
            promptScroll.widthAnchor.constraint(equalTo: editorRows.widthAnchor),
            promptScroll.heightAnchor.constraint(equalToConstant: 110),
            effectiveScroll.widthAnchor.constraint(equalTo: editorRows.widthAnchor),
            effectiveScroll.heightAnchor.constraint(equalToConstant: 150),
            promptCaption.widthAnchor.constraint(equalTo: editorRows.widthAnchor),
            effectiveCaption.widthAnchor.constraint(equalTo: editorRows.widthAnchor),
            contractWarning.widthAnchor.constraint(equalTo: editorRows.widthAnchor),
            status.topAnchor.constraint(equalTo: editor.bottomAnchor, constant: 8),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            // **Nothing is pinned to the root's bottom**, and that is
            // load-bearing here. `WPSNotebookView` hosts a page by *setting its
            // frame* and deriving the scrollable document height from the
            // measured content (`sizePageDocument`). Pinning content to the
            // bottom makes the content height a function of the root height that
            // the host computes from the content — and since this page's minimum
            // height (a table plus two text boxes) exceeds the page viewport,
            // that constraint cannot be met, so the measured height oscillates
            // between two values on every layout pass. The page then re-lays out
            // continuously, which reads as the whole page flickering.
            //
            // A top-anchored page is also what this host wants: it scrolls
            // whatever is taller than the viewport by itself.
            status.heightAnchor.constraint(greaterThanOrEqualToConstant: 16),
        ])
        view = root

        super.init()
        table.dataSource = self
        table.delegate = self
        add.target = self
        remove.target = self
        enabled.target = self
        nameField.target = self
        nameField.action = #selector(nameChanged)
        nameField.delegate = self
        symbolField.target = self
        symbolField.action = #selector(symbolChanged)
        symbolField.delegate = self
        promptView.delegate = self
        effectiveView.delegate = self
        restoreContract.target = self
    }

    // MARK: - NotebookPageController

    func pageDidLoad() { Task { await reload() } }
    func undoToSnapshot() { Task { await reload() } }

    func restoreDefaults() {
        Task { [weak self] in
            guard let self else { return }
            await mutate("Restored the example rules.") { try await store.restoreSeededRules() }
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rules.count }

    func tableView(
        _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
    ) -> NSView? {
        guard row < rules.count else { return nil }
        let rule = rules[row]
        switch tableColumn?.identifier.rawValue {
        case "Symbol":
            let image = NSImageView()
            image.image = DetectionPanelView.symbolImage(named: rule.symbolName)
            image.contentTintColor = .controlAccentColor
            image.imageScaling = .scaleProportionallyDown
            return image
        case "Enabled":
            let box = NSButton(
                checkboxWithTitle: "", target: self, action: #selector(rowEnabledChanged(_:)))
            box.state = rule.enabled ? .on : .off
            box.tag = row
            return box
        default:
            let field = NSTextField(labelWithString: rule.name)
            field.lineBreakMode = .byTruncatingTail
            return field
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingStoreChange else { return }
        // Leaving a row must not lose what was typed into it.
        commitPromptIfNeeded()
        selectedRuleID = table.selectedRow >= 0 && table.selectedRow < rules.count
            ? rules[table.selectedRow].id
            : nil
        loadEditor()
    }

    // MARK: - Actions

    @objc private func addRule() {
        Task { [weak self] in
            guard let self else { return }
            let rule = DetectionRule(
                name: "New detection",
                symbolName: "sparkles",
                enabled: false,
                prompt: "")
            await mutate("Added a rule. It stays disabled until you write its criteria.") {
                try await store.add(rule)
            }
            selectedRuleID = rule.id
            selectRow(for: rule.id)
            loadEditor()
            view.window?.makeFirstResponder(nameField)
        }
    }

    @objc private func removeRule() {
        guard let rule = selectedRule else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \u{201C}\(rule.name)\u{201D}?"
        alert.informativeText = "The rule and its prompt are deleted."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { [weak self] in
            guard let self else { return }
            promptCommit?.cancel()
            selectedRuleID = nil
            await mutate("Rule removed.") { try await store.remove(id: rule.id) }
            loadEditor()
        }
    }

    @objc private func enabledChanged() {
        guard let rule = selectedRule else { return }
        let enabled = enabledCheckbox.state == .on
        Task { [weak self] in
            guard let self else { return }
            await mutate(enabled ? "Rule enabled." : "Rule disabled.") {
                try await store.setEnabled(enabled, id: rule.id)
            }
        }
    }

    @objc private func rowEnabledChanged(_ sender: NSButton) {
        guard sender.tag < rules.count else { return }
        let rule = rules[sender.tag]
        let enabled = sender.state == .on
        Task { [weak self] in
            guard let self else { return }
            await mutate(enabled ? "Rule enabled." : "Rule disabled.") {
                try await store.setEnabled(enabled, id: rule.id)
            }
        }
    }

    @objc private func nameChanged() {
        guard var rule = selectedRule else { return }
        let name = DetectionText.nonBlank(nameField.stringValue) ?? rule.name
        guard name != rule.name else { return }
        rule.name = name
        persist(rule, message: "Rule renamed.")
    }

    @objc private func symbolChanged() {
        guard var rule = selectedRule else { return }
        let symbol = symbolField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSymbolPreview(symbol)
        guard !symbol.isEmpty, symbol != rule.symbolName else { return }
        rule.symbolName = symbol
        persist(
            rule,
            message: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil
                ? "This system does not know a symbol called \u{201C}\(symbol)\u{201D}; cards will show a generic glyph."
                : "Symbol updated.")
    }

    // MARK: - NSTextViewDelegate / NSTextFieldDelegate

    /// Both text views persist the same way: never per keystroke (each commit
    /// clears the detection cache), but as soon as the typing settles or focus
    /// leaves.
    func textDidChange(_ notification: Notification) {
        switch notification.object as? NSTextView {
        case promptView, effectiveView:
            updateContractWarning()
            schedulePromptCommit()
        default: break
        }
    }

    func textDidEndEditing(_ notification: Notification) {
        switch notification.object as? NSTextView {
        case promptView, effectiveView: commitPromptIfNeeded()
        default: break
        }
    }

    @objc private func restoreContract() {
        guard selectedRule != nil else { return }
        effectiveView.string = DetectionContract.envelope
        updateContractWarning()
        commitPromptIfNeeded()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextField) === symbolField else { return }
        updateSymbolPreview(symbolField.stringValue)
    }

    /// Clicking away from a field commits it, exactly as pressing Return does —
    /// `NSTextField`'s action alone would only fire on Return.
    func controlTextDidEndEditing(_ notification: Notification) {
        switch notification.object as? NSTextField {
        case nameField: nameChanged()
        case symbolField: symbolChanged()
        default: break
        }
    }

    // MARK: - Editor plumbing

    private var selectedRule: DetectionRule? {
        rules.first { $0.id == selectedRuleID }
    }

    private func loadEditor() {
        guard let rule = selectedRule else {
            editor.isHidden = true
            removeButton.isEnabled = false
            loadedPromptRuleID = nil
            promptView.string = ""
            effectiveView.string = ""
            return
        }
        loadedPromptRuleID = rule.id
        editor.isHidden = false
        removeButton.isEnabled = true
        nameField.stringValue = rule.name
        symbolField.stringValue = rule.symbolName
        updateSymbolPreview(rule.symbolName)
        enabledCheckbox.state = rule.enabled ? .on : .off
        promptView.string = rule.prompt
        effectiveView.string = rule.envelopeOverride ?? DetectionContract.envelope
        updateContractWarning()
    }

    /// The contract is the owner's to break — this says so out loud rather than
    /// refusing the edit, because watching what a rule actually does is the whole
    /// point of phase one.
    private func updateContractWarning() {
        let contract = effectiveView.string
        let isDefault = contract == DetectionContract.envelope
        restoreContractButton.isEnabled = !isDefault
        if DetectionContract.contractCanYieldCards(contract) {
            contractWarning.stringValue = isDefault
                ? ""
                : "Custom contract. The parser reads the first JSON object in the reply."
            contractWarning.textColor = .secondaryLabelColor
        } else {
            contractWarning.stringValue =
                "This contract never mentions \u{201C}detected\u{201D} or \u{201C}events\u{201D}, so replies will not parse and the rule will report as failed."
            contractWarning.textColor = .systemOrange
        }
    }

    private func updateSymbolPreview(_ name: String) {
        symbolPreview.image = DetectionPanelView.symbolImage(
            named: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func schedulePromptCommit() {
        promptCommit?.cancel()
        promptCommit = Task { [weak self] in
            try? await Task.sleep(for: Self.promptSettleDelay)
            guard !Task.isCancelled else { return }
            self?.commitPromptIfNeeded()
        }
    }

    private func commitPromptIfNeeded() {
        promptCommit?.cancel()
        promptCommit = nil
        guard let id = loadedPromptRuleID,
              var rule = rules.first(where: { $0.id == id })
        else { return }
        // Stored as nil whenever it matches the framework's, so a later
        // improvement to the default contract still reaches this rule.
        let contract = effectiveView.string
        let override = contract == DetectionContract.envelope ? nil : contract
        guard rule.prompt != promptView.string || rule.envelopeOverride != override
        else { return }
        let contractChanged = rule.envelopeOverride != override
        rule.prompt = promptView.string
        rule.envelopeOverride = override
        persist(
            rule,
            message: contractChanged
                ? "Contract saved. Reselect a message to run it."
                : "Prompt saved. Reselect a message to run it.")
    }

    private func persist(_ rule: DetectionRule, message: String) {
        Task { [weak self] in
            guard let self else { return }
            await mutate(message) { try await store.update(rule) }
        }
    }

    /// Every mutation goes through here, so the two things that must always
    /// happen — the table reflects the store, and the engine drops its cache —
    /// cannot be forgotten at a call site.
    private func mutate(
        _ message: String, _ body: () async throws -> DetectionRuleSnapshot
    ) async {
        do {
            let snapshot = try await body()
            rules = snapshot.rules
            status.stringValue = message
        } catch {
            rules = await store.rules()
            status.stringValue = error.localizedDescription
        }
        DetectionNotifications.postRulesDidChange()
        isApplyingStoreChange = true
        table.reloadData()
        selectRow(for: selectedRuleID)
        isApplyingStoreChange = false
        refreshEditorFromRules()
        removeButton.isEnabled = selectedRule != nil
    }

    /// Re-reads the editor's fields from the store after a mutation, so a change
    /// the *store* made is visible — **Restore Defaults** is the case that
    /// matters: without this it rewrote the seeded prompt on disk while the
    /// editor kept showing the empty text it had, which then looked like the
    /// button doing nothing (and left an empty view able to commit back over it).
    ///
    /// Skipped while the owner is typing in the prompt view, because assigning
    /// `string` there would move their insertion point mid-sentence.
    private func refreshEditorFromRules() {
        guard promptView.window?.firstResponder !== promptView else { return }
        loadEditor()
    }

    private func selectRow(for id: String?) {
        guard let id, let row = rules.firstIndex(where: { $0.id == id }) else {
            table.deselectAll(nil)
            return
        }
        guard table.selectedRow != row else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    private func reload() async {
        rules = await store.rules()
        isApplyingStoreChange = true
        table.reloadData()
        if selectedRuleID == nil { selectedRuleID = rules.first?.id }
        selectRow(for: selectedRuleID)
        isApplyingStoreChange = false
        loadEditor()
        status.stringValue = rules.isEmpty
            ? "No detection rules. Add one to have it run on every message you open in Mail View."
            : ""
    }

    // MARK: - Construction helpers

    /// Single-line by design: in a frame-hosted notebook page a label whose
    /// *height* depends on its width is one more thing that can disagree with the
    /// host's content measurement from pass to pass.
    private static func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    private static func textScroll(for textView: NSTextView, editable: Bool) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = editable
        textView.usesFindBar = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        // A vertically resizable text view grows only up to `maxSize`, and a
        // `NSTextView()` built with a zero frame starts with `maxSize` **zero** —
        // so it can never reach the height its text needs and keeps re-dirtying
        // its own layout. Set the frame and both bounds explicitly; this is the
        // canonical scrollable-text-view setup.
        textView.frame = NSRect(x: 0, y: 0, width: 400, height: 120)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        if !editable {
            textView.drawsBackground = true
            textView.backgroundColor = .windowBackgroundColor
            textView.textColor = .secondaryLabelColor
        }
        scroll.documentView = textView
        return scroll
    }
}
