import AppKit
import Foundation
import WPSKit

/// The **Rules** page on a tag (`32-tag-suggestion-rules.md §7`): the editor
/// for its suggestion rules. Instant-apply like every V2 notebook page —
/// each control change rewrites the whole rule list through
/// `WPTagService.setSuggestionRules`, which re-reads the record first so a
/// concurrent grouping or colour write is not clobbered.
///
/// Nothing here knows what a thread or a person is. Both owner scenarios are
/// built from the same three popups as any other rule.
@MainActor
final class TagRulesNotebookPage: NSObject, NotebookPageController {
    let view: NSView
    private let tag: WPTag
    private unowned let workspace: WorkspaceController

    private let stack = NSStackView()
    private let footnote = NSTextField(wrappingLabelWithString: "")
    private var rules: [WPTagSuggestionRule] = []
    /// Registered classes a rule may be scoped to, display name first.
    private var classes: [(className: String, displayName: String, providerID: String)] = []
    /// Provider column universe, by provider ID (`32 §7`).
    private var columnsByProvider: [String: [WPSnapshotColumn]] = [:]

    /// Expands to every `.addressPills` column of the subject class, which is
    /// what the person scenario wants ("From, To, or Cc").
    private static let anyAddressFieldToken = "\u{0000}any-address"
    /// "the member class is the subject class" — a popup value, not a class name.
    private static let sameClassToken = "\u{0000}same-class"
    private static let criteriaKindToken = "criteria"
    private static let affinityKindToken = "affinity"

