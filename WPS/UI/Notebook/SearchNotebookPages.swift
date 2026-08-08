import AppKit
import WPSKit

/// The Search Folder notebook: **Sources** ("where") and **Criteria** ("what"),
/// ports of V1's `ObjectSearchSourcesPage` / `ObjectSearchCriteriaPage`
/// (`37 §5`).
///
/// They are standard shell pages rather than `ShellObjectProvider` pages for the
/// ADR-0091 reason the Tags and Rules pages are: live scope/class discovery needs
/// the provider registry, which only a `WorkspaceController`-fed page has.

/// Shared mutable query for one open notebook, so an already-built Criteria page
/// rebuilds the moment Sources changes (the V1 `ObjectSearchNotebookModel`
/// shape). Persistence stays read-modify-write on the record.
@MainActor
final class SearchNotebookModel {
    let recordID: String
    let searchURI: ObjectURI
    private(set) var query: ObjectSearchQuery
    private unowned let workspace: WorkspaceController
    var onSourcesChanged: (@MainActor () -> Void)?

    init(
        recordID: String, searchURI: ObjectURI, query: ObjectSearchQuery,
        workspace: WorkspaceController
    ) {
        self.recordID = recordID
        self.searchURI = searchURI
        self.query = query
        self.workspace = workspace
    }

    func setSources(_ sources: [SearchSource]) {
        query.sources = sources
        // Criteria groups for a provider that is no longer a source stay in the
        // payload deliberately: unchecking a provider must not silently discard
        // criteria the owner may re-enable in a moment. They are simply inert
        // (`WPSearchPlanning.slices` only walks sources).
        persist()
        onSourcesChanged?()
    }

    func setGroups(_ groups: [SearchCriteriaGroup]) {
        query.groups = groups
        persist()
    }

    /// The class-independent "Any Object" conditions (`48 §7.3`). Stored beside
    /// the groups, never inside one.
    func setUniversalCriteria(_ criteria: [SearchCriterion]) {
        query.universalCriteria = criteria
        persist()
    }

    private func persist() {
        let query = query
        Task { [weak self] in
            guard let self, let search = workspace.search else { return }
            try? await search.updatePayload(recordID: recordID) { $0.query = query }
            // An open search window reloads and re-runs the search.
            workspace.searchQueryChanged(searchURI)
        }
    }
}

// MARK: - Sources

