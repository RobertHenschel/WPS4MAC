import AppKit
import WPSKit

// `FindSeed` and `FindField` — the bar's two pure model types — moved into
// `FindFilter.swift` so the test bundle can compile them, and with them the rule
// that a `.date`-kind listing column becomes a date-range filter for free
// (`48 §6`: that is how the new universal Created/Updated columns reach ⌘F with
// no code of their own). They are used unqualified here; nothing changed.

/// The ⌘F find bar (`36 §5`): a slim strip at the top of a container window's
/// content area, built like the existing bottom activity bar. It owns the field
/// popup, the value editor (one search field, or two bounds plus calendar
/// popovers for a date column), the `N of M` count, and the ✕.
///
/// It knows nothing about objects: it reports a `FindFilter` whenever the
/// criterion changes and is told the resulting count afterwards.
@MainActor
final class FindBarView: NSVisualEffectView {
    /// The criterion changed. Emitted on every keystroke for a pattern field,
    /// and only when *both* bounds parse for a range field — a half-typed year
    /// must never wipe the listing (`36 §7`).
    var onFilterChanged: ((FindFilter) -> Void)?
    /// The field popup changed; the controller answers with a fresh seed.
    var onTargetChanged: ((String) -> Void)?
    /// Escape or ✕: clear the filter and hide the bar.
    var onClose: (() -> Void)?

    private let fieldPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let patternField = NSSearchField()
    private let lowerField = NSTextField()
    private let upperField = NSTextField()
    private let lowerCalendarButton = NSButton()
    private let upperCalendarButton = NSButton()
    private let rangeSeparator = NSTextField(labelWithString: "to")
    private let countLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let stack = NSStackView()

    private var fields: [FindField] = []
    private var targetID = ""
    private let calendarPopover = NSPopover()
    private weak var calendarTargetField: NSTextField?

    var target: FindField? { fields.first { $0.columnID == targetID } }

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
        let findLabel = NSTextField(labelWithString: "Find")
        findLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        fieldPopUp.controlSize = .small
        fieldPopUp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        fieldPopUp.target = self
        fieldPopUp.action = #selector(fieldPopUpChanged(_:))

        patternField.controlSize = .small
        patternField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        patternField.sendsSearchStringImmediately = true
        patternField.sendsWholeSearchString = false
        patternField.delegate = self
        patternField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        for field in [lowerField, upperField] {
            field.controlSize = .small
            field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            field.delegate = self
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.widthAnchor.constraint(equalToConstant: 96).isActive = true
        }
        rangeSeparator.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        for (button, isLower) in [(lowerCalendarButton, true), (upperCalendarButton, false)] {
            button.bezelStyle = .texturedRounded
            button.controlSize = .small
            button.image = NSImage(
                systemSymbolName: "calendar", accessibilityDescription: "Choose a date")
            button.imagePosition = .imageOnly
            button.target = self
            button.action = isLower
                ? #selector(showLowerCalendar(_:)) : #selector(showUpperCalendar(_:))
        }

        countLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        countLabel.textColor = .secondaryLabelColor
        countLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        closeButton.bezelStyle = .texturedRounded
        closeButton.controlSize = .small
        closeButton.image = NSImage(
            systemSymbolName: "xmark", accessibilityDescription: "Close the find bar")
        closeButton.imagePosition = .imageOnly
        closeButton.target = self
        closeButton.action = #selector(closeClicked(_:))

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [
            findLabel, fieldPopUp, patternField, lowerField, lowerCalendarButton,
            rangeSeparator, upperField, upperCalendarButton, countLabel, closeButton,
        ] {
            stack.addArrangedSubview(view)
        }
        stack.setCustomSpacing(2, after: lowerField)
        stack.setCustomSpacing(2, after: upperField)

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