    init(tag: WPTag, workspace: WorkspaceController) {
        self.tag = tag
        self.workspace = workspace
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        // `.fill` rather than the `.gravityAreas` default: each rule keeps its
        // own fitting height and they simply stack, which is the only
        // behaviour that survives rules changing height as conditions are
        // added and removed.
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        footnote.textColor = .secondaryLabelColor
        footnote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        footnote.maximumNumberOfLines = 3
        footnote.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // Flipped, or a document shorter than the clip view is parked at the
        // *bottom* of it — AppKit's default bottom-left origin.
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document

        view = NSView()
        view.addSubview(scroll)
        view.addSubview(footnote)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            footnote.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            footnote.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            footnote.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            // **Equal**, not `lessThanOrEqualTo`. With an inequality nothing
            // requires the scroll view to have any height at all, and Auto
            // Layout is free to solve it as zero — which it did, rendering the
            // page as a bare grey rectangle until a tab switch forced a
            // re-solve. Measured: 0pt with the inequality, 562pt with this.
            footnote.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            document.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -8),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
        ])
        super.init()
    }

    func pageDidLoad() { Task { await reload() } }
    func undoToSnapshot() { Task { await reload() } }
    func restoreDefaults() {
        rules = []
        rebuild()
        persist()
    }

    private func reload() async {
        rules = (try? await workspace.tags.suggestionRules(recordID: tag.recordID)) ?? []
        classes = await workspace.classManager.allDescriptors
            .filter { descriptor in
                // Shell structural classes are never a rule's subject: a
                // shadow is a reference, a tag group is synthesized, and a tag
                // suggesting tags is not a scenario.
                ![ShellClassName.tag, ShellClassName.tagGroup, "WPShadow"]
                    .contains(descriptor.className)
            }
            .map {
                (className: $0.className,
                 displayName: $0.classDisplayName ?? $0.className,
                 providerID: $0.providerID)
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        var columns: [String: [WPSnapshotColumn]] = [:]
        for providerID in Set(classes.map(\.providerID)) {
            columns[providerID] = await workspace.snapshots.columns(for: providerID)
        }
        columnsByProvider = columns
        rebuild()
    }

    // MARK: - Column universes

    private func providerID(forClassName className: String) -> String? {
        classes.first { $0.className == className }?.providerID
    }

    /// The columns a *criteria* row may name: text and address columns only,
    /// internal ones excluded — an internal column exists to be matched
    /// against another object's value, not typed into a literal field.
    private func criteriaColumns(forClassName className: String) -> [WPSnapshotColumn] {
        allColumns(forClassName: className).filter {
            !$0.internalOnly && ($0.kind == .text || $0.kind == .addressPills)
        }
    }

    /// The columns an *affinity* row may name: the same, **plus** internal
    /// ones. That is where "Thread" and "Addresses" appear — internal columns
    /// are hidden from Details views, not from rules (`32 §7`).
    private func affinityColumns(forClassName className: String) -> [WPSnapshotColumn] {
        allColumns(forClassName: className).filter {
            $0.kind == .text || $0.kind == .addressPills
        }
    }

    private func allColumns(forClassName className: String) -> [WPSnapshotColumn] {
        guard let providerID = providerID(forClassName: className) else { return [] }
        return columnsByProvider[providerID] ?? []
    }

    /// Column titles collide across a provider's union just as class display
    /// names do, so these carry their ids too.
    private func columnMenuItems(
        _ columns: [WPSnapshotColumn]
    ) -> [(title: String, value: String)] {
        WPTagRuleMenu.items(
            titles: columns.map(\.title), values: columns.map(\.id))
    }

    private func columnTitle(_ columnID: String, in className: String) -> String {
        if columnID == Self.anyAddressFieldToken { return "Any address field" }
        return allColumns(forClassName: className).first { $0.id == columnID }?.title ?? columnID
    }

    // MARK: - Building the editor

    private func rebuild() {
        for view in stack.arrangedSubviews { view.removeFromSuperview() }

        if classes.isEmpty {
            footnote.stringValue = "No object classes are registered yet."
        } else if rules.isEmpty {
            footnote.stringValue =
                "This tag suggests itself for nothing. Add a rule to have matching objects offer a \u{201C}+ \(tag.title)\u{201D} pill in the Tags column."
        } else {
            let emptyColumnClasses = Set(
                rules.map(\.className).filter { allColumns(forClassName: $0).isEmpty })
            footnote.stringValue = emptyColumnClasses.isEmpty
                ? ""
                : "Columns appear after a container of that provider has been opened once."
        }

        for index in rules.indices {
            let ruleView = makeRuleView(at: index)
            stack.addArrangedSubview(ruleView)
            // The outer stack is leading-aligned so the buttons stay left; the
            // rule boxes still want the full width.
            ruleView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let add = NSButton(
            title: "+ Add Rule", target: self, action: #selector(addRule(_:)))
        add.bezelStyle = .rounded
        add.isEnabled = !classes.isEmpty
        stack.addArrangedSubview(add)
    }

    /// Deliberately a plain container rather than an `NSBox`. `NSBox` does not
    /// reliably take its height from a custom `contentView`'s constraints — it
    /// collapsed to one row here, drawing every control on top of the next
    /// rule while `hitTest` refused them all. A plain view with its subview
    /// pinned on four edges has exactly one possible height.
    private func makeRuleView(at index: Int) -> NSView {
        let rule = rules[index]
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        container.layer?.borderColor = NSColor.separatorColor.cgColor
        container.layer?.borderWidth = 1
        container.layer?.cornerRadius = 6

        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 6
        rows.distribution = .fill
        rows.translatesAutoresizingMaskIntoConstraints = false

        let heading = label("Rule \(index + 1)")
        heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        rows.addArrangedSubview(heading)

        // Row 1: subject class + rule kind + remove.
        let classPopup = popup(
            items: classMenuItems(), selected: rule.className,
            action: #selector(classChanged(_:)), tag: index)
        let kindPopup = popup(
            items: [
                (title: "matching criteria", value: Self.criteriaKindToken),
                (title: "same as a tagged object", value: Self.affinityKindToken),
            ],
            selected: {
                if case .criteria = rule.kind { return Self.criteriaKindToken }
                return Self.affinityKindToken
            }(),
            action: #selector(kindChanged(_:)), tag: index)
        let remove = NSButton(
            title: "Remove Rule", target: self, action: #selector(removeRule(_:)))
        remove.bezelStyle = .rounded
        remove.tag = index
        rows.addArrangedSubview(
            hstack([label("For"), classPopup, label("objects,"), kindPopup, remove]))

        switch rule.kind {
        case .criteria(let criteria):
            for (criterionIndex, criterion) in criteria.enumerated() {
                rows.addArrangedSubview(
                    makeCriterionRow(
                        criterion, ruleIndex: index, criterionIndex: criterionIndex,
                        className: rule.className))
            }
            let addCondition = NSButton(
                title: "+ Add Condition", target: self, action: #selector(addCriterion(_:)))
            addCondition.bezelStyle = .rounded
            addCondition.tag = index
            addCondition.isEnabled = !criteriaColumns(forClassName: rule.className).isEmpty
            rows.addArrangedSubview(addCondition)
            if criteria.isEmpty {
                let warning = label("A rule with no conditions matches nothing.")
                warning.textColor = .secondaryLabelColor
                rows.addArrangedSubview(warning)
            }
        case .memberAffinity(let subjectColumnIDs, let memberClassName, let memberColumnID):
            rows.addArrangedSubview(
                makeAffinityRow(
                    ruleIndex: index, className: rule.className,
                    subjectColumnIDs: subjectColumnIDs,
                    memberClassName: memberClassName, memberColumnID: memberColumnID))
        }

        container.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            rows.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            rows.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            rows.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        return container
    }

    private func makeCriterionRow(
        _ criterion: WPTagRuleCriterion, ruleIndex: Int, criterionIndex: Int, className: String
    ) -> NSView {
        let columnPopup = popup(
            items: columnMenuItems(criteriaColumns(forClassName: className)),
            selected: criterion.columnID,
            action: #selector(criterionColumnChanged(_:)),
            tag: Self.encode(ruleIndex, criterionIndex))
        let comparisonPopup = popup(
            items: WPTagRuleComparison.allCases.map {
                (title: $0.displayName, value: $0.rawValue)
            },
            selected: criterion.comparison.rawValue,
            action: #selector(criterionComparisonChanged(_:)),
            tag: Self.encode(ruleIndex, criterionIndex))
        let field = NSTextField(string: criterion.value)
        field.target = self
        field.action = #selector(criterionValueChanged(_:))
        field.tag = Self.encode(ruleIndex, criterionIndex)
        field.widthAnchor.constraint(equalToConstant: 200).isActive = true
        let remove = NSButton(
            title: "\u{2212}", target: self, action: #selector(removeCriterion(_:)))
        remove.bezelStyle = .rounded
        remove.tag = Self.encode(ruleIndex, criterionIndex)
        return hstack([label("   where"), columnPopup, comparisonPopup, field, remove])
    }

    private func makeAffinityRow(
        ruleIndex: Int, className: String,
        subjectColumnIDs: [String], memberClassName: String?, memberColumnID: String?
    ) -> NSView {
        let subjectColumns = affinityColumns(forClassName: className)
        let addressColumnIDs = subjectColumns.filter { $0.kind == .addressPills }.map(\.id)
        let usesAnyAddress = !addressColumnIDs.isEmpty
            && Set(subjectColumnIDs) == Set(addressColumnIDs)
        var subjectItems = columnMenuItems(subjectColumns)
        if !addressColumnIDs.isEmpty {
            subjectItems.insert(
                (title: "Any address field", value: Self.anyAddressFieldToken), at: 0)
        }
        let subjectPopup = popup(
            items: subjectItems,
            selected: usesAnyAddress ? Self.anyAddressFieldToken : subjectColumnIDs.first,
            action: #selector(affinitySubjectChanged(_:)), tag: ruleIndex)

        let memberPopup = popup(
            items: [(title: "same class", value: Self.sameClassToken)] + classMenuItems(),
            selected: memberClassName ?? Self.sameClassToken,
            action: #selector(affinityMemberClassChanged(_:)), tag: ruleIndex)

        let effectiveMemberClass = memberClassName ?? className
        let memberColumnPopup = popup(
            items: columnMenuItems(affinityColumns(forClassName: effectiveMemberClass)),
            selected: memberColumnID ?? subjectColumnIDs.first,
            action: #selector(affinityMemberColumnChanged(_:)), tag: ruleIndex)

        return hstack([
            label("   where"), subjectPopup, label("matches a tagged"),
            memberPopup, label("'s"), memberColumnPopup,
        ])
    }

    // MARK: - Actions

    @objc private func addRule(_ sender: NSButton) {
        guard let first = classes.first else { return }
        rules.append(WPTagSuggestionRule(className: first.className, kind: .criteria([])))
        rebuild()
        persist()
    }

    @objc private func removeRule(_ sender: NSButton) {
        guard rules.indices.contains(sender.tag) else { return }
        rules.remove(at: sender.tag)
        rebuild()
        persist()
    }

    @objc private func classChanged(_ sender: NSPopUpButton) {
        guard rules.indices.contains(sender.tag),
              let className = selectedValue(sender)
        else { return }
        // Column IDs are class-scoped, so changing the class invalidates every
        // column the rule named. Resetting is honest; silently keeping ids
        // that can never match is not.
        rules[sender.tag] = WPTagSuggestionRule(
            className: className, kind: emptyKind(like: rules[sender.tag].kind))
        rebuild()
        persist()
    }

    @objc private func kindChanged(_ sender: NSPopUpButton) {
        guard rules.indices.contains(sender.tag) else { return }
        let className = rules[sender.tag].className
        if selectedValue(sender) == Self.criteriaKindToken {
            rules[sender.tag].kind = .criteria([])
        } else {
            let columns = affinityColumns(forClassName: className)
            rules[sender.tag].kind = .memberAffinity(
                subjectColumnIDs: columns.first.map { [$0.id] } ?? [],
                memberClassName: nil, memberColumnID: nil)
        }
        rebuild()
        persist()
    }

    @objc private func addCriterion(_ sender: NSButton) {
        guard rules.indices.contains(sender.tag),
              case .criteria(var criteria) = rules[sender.tag].kind,
              let column = criteriaColumns(forClassName: rules[sender.tag].className).first
        else { return }
        criteria.append(
            WPTagRuleCriterion(columnID: column.id, comparison: .contains, value: ""))
        rules[sender.tag].kind = .criteria(criteria)
        rebuild()
        persist()
    }

    @objc private func removeCriterion(_ sender: NSButton) {
        let (ruleIndex, criterionIndex) = Self.decode(sender.tag)
        guard rules.indices.contains(ruleIndex),
              case .criteria(var criteria) = rules[ruleIndex].kind,
              criteria.indices.contains(criterionIndex)
        else { return }
        criteria.remove(at: criterionIndex)
        rules[ruleIndex].kind = .criteria(criteria)
        rebuild()
        persist()
    }

    @objc private func criterionColumnChanged(_ sender: NSPopUpButton) {
        guard let columnID = selectedValue(sender) else { return }
        updateCriterion(tag: sender.tag) { criterion, _ in criterion.columnID = columnID }
    }

    @objc private func criterionComparisonChanged(_ sender: NSPopUpButton) {
        guard let raw = selectedValue(sender),
              let comparison = WPTagRuleComparison(rawValue: raw)
        else { return }
        updateCriterion(tag: sender.tag) { criterion, _ in criterion.comparison = comparison }
    }

    @objc private func criterionValueChanged(_ sender: NSTextField) {
        updateCriterion(tag: sender.tag, rebuilding: false) { criterion, _ in
            criterion.value = sender.stringValue
        }
    }

    private func updateCriterion(
        tag: Int, rebuilding: Bool = true,
        _ mutate: (inout WPTagRuleCriterion, String) -> Void
    ) {
        let (ruleIndex, criterionIndex) = Self.decode(tag)
        guard rules.indices.contains(ruleIndex),
              case .criteria(var criteria) = rules[ruleIndex].kind,
              criteria.indices.contains(criterionIndex)
        else { return }
        mutate(&criteria[criterionIndex], rules[ruleIndex].className)
        rules[ruleIndex].kind = .criteria(criteria)
        // A value edit must not rebuild: doing so would destroy the field the
        // user is typing in and steal focus mid-edit.
        if rebuilding { rebuild() }
        persist()
    }

    @objc private func affinitySubjectChanged(_ sender: NSPopUpButton) {
        guard rules.indices.contains(sender.tag),
              case .memberAffinity(_, let memberClassName, let memberColumnID)
                = rules[sender.tag].kind
        else { return }
        let className = rules[sender.tag].className
        let columns = affinityColumns(forClassName: className)
        let addressColumnIDs = columns.filter { $0.kind == .addressPills }.map(\.id)
        guard let picked = selectedValue(sender) else { return }
        rules[sender.tag].kind = .memberAffinity(
            subjectColumnIDs: picked == Self.anyAddressFieldToken
                ? addressColumnIDs : [picked],
            memberClassName: memberClassName, memberColumnID: memberColumnID)
        rebuild()
        persist()
    }

    @objc private func affinityMemberClassChanged(_ sender: NSPopUpButton) {
        guard rules.indices.contains(sender.tag),
              case .memberAffinity(let subjectColumnIDs, _, _) = rules[sender.tag].kind
        else { return }
        let picked = selectedValue(sender)
        let memberClassName: String? =
            (picked == Self.sameClassToken || picked == nil) ? nil : picked
        // The member column belongs to the member class, so it resets with it.
        rules[sender.tag].kind = .memberAffinity(
            subjectColumnIDs: subjectColumnIDs,
            memberClassName: memberClassName,
            memberColumnID: affinityColumns(
                forClassName: memberClassName ?? rules[sender.tag].className).first?.id)
        rebuild()
        persist()
    }

    @objc private func affinityMemberColumnChanged(_ sender: NSPopUpButton) {
        guard rules.indices.contains(sender.tag),
              case .memberAffinity(let subjectColumnIDs, let memberClassName, _)
                = rules[sender.tag].kind
        else { return }
        guard let columnID = selectedValue(sender) else { return }
        rules[sender.tag].kind = .memberAffinity(
            subjectColumnIDs: subjectColumnIDs, memberClassName: memberClassName,
            memberColumnID: columnID)
        persist()
    }

    private func emptyKind(like kind: WPTagSuggestionRule.Kind) -> WPTagSuggestionRule.Kind {
        switch kind {
        case .criteria: return .criteria([])
        case .memberAffinity:
            return .memberAffinity(subjectColumnIDs: [], memberClassName: nil, memberColumnID: nil)
        }
    }

    private func persist() {
        let snapshot = rules
        Task {
            do {
                try await workspace.tags.setSuggestionRules(snapshot, on: tag)
                // Rules change what every open window suggests, so repaint them
                // the same way a membership change does.
                workspace.reloadOpenContainers()
            } catch {
                workspace.presentError("Could not save the suggestion rules", error)
            }
        }
    }

    // MARK: - Small AppKit helpers

    /// `NSControl.tag` is one `Int`, and a criterion needs two indices.
    private static func encode(_ ruleIndex: Int, _ criterionIndex: Int) -> Int {
        ruleIndex * 1_000 + criterionIndex
    }

    private static func decode(_ tag: Int) -> (Int, Int) {
        (tag / 1_000, tag % 1_000)
    }

    /// Builds a popup whose every item **carries its own value**, read back
    /// through `representedObject`.
    ///
    /// Never map `indexOfSelectedItem` into the source array here, and never
    /// use `addItem(withTitle:)`: that method *removes* any existing item with
    /// the same title, so two classes sharing a `classDisplayName` ("Notion
    /// Row" and "Calendar Event" are each declared twice) silently shorten the
    /// menu and shift every later index. That is how picking "Message" once
    /// stored `org.wps.imap.mailbox`.
    private func popup(
        items: [(title: String, value: String)], selected: String?,
        action: Selector, tag: Int
    ) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.autoenablesItems = false
        if items.isEmpty {
            popup.menu?.addItem(NSMenuItem(title: "(none)", action: nil, keyEquivalent: ""))
            popup.isEnabled = false
        } else {
            for entry in items {
                let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
                item.representedObject = entry.value
                popup.menu?.addItem(item)
            }
            popup.isEnabled = true
            if let selected,
               let index = items.firstIndex(where: { $0.value == selected })
            {
                popup.selectItem(at: index)
            }
        }
        popup.target = self
        popup.action = action
        popup.tag = tag
        return popup
    }

    /// The identity behind the selected item, never its index.
    private func selectedValue(_ sender: NSPopUpButton) -> String? {
        sender.selectedItem?.representedObject as? String
    }

    /// Class display names are not unique across providers, so disambiguate
    /// the duplicates rather than presenting two identical rows.
    private func classMenuItems() -> [(title: String, value: String)] {
        WPTagRuleMenu.items(
            titles: classes.map(\.displayName), values: classes.map(\.className))
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return field
    }

    private func hstack(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }
}

/// A scroll view's document view must be flipped for content to grow downward
/// from the top; unflipped, a document shorter than the clip view sits at the
/// bottom of it.
private final class FlippedView: NSView {
    override nonisolated var isFlipped: Bool { true }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