@MainActor
final class SearchSourcesNotebookPage: NSObject, NotebookPageController,
    NSTableViewDataSource, NSTableViewDelegate
{
    let view: NSView

    private unowned let workspace: WorkspaceController
    private let model: SearchNotebookModel
    private var descriptors: [WPSearchService.ProviderDescriptor] = []
    private var undoSnapshot: [SearchSource]

    private let stack = NSStackView()
    private var providerByButton: [ObjectIdentifier: String] = [:]
    private var scopeByButton: [ObjectIdentifier: (providerID: String, scopeID: String)] = [:]

    private enum RootKind: Hashable { case include, exclude }
    private struct RootListKey: Hashable {
        let providerID: String
        let kind: RootKind
    }

    private var rootKeyByTable: [ObjectIdentifier: RootListKey] = [:]
    private var tableByRootKey: [RootListKey: NSTableView] = [:]
    private var addRootKeyByButton: [ObjectIdentifier: RootListKey] = [:]
    private var removeRootKeyByButton: [ObjectIdentifier: RootListKey] = [:]
    private var removeButtonByRootKey: [RootListKey: NSButton] = [:]
    /// Display names for stored root URIs, resolved live. A root that no longer
    /// resolves is shown as missing rather than hidden, since it keeps no
    /// filtering effect either way (`37 §5.1`).
    private var rootDisplayNames: [String: String] = [:]
    private var missingRoots: Set<String> = []
    /// Scope display names by id, for qualifying a root with the account or
    /// database it lives in (`37 §16.6`).
    private var scopeNames: [String: String] = [:]

    init(model: SearchNotebookModel, workspace: WorkspaceController) {
        self.model = model
        self.workspace = workspace
        self.undoSnapshot = model.query.sources

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: container.trailingAnchor, constant: -4),
        ])
        view = container

        super.init()
        rebuild()
        Task { await loadDescriptors() }
    }

    func pageDidLoad() { undoSnapshot = model.query.sources }
    func undoToSnapshot() { apply(undoSnapshot) }
    func restoreDefaults() { apply([]) }

    private func loadDescriptors() async {
        guard let search = workspace.search else { return }
        descriptors = await search.searchableProviders(query: model.query)
        scopeNames = Dictionary(
            descriptors.flatMap { $0.scopes }.map { ($0.id, $0.displayName) },
            uniquingKeysWith: { first, _ in first })
        rebuild()
        await resolveRootNames()
    }

    private func resolveRootNames() async {
        let roots = Set(model.query.sources.flatMap { $0.includeRoots + $0.excludeRoots })
        for raw in roots where rootDisplayNames[raw] == nil {
            if let object = try? await workspace.resolve(ObjectURI(raw)) {
                rootDisplayNames[raw] = object.title
                missingRoots.remove(raw)
            } else {
                missingRoots.insert(raw)
            }
        }
        for table in tableByRootKey.values { table.reloadData() }
    }

    private func rebuild() {
        for subview in stack.arrangedSubviews {
            stack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        providerByButton = [:]
        scopeByButton = [:]
        rootKeyByTable = [:]
        tableByRootKey = [:]
        addRootKeyByButton = [:]
        removeRootKeyByButton = [:]
        removeButtonByRootKey = [:]

        stack.addArrangedSubview(searchLabel("Sources", bold: true))
        let help = searchLabel(
            "Choose what to search. When every scope is checked, scopes added\n"
                + "later are included automatically.", size: 11)
        help.textColor = .secondaryLabelColor
        stack.addArrangedSubview(help)

        guard !descriptors.isEmpty else {
            let hint = searchLabel("No providers currently support search.", size: 11)
            hint.textColor = .systemOrange
            stack.addArrangedSubview(hint)
            return
        }

        for descriptor in descriptors {
            let source = model.query.sources.first { $0.providerID == descriptor.providerID }
            let providerCheckbox = NSButton(
                checkboxWithTitle: descriptor.displayName,
                target: self, action: #selector(providerToggled(_:)))
            providerCheckbox.state = source == nil ? .off : .on
            providerCheckbox.font = .systemFont(ofSize: 12, weight: .semibold)
            providerByButton[ObjectIdentifier(providerCheckbox)] = descriptor.providerID
            stack.addArrangedSubview(providerCheckbox)

            if descriptor.scopes.isEmpty, source != nil {
                stack.addArrangedSubview(
                    indented(warning("Nothing configured to search yet.")))
            }
            // One scope is equivalent to enabling the provider; several get their
            // own checkboxes (all-checked means nil, i.e. "and any added later").
            if descriptor.scopes.count > 1 {
                let selected = source?.scopeIDs.map(Set.init)
                    ?? Set(descriptor.scopes.map(\.id))
                for scope in descriptor.scopes {
                    let checkbox = NSButton(
                        checkboxWithTitle: scope.displayName,
                        target: self, action: #selector(scopeToggled(_:)))
                    checkbox.state = selected.contains(scope.id) ? .on : .off
                    checkbox.isEnabled = source != nil
                    scopeByButton[ObjectIdentifier(checkbox)] =
                        (descriptor.providerID, scope.id)
                    stack.addArrangedSubview(indented(checkbox))
                }
            }

            if descriptor.scopes.contains(where: \.supportsHierarchy) {
                let hierarchy = NSStackView()
                hierarchy.orientation = .vertical
                hierarchy.alignment = .leading
                hierarchy.spacing = 6
                hierarchy.addArrangedSubview(
                    makeRootList(
                        key: RootListKey(providerID: descriptor.providerID, kind: .include),
                        title: "Search in (and below):",
                        isEnabled: source != nil))
                hierarchy.addArrangedSubview(
                    makeRootList(
                        key: RootListKey(providerID: descriptor.providerID, kind: .exclude),
                        title: "Except in (and below):",
                        isEnabled: source != nil))
                if source != nil, source?.includeRoots.isEmpty == true,
                    descriptor.scopes.contains(where: \.requiresRoot)
                {
                    hierarchy.addArrangedSubview(
                        warning("Choose a folder first — this source contributes nothing."))
                }
                stack.addArrangedSubview(indented(hierarchy, width: 22, alignment: .top))
            }
        }
    }

    private func makeRootList(key: RootListKey, title: String, isEnabled: Bool) -> NSView {
        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 4
        listStack.addArrangedSubview(searchLabel(title, size: 11))

        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("root"))
        column.width = 340
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 20
        table.allowsMultipleSelection = true
        table.isEnabled = isEnabled
        table.dataSource = self
        table.delegate = self
        rootKeyByTable[ObjectIdentifier(table)] = key
        tableByRootKey[key] = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: 355).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 54).isActive = true
        listStack.addArrangedSubview(scroll)

        let add = NSButton(title: "Add…", target: self, action: #selector(addRoot(_:)))
        add.controlSize = .small
        add.isEnabled = isEnabled
        addRootKeyByButton[ObjectIdentifier(add)] = key
        let remove = NSButton(title: "Remove", target: self, action: #selector(removeRoots(_:)))
        remove.controlSize = .small
        remove.isEnabled = false
        removeRootKeyByButton[ObjectIdentifier(remove)] = key
        removeButtonByRootKey[key] = remove
        let buttons = NSStackView(views: [add, remove])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        listStack.addArrangedSubview(buttons)
        return listStack
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        guard let key = rootKeyByTable[ObjectIdentifier(tableView)] else { return 0 }
        return roots(for: key).count
    }

    func tableView(
        _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
    ) -> NSView? {
        guard let key = rootKeyByTable[ObjectIdentifier(tableView)] else { return nil }
        let roots = roots(for: key)
        guard roots.indices.contains(row) else { return nil }
        let raw = roots[row]
        let identifier = NSUserInterfaceItemIdentifier("search-root")
        let label = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField
            ?? NSTextField(labelWithString: "")
        label.identifier = identifier
        label.font = .systemFont(ofSize: 11)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = raw
        // "Cendio ▸ INBOX", not a bare "INBOX": with several accounts configured
        // the folder name alone is ambiguous, and that ambiguity is what hid the
        // dropped-account bug (`37 §16.6`).
        let scopeID = workspace.search?.scopeID(forRoot: raw, providerID: key.providerID)
        let isWholeScope = scopeID == raw
        label.stringValue = WPSearchRootLabel.text(
            scopeName: scopeID.flatMap { scopeNames[$0] },
            title: isWholeScope ? nil : rootDisplayNames[raw],
            isWholeScope: isWholeScope,
            isMissing: missingRoots.contains(raw),
            fallback: raw)
        if missingRoots.contains(raw) {
            label.textColor = .systemOrange
        } else {
            label.textColor = rootDisplayNames[raw] == nil && !isWholeScope
                ? .secondaryLabelColor : .labelColor
        }
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView,
            let key = rootKeyByTable[ObjectIdentifier(table)]
        else { return }
        removeButtonByRootKey[key]?.isEnabled = !table.selectedRowIndexes.isEmpty
    }

    private func roots(for key: RootListKey) -> [String] {
        guard let source = model.query.sources.first(where: { $0.providerID == key.providerID })
        else { return [] }
        return key.kind == .include ? source.includeRoots : source.excludeRoots
    }

    // MARK: Actions

    @objc private func addRoot(_ sender: NSButton) {
        guard let key = addRootKeyByButton[ObjectIdentifier(sender)],
            let descriptor = descriptors.first(where: { $0.providerID == key.providerID }),
            model.query.sources.contains(where: { $0.providerID == key.providerID }),
            let window = view.window
        else { return }
        Task { [weak self] in
            guard let self,
                let selection = await SearchContainerBrowser.present(
                    workspace: workspace, providerID: key.providerID,
                    providerDisplayName: descriptor.displayName, in: window)
            else { return }
            let raw = selection.uri.rawValue
            // Just the object's own title: the scope qualifier is added at draw
            // time, so a row added now and the same row after a relaunch read
            // identically (rather than one carrying the picker's full breadcrumb).
            rootDisplayNames[raw] = selection.title
            var sources = model.query.sources
            guard let index = sources.firstIndex(where: { $0.providerID == key.providerID })
            else { return }
            if key.kind == .include {
                if !sources[index].includeRoots.contains(raw) {
                    sources[index].includeRoots.append(raw)
                }
            } else if !sources[index].excludeRoots.contains(raw) {
                sources[index].excludeRoots.append(raw)
            }
            apply(sources)
        }
    }

    @objc private func removeRoots(_ sender: NSButton) {
        guard let key = removeRootKeyByButton[ObjectIdentifier(sender)],
            let table = tableByRootKey[key]
        else { return }
        let current = roots(for: key)
        let removed = Set(table.selectedRowIndexes.compactMap {
            current.indices.contains($0) ? current[$0] : nil
        })
        guard !removed.isEmpty else { return }
        var sources = model.query.sources
        guard let index = sources.firstIndex(where: { $0.providerID == key.providerID })
        else { return }
        if key.kind == .include {
            sources[index].includeRoots.removeAll { removed.contains($0) }
        } else {
            sources[index].excludeRoots.removeAll { removed.contains($0) }
        }
        apply(sources)
    }

    @objc private func providerToggled(_ sender: NSButton) {
        guard let providerID = providerByButton[ObjectIdentifier(sender)] else { return }
        var sources = model.query.sources
        if sender.state == .on {
            guard !sources.contains(where: { $0.providerID == providerID }) else { return }
            sources.append(SearchSource(providerID: providerID))
        } else {
            sources.removeAll { $0.providerID == providerID }
        }
        apply(sources)
    }

    @objc private func scopeToggled(_ sender: NSButton) {
        guard let identity = scopeByButton[ObjectIdentifier(sender)],
            let descriptor = descriptors.first(where: { $0.providerID == identity.providerID }),
            let index = model.query.sources.firstIndex(where: {
                $0.providerID == identity.providerID
            })
        else { return }
        var sources = model.query.sources
        let allIDs = Set(descriptor.scopes.map(\.id))
        var selected = sources[index].scopeIDs.map(Set.init) ?? allIDs
        if sender.state == .on { selected.insert(identity.scopeID) }
        else { selected.remove(identity.scopeID) }
        // All checked collapses to nil, which is what auto-includes scopes added
        // later (the kit's documented meaning).
        sources[index].scopeIDs = selected == allIDs
            ? nil : descriptor.scopes.compactMap { selected.contains($0.id) ? $0.id : nil }
        apply(sources)
    }

    private func apply(_ sources: [SearchSource]) {
        model.setSources(sources)
        rebuild()
        Task { await resolveRootNames() }
    }
}

// MARK: - Criteria

@MainActor
final class SearchCriteriaNotebookPage: NSObject, NotebookPageController {
    let view: NSView

    private unowned let workspace: WorkspaceController
    private let model: SearchNotebookModel
    private var undoSnapshot: [SearchCriteriaGroup]
    private var undoUniversalSnapshot: [SearchCriterion]
    /// Field vocabularies by (providerID, typeID), including the per-scope
    /// fields of the currently selected scopes (`37 §5.2`).
    private var fieldsByClass: [String: [SearchFieldDescriptor]] = [:]
    private var classesByProvider: [String: [SearchClassDescriptor]] = [:]
    private var providerNames: [String: String] = [:]

    private let stack = NSStackView()
    /// Which (group index, criterion index) each control edits.
    private var criterionByControl: [ObjectIdentifier: (group: Int, row: Int)] = [:]
    private var groupByControl: [ObjectIdentifier: Int] = [:]
    /// Which universal-criterion row each control edits. A separate map from
    /// `criterionByControl` on purpose: the "Any Object" rows are not members of
    /// any group, and conflating the two would be one `if` away from writing a
    /// universal condition into a Match-Any group — which would OR it and widen
    /// the search instead of narrowing it (`48 §7.1`).
    private var universalRowByControl: [ObjectIdentifier: Int] = [:]
    private var addClassByButton: [ObjectIdentifier: (providerID: String, typeID: String)] = [:]
    /// The wildcard note under a substring-only criterion's value field, kept per
    /// value control so typing can reveal it without a rebuild (ADR-0102).
    private var substringNoteByControl: [ObjectIdentifier: NSTextField] = [:]

    init(model: SearchNotebookModel, workspace: WorkspaceController) {
        self.model = model
        self.workspace = workspace
        self.undoSnapshot = model.query.groups
        self.undoUniversalSnapshot = model.query.universalCriteria

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: container.trailingAnchor, constant: -4),
        ])
        view = container

        super.init()
        rebuild()
        Task { await loadVocabularies() }
        model.onSourcesChanged = { [weak self] in
            Task { await self?.loadVocabularies() }
        }
    }

    func pageDidLoad() {
        undoSnapshot = model.query.groups
        undoUniversalSnapshot = model.query.universalCriteria
    }

    func undoToSnapshot() {
        model.setUniversalCriteria(undoUniversalSnapshot)
        apply(undoSnapshot)
    }

    func restoreDefaults() {
        model.setUniversalCriteria([])
        apply([])
    }

    private static func key(_ providerID: String, _ typeID: String) -> String {
        "\(providerID)\u{0}\(typeID)"
    }

    private func loadVocabularies() async {
        guard let search = workspace.search else { return }
        let descriptors = await search.searchableProviders(query: model.query)
        classesByProvider = [:]
        providerNames = [:]
        fieldsByClass = [:]
        for descriptor in descriptors
        where model.query.sources.contains(where: { $0.providerID == descriptor.providerID }) {
            classesByProvider[descriptor.providerID] = descriptor.classes
            providerNames[descriptor.providerID] = descriptor.displayName
            guard let source = model.query.sources.first(where: {
                $0.providerID == descriptor.providerID
            }) else { continue }
            for classDescriptor in descriptor.classes {
                fieldsByClass[Self.key(descriptor.providerID, classDescriptor.typeID)] =
                    await search.fields(
                        providerID: descriptor.providerID,
                        typeID: classDescriptor.typeID, source: source)
            }
        }
        rebuild()
    }

    private func rebuild() {
        for subview in stack.arrangedSubviews {
            stack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        criterionByControl = [:]
        groupByControl = [:]
        addClassByButton = [:]
        substringNoteByControl = [:]
        universalRowByControl = [:]

        stack.addArrangedSubview(searchLabel("Criteria", bold: true))
        guard !classesByProvider.isEmpty else {
            let hint = searchLabel("Enable a source first, on the Sources page.", size: 11)
            hint.textColor = .systemOrange
            stack.addArrangedSubview(hint)
            return
        }
        let help = searchLabel(
            "Text matches use * for any run of characters and ? for one.\n"
                + "Dates and numbers take a range; either end may be left empty.",
            size: 11)
        help.textColor = .secondaryLabelColor
        stack.addArrangedSubview(help)

        // Above the per-class groups, because it applies to all of them.
        stack.addArrangedSubview(universalSectionView())

        for (groupIndex, group) in model.query.groups.enumerated() {
            guard classesByProvider[group.providerID]?.contains(where: {
                $0.typeID == group.typeID
            }) == true else { continue }
            stack.addArrangedSubview(groupView(group, index: groupIndex))
        }

        // One "add a criteria group" button per searchable class of every enabled
        // source, so the gesture names what it will search.
        for (providerID, classes) in classesByProvider.sorted(by: { $0.key < $1.key }) {
            for classDescriptor in classes {
                let title = "Add \(classDescriptor.displayName) criteria…"
                let button = NSButton(
                    title: title, target: self, action: #selector(addGroup(_:)))
                button.controlSize = .small
                addClassByButton[ObjectIdentifier(button)] =
                    (providerID, classDescriptor.typeID)
                stack.addArrangedSubview(button)
            }
        }
    }

    /// The fixed **"Any Object"** section (`48 §7.3`): rows of
    /// field (Created/Updated) / operator / value, using the same date controls a
    /// per-class date criterion uses.
    ///
    /// It has no Match-all/Match-any control by design — the conjunction is
    /// always AND. A date window is a narrowing, and an OR of two narrowings is
    /// not one.
    private func universalSectionView() -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6

        box.addArrangedSubview(searchLabel("Any Object", bold: true, size: 11))
        let note = searchLabel(
            "Applies to every result, whatever its class. Objects without the\n"
                + "date never match.",
            size: 11)
        note.textColor = .secondaryLabelColor
        box.addArrangedSubview(note)

        for (index, criterion) in model.query.universalCriteria.enumerated() {
            box.addArrangedSubview(universalRow(criterion, index: index))
        }
        let add = NSButton(
            title: "Add date condition", target: self, action: #selector(addUniversalRow(_:)))
        add.controlSize = .small
        box.addArrangedSubview(add)
        return indented(box, width: 10, alignment: .top)
    }

    private func universalRow(_ criterion: SearchCriterion, index: Int) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6

        let fields = WPUniversalDateField.allCases
        let fieldPopup = NSPopUpButton()
        for field in fields { fieldPopup.addItem(withTitle: field.displayName) }
        if let selected = fields.firstIndex(where: { $0.id == criterion.fieldID }) {
            fieldPopup.selectItem(at: selected)
        }
        fieldPopup.controlSize = .small
        fieldPopup.target = self
        fieldPopup.action = #selector(universalFieldChanged(_:))
        universalRowByControl[ObjectIdentifier(fieldPopup)] = index
        row.addArrangedSubview(fieldPopup)

        let operators = SearchOperator.operators(for: .date)
        let opPopup = NSPopUpButton()
        for op in operators { opPopup.addItem(withTitle: op.displayName) }
        if let selected = operators.firstIndex(of: criterion.op) {
            opPopup.selectItem(at: selected)
        }
        opPopup.controlSize = .small
        opPopup.target = self
        opPopup.action = #selector(universalOperatorChanged(_:))
        universalRowByControl[ObjectIdentifier(opPopup)] = index
        row.addArrangedSubview(opPopup)

        let value = NSTextField(string: criterion.value)
        value.controlSize = .small
        value.placeholderString = criterion.op == .withinLast ? "hours" : "YYYY/MM/DD"
        value.widthAnchor.constraint(equalToConstant: 100).isActive = true
        value.target = self
        value.action = #selector(universalValueChanged(_:))
        universalRowByControl[ObjectIdentifier(value)] = index
        row.addArrangedSubview(value)

        if criterion.op.isRange {
            row.addArrangedSubview(searchLabel("to", size: 11))
            let upper = NSTextField(string: criterion.secondValue ?? "")
            upper.controlSize = .small
            upper.placeholderString = "YYYY/MM/DD"
            upper.widthAnchor.constraint(equalToConstant: 100).isActive = true
            upper.target = self
            upper.action = #selector(universalSecondValueChanged(_:))
            universalRowByControl[ObjectIdentifier(upper)] = index
            row.addArrangedSubview(upper)
        }

        let remove = NSButton(title: "–", target: self, action: #selector(removeUniversalRow(_:)))
        remove.controlSize = .small
        universalRowByControl[ObjectIdentifier(remove)] = index
        row.addArrangedSubview(remove)
        return row
    }

    @objc private func addUniversalRow(_ sender: NSButton) {
        var criteria = model.query.universalCriteria
        criteria.append(
            SearchCriterion(
                fieldID: WPUniversalDateField.updated.id, op: .withinLast, value: ""))
        applyUniversal(criteria)
    }

    @objc private func removeUniversalRow(_ sender: NSButton) {
        guard let index = universalRowByControl[ObjectIdentifier(sender)] else { return }
        var criteria = model.query.universalCriteria
        guard criteria.indices.contains(index) else { return }
        criteria.remove(at: index)
        applyUniversal(criteria)
    }

    @objc private func universalFieldChanged(_ sender: NSPopUpButton) {
        guard let index = universalRowByControl[ObjectIdentifier(sender)] else { return }
        let fields = WPUniversalDateField.allCases
        guard fields.indices.contains(sender.indexOfSelectedItem) else { return }
        var criteria = model.query.universalCriteria
        guard criteria.indices.contains(index) else { return }
        // Both universal fields are dates, so the operator and values stay valid —
        // unlike the per-class field popup, which resets them because a different
        // field may have a different value kind.
        criteria[index].fieldID = fields[sender.indexOfSelectedItem].id
        applyUniversal(criteria)
    }

    @objc private func universalOperatorChanged(_ sender: NSPopUpButton) {
        guard let index = universalRowByControl[ObjectIdentifier(sender)] else { return }
        let operators = SearchOperator.operators(for: .date)
        guard operators.indices.contains(sender.indexOfSelectedItem) else { return }
        var criteria = model.query.universalCriteria
        guard criteria.indices.contains(index) else { return }
        let op = operators[sender.indexOfSelectedItem]
        criteria[index].op = op
        // "within last 30" and "between 30 and …" mean nothing alike, so the
        // values are cleared rather than silently reinterpreted.
        criteria[index].value = ""
        criteria[index].secondValue = nil
        applyUniversal(criteria)
    }

    @objc private func universalValueChanged(_ sender: NSTextField) {
        guard let index = universalRowByControl[ObjectIdentifier(sender)] else { return }
        var criteria = model.query.universalCriteria
        guard criteria.indices.contains(index) else { return }
        criteria[index].value = sender.stringValue
        // No rebuild while typing: it would tear the field out from under the
        // cursor (the same rule the per-class value field follows).
        model.setUniversalCriteria(criteria)
    }

    @objc private func universalSecondValueChanged(_ sender: NSTextField) {
        guard let index = universalRowByControl[ObjectIdentifier(sender)] else { return }
        var criteria = model.query.universalCriteria
        guard criteria.indices.contains(index) else { return }
        criteria[index].secondValue = sender.stringValue
        model.setUniversalCriteria(criteria)
    }

    private func applyUniversal(_ criteria: [SearchCriterion]) {
        model.setUniversalCriteria(criteria)
        rebuild()
    }

    private func groupView(_ group: SearchCriteriaGroup, index: Int) -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6

        let className = classesByProvider[group.providerID]?
            .first { $0.typeID == group.typeID }?.displayName ?? group.typeID
        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 6
        header.addArrangedSubview(
            searchLabel(
                "\(providerNames[group.providerID] ?? group.providerID) · \(className)",
                bold: true, size: 11))
        let conjunction = NSPopUpButton()
        conjunction.addItems(withTitles: ["Match all", "Match any"])
        conjunction.selectItem(at: group.conjunction == .all ? 0 : 1)
        conjunction.controlSize = .small
        conjunction.target = self
        conjunction.action = #selector(conjunctionChanged(_:))
        groupByControl[ObjectIdentifier(conjunction)] = index
        header.addArrangedSubview(conjunction)
        let removeGroup = NSButton(
            title: "Remove", target: self, action: #selector(removeGroup(_:)))
        removeGroup.controlSize = .small
        groupByControl[ObjectIdentifier(removeGroup)] = index
        header.addArrangedSubview(removeGroup)
        box.addArrangedSubview(header)

        let fields = fieldsByClass[Self.key(group.providerID, group.typeID)] ?? []
        for (rowIndex, criterion) in group.criteria.enumerated() {
            box.addArrangedSubview(
                criterionRow(criterion, fields: fields, group: index, row: rowIndex))
        }
        if group.criteria.isEmpty {
            box.addArrangedSubview(
                warning("An empty group matches nothing — add a condition."))
        }
        let add = NSButton(title: "Add condition", target: self, action: #selector(addRow(_:)))
        add.controlSize = .small
        groupByControl[ObjectIdentifier(add)] = index
        box.addArrangedSubview(add)
        return indented(box, width: 10, alignment: .top)
    }

    private func criterionRow(
        _ criterion: SearchCriterion, fields: [SearchFieldDescriptor], group: Int, row: Int
    ) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6

        let fieldPopup = NSPopUpButton()
        for field in fields { fieldPopup.addItem(withTitle: field.displayName) }
        if let selected = fields.firstIndex(where: { $0.id == criterion.fieldID }) {
            fieldPopup.selectItem(at: selected)
        } else if !fields.isEmpty {
            // A criterion naming a field this scope selection no longer offers:
            // keep it visible and selectable rather than silently rewriting it.
            fieldPopup.addItem(withTitle: "\(criterion.fieldID) (not available)")
            fieldPopup.selectItem(at: fieldPopup.numberOfItems - 1)
        }
        fieldPopup.controlSize = .small
        fieldPopup.target = self
        fieldPopup.action = #selector(fieldChanged(_:))
        criterionByControl[ObjectIdentifier(fieldPopup)] = (group, row)
        stack.addArrangedSubview(fieldPopup)

        let field = fields.first { $0.id == criterion.fieldID }
        let kind = field?.valueKind ?? .text
        // A substring-only field (IMAP's Message Text) reads "contains", so the
        // row never invites the glob its backend cannot honor (ADR-0102).
        let substringOnly = field?.isSubstringOnly ?? false
        let operators = SearchOperator.operators(for: kind)
        let opPopup = NSPopUpButton()
        for op in operators {
            opPopup.addItem(withTitle: op.displayName(substringOnly: substringOnly))
        }
        if let selected = operators.firstIndex(of: criterion.op) {
            opPopup.selectItem(at: selected)
        }
        opPopup.controlSize = .small
        opPopup.target = self
        opPopup.action = #selector(operatorChanged(_:))
        criterionByControl[ObjectIdentifier(opPopup)] = (group, row)
        stack.addArrangedSubview(opPopup)

        var note: NSTextField?
        if !criterion.op.isValueless {
            let value = NSTextField(string: criterion.value)
            value.controlSize = .small
            if kind == .date {
                value.placeholderString = "YYYY/MM/DD"
            } else if substringOnly {
                value.placeholderString = "text to contain"
            }
            value.widthAnchor.constraint(equalToConstant: kind == .text ? 170 : 100).isActive = true
            value.target = self
            value.action = #selector(valueChanged(_:))
            criterionByControl[ObjectIdentifier(value)] = (group, row)
            stack.addArrangedSubview(value)

            // A wildcard here cannot be honored, and silently searching for the
            // character itself is what made Message Text look broken: say so
            // instead (ADR-0102). Hidden until the value earns it — an
            // `isHidden` subview leaves an `NSStackView` layout entirely.
            if substringOnly {
                let label = warning(
                    "\(field?.displayName ?? "This field") is a substring search — "
                        + "? and an inner * match those characters literally.")
                label.isHidden = !SearchSubstringValue.unsupportedWildcards(criterion.value)
                substringNoteByControl[ObjectIdentifier(value)] = label
                note = label
            }

            if criterion.op.isRange {
                stack.addArrangedSubview(searchLabel("to", size: 11))
                let upper = NSTextField(string: criterion.secondValue ?? "")
                upper.controlSize = .small
                upper.placeholderString = kind == .date ? "YYYY/MM/DD" : nil
                upper.widthAnchor.constraint(equalToConstant: 100).isActive = true
                upper.target = self
                upper.action = #selector(secondValueChanged(_:))
                criterionByControl[ObjectIdentifier(upper)] = (group, row)
                stack.addArrangedSubview(upper)
            }
        }

        let remove = NSButton(title: "–", target: self, action: #selector(removeRow(_:)))
        remove.controlSize = .small
        criterionByControl[ObjectIdentifier(remove)] = (group, row)
        stack.addArrangedSubview(remove)
        guard let note else { return stack }
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        column.addArrangedSubview(stack)
        column.addArrangedSubview(note)
        return column
    }

    // MARK: Actions

    @objc private func addGroup(_ sender: NSButton) {
        guard let identity = addClassByButton[ObjectIdentifier(sender)] else { return }
        let fields = fieldsByClass[Self.key(identity.providerID, identity.typeID)] ?? []
        var groups = model.query.groups
        groups.append(
            SearchCriteriaGroup(
                providerID: identity.providerID, typeID: identity.typeID,
                conjunction: .all,
                criteria: fields.first.map { [defaultCriterion(for: $0)] } ?? []))
        apply(groups)
    }

    @objc private func removeGroup(_ sender: NSButton) {
        guard let index = groupByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(index) else { return }
        groups.remove(at: index)
        apply(groups)
    }

    @objc private func conjunctionChanged(_ sender: NSPopUpButton) {
        guard let index = groupByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(index) else { return }
        groups[index].conjunction = sender.indexOfSelectedItem == 0 ? .all : .any
        apply(groups)
    }

    @objc private func addRow(_ sender: NSButton) {
        guard let index = groupByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(index) else { return }
        let fields = fieldsByClass[Self.key(groups[index].providerID, groups[index].typeID)] ?? []
        guard let field = fields.first else { return }
        groups[index].criteria.append(defaultCriterion(for: field))
        apply(groups)
    }

    @objc private func removeRow(_ sender: NSButton) {
        guard let target = criterionByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(target.group),
            groups[target.group].criteria.indices.contains(target.row)
        else { return }
        groups[target.group].criteria.remove(at: target.row)
        apply(groups)
    }

    @objc private func fieldChanged(_ sender: NSPopUpButton) {
        guard let target = criterionByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(target.group),
            groups[target.group].criteria.indices.contains(target.row)
        else { return }
        let fields = fieldsByClass[
            Self.key(groups[target.group].providerID, groups[target.group].typeID)] ?? []
        guard fields.indices.contains(sender.indexOfSelectedItem) else { return }
        // A different field may have a different value kind, so the operator and
        // both values are reset rather than left meaning something else.
        groups[target.group].criteria[target.row] =
            defaultCriterion(for: fields[sender.indexOfSelectedItem])
        apply(groups)
    }

    @objc private func operatorChanged(_ sender: NSPopUpButton) {
        guard let target = criterionByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(target.group),
            groups[target.group].criteria.indices.contains(target.row)
        else { return }
        let criterion = groups[target.group].criteria[target.row]
        let fields = fieldsByClass[
            Self.key(groups[target.group].providerID, groups[target.group].typeID)] ?? []
        let kind = fields.first { $0.id == criterion.fieldID }?.valueKind ?? .text
        let operators = SearchOperator.operators(for: kind)
        guard operators.indices.contains(sender.indexOfSelectedItem) else { return }
        groups[target.group].criteria[target.row].op = operators[sender.indexOfSelectedItem]
        apply(groups)
    }

    @objc private func valueChanged(_ sender: NSTextField) {
        guard let target = criterionByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(target.group),
            groups[target.group].criteria.indices.contains(target.row)
        else { return }
        groups[target.group].criteria[target.row].value = sender.stringValue
        // No rebuild: retyping must not tear the field out from under the cursor —
        // so the wildcard note is toggled in place instead.
        substringNoteByControl[ObjectIdentifier(sender)]?.isHidden =
            !SearchSubstringValue.unsupportedWildcards(sender.stringValue)
        model.setGroups(groups)
    }

    @objc private func secondValueChanged(_ sender: NSTextField) {
        guard let target = criterionByControl[ObjectIdentifier(sender)] else { return }
        var groups = model.query.groups
        guard groups.indices.contains(target.group),
            groups[target.group].criteria.indices.contains(target.row)
        else { return }
        groups[target.group].criteria[target.row].secondValue = sender.stringValue
        model.setGroups(groups)
    }

    private func defaultCriterion(for field: SearchFieldDescriptor) -> SearchCriterion {
        SearchCriterion(
            fieldID: field.id,
            op: SearchOperator.operators(for: field.valueKind).first ?? .matches,
            value: "")
    }

    private func apply(_ groups: [SearchCriteriaGroup]) {
        model.setGroups(groups)
        rebuild()
    }
}

// MARK: - Shared small helpers

@MainActor
private func searchLabel(
    _ text: String, bold: Bool = false, size: CGFloat = 12
) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
    return label
}

@MainActor
private func warning(_ text: String) -> NSTextField {
    let label = searchLabel(text, size: 11)
    label.textColor = .systemOrange
    return label
}

@MainActor
private func indented(
    _ view: NSView, width: CGFloat = 18, alignment: NSLayoutConstraint.Attribute = .centerY
) -> NSView {
    let spacer = NSView()
    spacer.translatesAutoresizingMaskIntoConstraints = false
    spacer.widthAnchor.constraint(equalToConstant: width).isActive = true
    let row = NSStackView(views: [spacer, view])
    row.orientation = .horizontal
    row.alignment = alignment == .top ? .top : .centerY
    row.spacing = 0
    return row
}