        calendarPopover.behavior = .transient
    }

    // MARK: - Presentation

    /// Shows the bar targeting `targetID`, rebuilding the popup and the editor.
    func present(fields: [FindField], targetID: String, seed: FindSeed) {
        self.fields = fields
        self.targetID = fields.contains { $0.columnID == targetID }
            ? targetID : (fields.first?.columnID ?? "")
        fieldPopUp.removeAllItems()
        for field in fields {
            fieldPopUp.addItem(withTitle: field.title)
            fieldPopUp.lastItem?.representedObject = field.columnID
        }
        fieldPopUp.selectItem(at: fields.firstIndex { $0.columnID == self.targetID } ?? 0)
        applySeed(seed)
    }

    /// Retargets an already-visible bar (the header menu's "Find in …").
    func setTarget(columnID: String, seed: FindSeed) {
        guard fields.contains(where: { $0.columnID == columnID }) else { return }
        targetID = columnID
        fieldPopUp.selectItem(at: fields.firstIndex { $0.columnID == columnID } ?? 0)
        applySeed(seed)
    }

    private func applySeed(_ seed: FindSeed) {
        switch seed {
        case .pattern(let text):
            patternField.stringValue = text
        case .dateRange(let lower, let upper), .numberRange(let lower, let upper):
            lowerField.stringValue = lower
            upperField.stringValue = upper
        }
        configureEditorVisibility()
        emitFilter()
    }

    private func configureEditorVisibility() {
        let usesRange = target?.usesRange ?? false
        let isDate = target?.kind == .date
        patternField.isHidden = usesRange
        for view in [lowerField, upperField, rangeSeparator] { view.isHidden = !usesRange }
        lowerCalendarButton.isHidden = !isDate
        upperCalendarButton.isHidden = !isDate
    }

    /// Focuses the editor and selects its contents, so a second ⌘F re-focuses
    /// rather than toggling the bar closed (`36 §5`).
    func focusEditor() {
        let field: NSTextField = (target?.usesRange ?? false) ? lowerField : patternField
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func setCount(matching: Int, of total: Int) {
        countLabel.stringValue = "\(matching) of \(total)"
        countLabel.textColor = matching == 0 && total > 0 ? .systemRed : .secondaryLabelColor
    }

    // MARK: - Criterion

    /// Builds the criterion from the current editor state. Invalid or inverted
    /// range input emits nothing at all, so the previous result stands.
    private func emitFilter() {
        guard let target else { return }
        let predicate: FindFilter.Predicate?
        switch target.kind {
        case .date:
            let lower = FindDateBounds.parseDay(lowerField.stringValue)
            let upper = FindDateBounds.parseDay(upperField.stringValue)
            markValidity(lowerField, lower != nil)
            markValidity(upperField, upper != nil)
            if let lower, let upper, let range = FindDateBounds.range(
                lowerDay: lower, upperDay: upper)
            {
                predicate = .dateRange(from: range.from, until: range.until)
            } else {
                predicate = nil
            }
        case .number, .byteSize:
            let isByteSize = target.kind == .byteSize
            func parse(_ text: String) -> Double? {
                isByteSize
                    ? FindNumberBounds.parseByteSize(text) : FindNumberBounds.parseNumber(text)
            }
            let lower = parse(lowerField.stringValue)
            let upper = parse(upperField.stringValue)
            markValidity(lowerField, lower != nil)
            markValidity(upperField, upper != nil)
            if let lower, let upper, lower <= upper {
                predicate = .numberRange(from: lower, through: upper)
            } else {
                predicate = nil
            }
        default:
            predicate = .pattern(FindPattern(patternField.stringValue))
        }
        guard let predicate else { return }
        onFilterChanged?(
            FindFilter(
                columnID: target.columnID, columnTitle: target.title, predicate: predicate))
    }

    private func markValidity(_ field: NSTextField, _ isValid: Bool) {
        field.textColor = isValid ? .labelColor : .systemRed
    }

    // MARK: - Actions

    @objc private func fieldPopUpChanged(_ sender: NSPopUpButton) {
        guard let columnID = sender.selectedItem?.representedObject as? String,
            columnID != targetID
        else { return }
        targetID = columnID
        onTargetChanged?(columnID)
    }

    @objc private func closeClicked(_ sender: Any?) { onClose?() }

    @objc private func showLowerCalendar(_ sender: NSButton) {
        showCalendar(for: lowerField, from: sender)
    }

    @objc private func showUpperCalendar(_ sender: NSButton) {
        showCalendar(for: upperField, from: sender)
    }

    private func showCalendar(for field: NSTextField, from sender: NSButton) {
        calendarTargetField = field
        let picker = NSDatePicker()
        picker.datePickerStyle = .clockAndCalendar
        picker.datePickerElements = [.yearMonthDay]
        picker.datePickerMode = .single
        picker.dateValue = FindDateBounds.parseDay(field.stringValue) ?? Date()
        picker.target = self
        picker.action = #selector(calendarPicked(_:))
        picker.sizeToFit()

        let content = NSView(
            frame: picker.frame.insetBy(dx: -12, dy: -12).offsetBy(dx: 0, dy: 0))
        content.frame = CGRect(
            origin: .zero,
            size: CGSize(width: picker.frame.width + 24, height: picker.frame.height + 24))
        picker.setFrameOrigin(CGPoint(x: 12, y: 12))
        content.addSubview(picker)
        let controller = NSViewController()
        controller.view = content
        calendarPopover.contentViewController = controller
        calendarPopover.contentSize = content.frame.size
        calendarPopover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    @objc private func calendarPicked(_ sender: NSDatePicker) {
        calendarTargetField?.stringValue = FindDateBounds.text(for: sender.dateValue)
        emitFilter()
    }
}

extension FindBarView: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        emitFilter()
    }

    func control(
        _ control: NSControl, textView: NSTextView, doCommandBy selector: Selector
    ) -> Bool {
        // Escape closes the bar and restores the full listing. It cannot
        // collide with the views' own Escape handling: the field is the first
        // responder while the bar has focus (`36 §5`).
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        onClose?()
        return true
    }
}
