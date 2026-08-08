import AppKit
import WPSKit

/// Shell-owned pages selected by capabilities, in the V2 notebook order.
@MainActor
enum StandardNotebookPages {
    static func pages(
        for object: WPObject, workspace: WorkspaceController
    ) -> [ProviderNotebookPage] {
        guard object.capabilities.contains(.properties) else { return [] }

        var pages = [
            ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(id: "org.wps.page.icon", title: "Icon"),
                makeController: { IconPageController(object: object, workspace: workspace) })
        ]
        if object.capabilities.contains(.shadowable), !object.capabilities.contains(.template) {
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(id: "org.wps.page.tags", title: "Tags"),
                makeController: { TagsNotebookPage(object: object, workspace: workspace) }))
        }
        // The Rules page lives here rather than in `ShellObjectProvider`
        // (which `32 §7` proposed) for the same reason the Tags page does: a
        // standard page is handed the `WorkspaceController`, and the editor
        // needs the class manager and the snapshot store's column registry.
        // A template tag has nothing to suggest for yet.
        if let tag = object as? WPTag, !object.capabilities.contains(.template) {
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.page.tag-rules", title: "Rules"),
                makeController: { TagRulesNotebookPage(tag: tag, workspace: workspace) }))
        }
        // Sources and Criteria live here for the same ADR-0091 reason the Rules
        // page does: live scope/class discovery needs the provider registry a
        // standard page is handed (`37 §5`). A template has nothing to search yet.
        if let search = object as? WPSavedSearch, !object.capabilities.contains(.template) {
            // One model per notebook, so an open Criteria page rebuilds the
            // instant Sources changes.
            let model = SearchNotebookModel(
                recordID: search.recordID, searchURI: search.uri,
                query: search.payload.query, workspace: workspace)
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.page.search-sources", title: "Sources"),
                makeController: {
                    SearchSourcesNotebookPage(model: model, workspace: workspace)
                }))
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.page.search-criteria", title: "Criteria"),
                makeController: {
                    SearchCriteriaNotebookPage(model: model, workspace: workspace)
                }))
        }
        // Source and Filter live here for the same ADR-0091 reason: listing the
        // eligible sources needs the INI store, and naming the default model
        // needs the LLM registry — both reached only through the workspace a
        // standard page is handed (`54 §5`). A template has nothing to analyse.
        if let analysis = object as? WPAnalysis, !object.capabilities.contains(.template) {
            // One model per notebook, so the two pages cannot write over each
            // other's half of the payload.
            let model = AnalysisNotebookModel(
                recordID: analysis.recordID, analysisURI: analysis.uri,
                payload: analysis.payload, workspace: workspace)
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.page.analysis-source", title: "Source"),
                makeController: {
                    AnalysisSourceNotebookPage(model: model, workspace: workspace)
                }))
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.page.analysis-filter", title: "Filter"),
                makeController: {
                    AnalysisFilterNotebookPage(model: model, workspace: workspace)
                }))
            // The report task (`55 §5.1`), third: read the source, narrow it,
            // then say what to do with what is left.
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.page.analysis-report", title: "Analysis"),
                makeController: {
                    AnalysisReportNotebookPage(model: model, workspace: workspace)
                }))
        }
        // Calendars lives here for the same ADR-0091 reason: live account and
        // calendar discovery needs the provider registry a standard page is handed
        // (`49 §7`). A template has nothing to show yet.
        if let calendarView = object as? WPCalendarView,
           !object.capabilities.contains(.template) {
            let model = CalendarNotebookModel(
                recordID: calendarView.recordID, viewURI: calendarView.uri,
                payload: calendarView.payload, workspace: workspace)
            pages.append(ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.page.calendars", title: "Calendars"),
                makeController: { CalendarNotebookPage(model: model) }))
        }
        if object.capabilities.contains(.container), object is any WPContainer {
            pages.append(
                ProviderNotebookPage(
                    descriptor: NotebookPageDescriptor(id: "org.wps.page.view", title: "View"),
                    minorPages: [
                        ProviderNotebookMinorPage(
                            id: "org.wps.page.view.general", accessibleTitle: "View",
                            makeController: {
                                ViewPageController(object: object, workspace: workspace)
                            }),
                        ProviderNotebookMinorPage(
                            id: "org.wps.page.view.details", accessibleTitle: "Details View",
                            makeController: {
                                DetailsViewPageController(object: object, workspace: workspace)
                            }),
                    ]))
            pages.append(
                ProviderNotebookPage(
                    descriptor: NotebookPageDescriptor(id: "org.wps.page.sort", title: "Sort"),
                    makeController: {
                        SortPageController(object: object, workspace: workspace)
                    }))
            pages.append(
                ProviderNotebookPage(
                    descriptor: NotebookPageDescriptor(
                        id: "org.wps.page.window", title: "Window"),
                    makeController: {
                        WindowPageController(object: object, workspace: workspace)
                    }))
        }
        return pages
    }
}

// MARK: - Shared layout helpers

@MainActor
private func makeLabel(_ text: String, bold: Bool = false, size: CGFloat = 12) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = bold
        ? NSFont.systemFont(ofSize: size, weight: .bold)
        : NSFont.systemFont(ofSize: size)
    label.textColor = .black
    return label
}

@MainActor
private func makePageView(stacking views: [NSView], spacing: CGFloat = 10) -> NSView {
    let container = NSView()
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    stack.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
        stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
        stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -4),
    ])
    return container
}

@MainActor
private func makeVerticalStack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    return stack
}

@MainActor
private func presentSettingsError(_ error: Error, workspace: WorkspaceController) {
    workspace.presentError("Could not save folder properties", error)
}

// MARK: - Icon page

/// Object identity and icon preview. When the object supports `.rename`, the name
/// is an editable standard `NSTextField` (WPS instant-apply): because it uses the
/// window field editor, copy/paste/undo/select-all all work natively. Custom icons
/// are deferred, so Undo/Default have no state to change here.
@MainActor
final class IconPageController: NSObject, NotebookPageController, NSTextFieldDelegate {
    let view: NSView
    private let object: WPObject
    private unowned let workspace: WorkspaceController
    private var nameField: NSTextField?

    init(object: WPObject, workspace: WorkspaceController) {
        self.object = object
        self.workspace = workspace

        let iconView = NSImageView()
        iconView.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 64),
            iconView.heightAnchor.constraint(equalToConstant: 64),
        ])

        let nameView: NSView
        let field: NSTextField?
        if object.capabilities.contains(.rename) {
            let f = NSTextField(string: object.title)
            f.font = NSFont.systemFont(ofSize: 13, weight: .bold)
            f.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
            nameView = f
            field = f
        } else {
            nameView = makeLabel(object.title, bold: true, size: 13)
            field = nil
        }

        let topRow = NSStackView(views: [iconView, nameView])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 14

        let grid = NSGridView(views: [
            [makeLabel("Class:", bold: true), makeLabel(object.className)],
            [makeLabel("Provider:", bold: true), makeLabel(object.providerID)],
            [makeLabel("Location:", bold: true), makeLabel(object.uri.rawValue)],
        ])
        grid.rowSpacing = 4
        grid.columnSpacing = 10
        view = makePageView(stacking: [topRow, grid], spacing: 18)

        nameField = field
        super.init()
        field?.delegate = self

        Task { [iconView] in
            iconView.image = await object.icon(size: 64)
        }
    }

    /// Instant-apply rename on commit (Return) or focus loss, matching the WPS
    /// no-OK/Cancel model. Empty input reverts to the current title.
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = nameField else { return }
        let entered = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entered.isEmpty else {
            field.stringValue = object.title
            return
        }
        guard entered != object.title else { return }
        let object = self.object
        Task { await workspace.renameFromProperties(object, to: entered) }
    }

    func pageDidLoad() {}
    func undoToSnapshot() {}
    func restoreDefaults() {}
}

// MARK: - View page

@MainActor
final class ViewPageController: NSObject, NotebookPageController {
    let view: NSView
    private let object: WPObject
    private unowned let workspace: WorkspaceController
    private var sizeButtons: [NSButton] = []
    private let iconViewButton: NSButton
    private let detailsViewButton: NSButton
    private let viewModeStack: NSStackView
    private var paneViewButtons: [String: NSButton] = [:]
    private var snapshotViewMode: String?
    private var snapshotIconSize = 48
    /// Only present for a `WPTag` (`30 §6`); instant-apply like every other
    /// control on this page.
    private var groupByTypeButton: NSButton?
    private var snapshotGroupByType = true

    private static let sizes = [32, 48, 64]

    init(object: WPObject, workspace: WorkspaceController) {
        self.object = object
        self.workspace = workspace

        iconViewButton = NSButton(radioButtonWithTitle: "Icon view", target: nil, action: nil)
        detailsViewButton = NSButton(
            radioButtonWithTitle: "Details view", target: nil, action: nil)
        iconViewButton.identifier = NSUserInterfaceItemIdentifier(ContainerViewMode.icon.rawValue)
        detailsViewButton.identifier = NSUserInterfaceItemIdentifier(ContainerViewMode.details.rawValue)

        var buttons: [NSButton] = []
        for size in Self.sizes {
            let title: String
            switch size {
            case 32: title = "Small (32)"
            case 64: title = "Large (64)"
            default: title = "Standard (48)"
            }
            let button = NSButton(radioButtonWithTitle: title, target: nil, action: nil)
            button.tag = size
            buttons.append(button)
        }
        sizeButtons = buttons

        viewModeStack = makeVerticalStack([iconViewButton, detailsViewButton])
        var stacked: [NSView] = [
            makeLabel("Default view", bold: true),
            viewModeStack,
            makeLabel("Icon size", bold: true), makeVerticalStack(buttons),
        ]
        // Tags group their members by class (`30`); Search Folders group their
        // *results* by class the same way (`37 §10`), so one checkbox serves both.
        if let grouped = Self.groupByTypeDefault(for: object) {
            let checkbox = NSButton(
                checkboxWithTitle: "Group by type", target: nil, action: nil)
            checkbox.state = grouped ? .on : .off
            groupByTypeButton = checkbox
            snapshotGroupByType = grouped
            stacked.append(makeLabel("Contents", bold: true))
            stacked.append(makeVerticalStack([checkbox]))
        }
        view = makePageView(stacking: stacked, spacing: 8)

        super.init()

        groupByTypeButton?.target = self
        groupByTypeButton?.action = #selector(groupByTypeChanged(_:))

        iconViewButton.target = self
        iconViewButton.action = #selector(viewModeChanged(_:))
        detailsViewButton.target = self
        detailsViewButton.action = #selector(viewModeChanged(_:))
        for button in buttons {
            button.target = self
            button.action = #selector(sizeChanged(_:))
        }
        reflect()
        Task { await loadPaneButtons() }
    }

    func pageDidLoad() {
        let settings = workspace.folderSettings(for: object)
        snapshotViewMode = settings.viewMode
        snapshotIconSize = settings.iconSize
        snapshotGroupByType = Self.groupByTypeDefault(for: object) ?? true
    }

    func undoToSnapshot() {
        apply(viewMode: snapshotViewMode, iconSize: snapshotIconSize)
        applyGroupByType(snapshotGroupByType)
    }

    func restoreDefaults() {
        // Clearing (rather than forcing "icon") lets the class default apply,
        // per the resolution order (`15-details-view.md §9`).
        apply(viewMode: nil, iconSize: 48)
        // A tag groups by default, a Search Folder does not (`37 §3.2`), so
        // "restore defaults" must not force one onto the other.
        applyGroupByType(object is WPSavedSearch ? false : true)
    }

    @objc private func groupByTypeChanged(_ sender: NSButton) {
        applyGroupByType(sender.state == .on)
    }

    /// Whether this object groups its contents by class, and its current
    /// setting — nil for an object that has no such notion, which is what hides
    /// the checkbox entirely.
    private static func groupByTypeDefault(for object: WPObject) -> Bool? {
        if let tag = object as? WPTag { return tag.payload.groupByType }
        if let search = object as? WPSavedSearch { return search.payload.groupByType }
        return nil
    }

    private func applyGroupByType(_ enabled: Bool) {
        guard groupByTypeButton != nil else { return }
        groupByTypeButton?.state = enabled ? .on : .off
        Task {
            do {
                if let tag = object as? WPTag {
                    try await workspace.setTagGrouping(enabled, on: tag)
                } else if let search = object as? WPSavedSearch {
                    try await workspace.setSearchGrouping(enabled, on: search)
                }
            }
            catch { presentSettingsError(error, workspace: workspace) }
        }
    }

    @objc private func viewModeChanged(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let mode = ContainerViewMode(rawValue: raw)
        else { return }
        apply(viewMode: mode.rawValue, iconSize: workspace.folderSettings(for: object).iconSize)
    }

    private func loadPaneButtons() async {
        guard let container = object as? (WPObject & WPContainer) else { return }
        for pane in await workspace.containerPanes(for: container) {
            let mode = ContainerViewMode.pane(pane.descriptor.id)
            let button = NSButton(
                radioButtonWithTitle: pane.descriptor.title, target: self,
                action: #selector(viewModeChanged(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(mode.rawValue)
            paneViewButtons[mode.rawValue] = button
            viewModeStack.addArrangedSubview(button)
        }
        reflect()
    }

    @objc private func sizeChanged(_ sender: NSButton) {
        apply(
            viewMode: workspace.folderSettings(for: object).viewMode, iconSize: sender.tag)
    }

    private func apply(viewMode: String?, iconSize: Int) {
        Task {
            do {
                try await workspace.updateFolderSettings(for: object) { settings in
                    settings.viewMode = viewMode
                    settings.iconSize = iconSize
                }
            } catch {
                presentSettingsError(error, workspace: workspace)
            }
            reflect()
        }
    }

    private func reflect() {
        let settings = workspace.folderSettings(for: object)
        let mode = settings.viewMode.flatMap(ContainerViewMode.init(rawValue:)) ?? .icon
        iconViewButton.state = mode == .icon ? .on : .off
        detailsViewButton.state = mode == .details ? .on : .off
        for (raw, button) in paneViewButtons {
            button.state = mode.rawValue == raw ? .on : .off
        }
        for button in sizeButtons {
            button.state = button.tag == settings.iconSize ? .on : .off
        }
    }
}

// MARK: - Details View settings sub-page

/// View ▸ page 2 ("Page 2 of 2"), matching the Warp 4 layout
/// (`15-details-view.md §8`). Only **Details to display** is functional this
/// cut: it lists this container's universal + provider columns and toggling
/// a checkbox adds/removes that column from the matching pane, writing the
/// same `FolderEA.details` the header hide/add menu writes — so the two never
/// drift. **Object type** and **Details Text Display** are visible
/// placeholders (owner decision, `15 §8`).
@MainActor
final class DetailsViewPageController: NSObject, NotebookPageController {
    let view: NSView
    private let object: WPObject
    private unowned let workspace: WorkspaceController
    private let checklistStack: NSStackView
    private var providerColumns: [DetailsColumnDescriptor] = []
    private var currentLeftColumns: [DetailsListColumn] = []
    private var currentRightColumns: [DetailsListColumn] = []
    private struct ChecklistEntry { let column: DetailsListColumn; let isUniversal: Bool; let button: NSButton }
    private var entries: [ChecklistEntry] = []
    private var snapshotDetails: DetailsViewEA?

    init(object: WPObject, workspace: WorkspaceController) {
        self.object = object
        self.workspace = workspace

        let objectTypeList = makeLabel(object.className)

        checklistStack = makeVerticalStack([], spacing: 4)

        let leftColumn = makeVerticalStack([
            makeLabel("Object type", bold: true), objectTypeList,
            makeLabel("Details to display", bold: true), checklistStack,
        ])

        let fontButton = NSButton(title: "Font…", target: nil, action: nil)
        fontButton.bezelStyle = .rounded
        fontButton.isEnabled = false
        let transparentCheckbox = NSButton(
            checkboxWithTitle: "Transparent background", target: nil, action: nil)
        transparentCheckbox.isEnabled = false
        let backgroundRow = NSStackView(views: [makeLabel("Bkgnd:"), NSColorWell()])
        let textRow = NSStackView(views: [makeLabel("Text:"), NSColorWell()])
        let shadowRow = NSStackView(views: [makeLabel("Shadow:"), NSColorWell()])
        for row in [backgroundRow, textRow, shadowRow] {
            row.orientation = .horizontal
            row.spacing = 6
            (row.arrangedSubviews.last as? NSColorWell)?.isEnabled = false
        }
        let rightColumn = makeVerticalStack([
            makeLabel("Details Text Display", bold: true),
            fontButton, transparentCheckbox, backgroundRow, textRow, shadowRow,
        ])

        let columnsRow = NSStackView(views: [leftColumn, rightColumn])
        columnsRow.orientation = .horizontal
        columnsRow.alignment = .top
        columnsRow.spacing = 24

        view = makePageView(stacking: [columnsRow])

        super.init()
        Task { await reloadColumns() }
    }

    func pageDidLoad() {
        snapshotDetails = workspace.folderSettings(for: object).details
    }

    func undoToSnapshot() {
        applyDetails(snapshotDetails)
    }

    func restoreDefaults() {
        applyDetails(nil)
    }

    private func applyDetails(_ details: DetailsViewEA?) {
        Task {
            do {
                try await workspace.updateFolderSettings(for: object) { $0.details = details }
            } catch {
                presentSettingsError(error, workspace: workspace)
            }
            await reloadColumns()
        }
    }

    private func reloadColumns() async {
        guard let container = object as? (WPObject & WPContainer) else { return }
        let children = (try? await workspace.contents(of: container)) ?? []
        providerColumns = await workspace.detailsColumns(for: container, children: children)
        rebuildChecklist()
    }

    private func rebuildChecklist() {
        let details = workspace.folderSettings(for: object).details
        currentLeftColumns = DetailsListColumns.resolveLeftColumns(
            persisted: details?.left,
            inLiveResultContainer: object is any WPLiveResultContainer)
        currentRightColumns = DetailsListColumns.resolveRightColumns(
            persisted: details?.right, descriptors: providerColumns)
        let visibleLeftIDs = Set(currentLeftColumns.map(\.id))
        let visibleRightIDs = Set(currentRightColumns.map(\.id))

        for view in checklistStack.arrangedSubviews { view.removeFromSuperview() }
        entries.removeAll()

        for universal in DetailsUniversalColumn.allCases {
            let column = DetailsListColumn.universal(universal)
            let button = NSButton(
                checkboxWithTitle: column.title, target: self,
                action: #selector(checklistToggled(_:)))
            button.state = visibleLeftIDs.contains(column.id) ? .on : .off
            entries.append(ChecklistEntry(column: column, isUniversal: true, button: button))
            checklistStack.addArrangedSubview(button)
        }
        for descriptor in providerColumns {
            let column = DetailsListColumn.provider(descriptor)
            let button = NSButton(
                checkboxWithTitle: column.title, target: self,
                action: #selector(checklistToggled(_:)))
            button.state = visibleRightIDs.contains(column.id) ? .on : .off
            entries.append(ChecklistEntry(column: column, isUniversal: false, button: button))
            checklistStack.addArrangedSubview(button)
        }
    }

    @objc private func checklistToggled(_ sender: NSButton) {
        guard let entry = entries.first(where: { $0.button === sender }) else { return }
        let makesVisible = sender.state == .on
        Task {
            do {
                try await workspace.updateFolderSettings(for: object) { settings in
                    var details = settings.details ?? DetailsViewEA()
                    if entry.isUniversal {
                        var left = details.left ?? self.currentLeftColumns.map {
                            DetailsViewEA.Column(id: $0.id, width: Double($0.width))
                        }
                        Self.apply(makesVisible, of: entry.column, to: &left)
                        details.left = left
                    } else {
                        var right = details.right ?? self.currentRightColumns.map {
                            DetailsViewEA.Column(id: $0.id, width: Double($0.width))
                        }
                        Self.apply(makesVisible, of: entry.column, to: &right)
                        details.right = right
                    }
                    if !makesVisible, let criteria = details.resolvedSortCriteria {
                        let remaining = criteria.filter { $0.columnID != entry.column.id }
                        if remaining != criteria { details.setSortCriteria(remaining) }
                    }
                    // The checklist is the second explicit Tags-column gesture,
                    // beside the header menu, and carries the same meaning for
                    // suggestion auto-reveal (`32 §6`).
                    if entry.column.id == DetailsUniversalColumn.tags.id {
                        details.suppressTagsAutoReveal = makesVisible ? nil : true
                    }
                    settings.details = details
                }
            } catch {
                presentSettingsError(error, workspace: workspace)
            }
            await reloadColumns()
        }
    }

    private static func apply(
        _ makesVisible: Bool, of column: DetailsListColumn, to entries: inout [DetailsViewEA.Column]
    ) {
        if makesVisible {
            guard !entries.contains(where: { $0.id == column.id }) else { return }
            entries.append(DetailsViewEA.Column(id: column.id, width: Double(column.width)))
        } else {
            entries.removeAll { $0.id == column.id }
        }
    }
}

// MARK: - Sort page

/// OS/2's Sort page, with OS/2's attribute list: the sortable attributes **are
/// the container's details columns** (`53 §8`), so an IMAP mailbox offers
/// From/Date/Subject and a Slurm partition offers its job columns, with no
/// per-provider code and no shell-side list to go stale.
///
/// The radios are therefore built asynchronously, the `DetailsViewPageController`
/// precedent below: the same two calls (`contents(of:)` +
/// `detailsColumns(for:children:)`) produce the column universe, and the page
/// rebuilds when they land.
@MainActor
final class SortPageController: NSObject, NotebookPageController {
    let view: NSView
    private let object: WPObject
    private unowned let workspace: WorkspaceController
    private let keyStack: NSStackView
    private var options: [ObjectSortRules.SortOption] = []
    private var keyButtons: [NSButton] = []
    private let ascendingButton: NSButton
    private let descendingButton: NSButton
    private var providerColumns: [DetailsColumnDescriptor] = []
    private var snapshotKey: String?
    private var snapshotAscending = true

    init(object: WPObject, workspace: WorkspaceController) {
        self.object = object
        self.workspace = workspace

        keyStack = makeVerticalStack([], spacing: 4)
        ascendingButton = NSButton(
            radioButtonWithTitle: "Ascending", target: nil, action: nil)
        descendingButton = NSButton(
            radioButtonWithTitle: "Descending", target: nil, action: nil)

        view = makePageView(
            stacking: [
                makeLabel("Arrange icons by", bold: true), keyStack,
                makeLabel("Direction", bold: true),
                makeVerticalStack([ascendingButton, descendingButton]),
            ],
            spacing: 8)

        super.init()

        ascendingButton.target = self
        ascendingButton.action = #selector(directionChanged(_:))
        descendingButton.target = self
        descendingButton.action = #selector(directionChanged(_:))
        // The universal attributes are drawn immediately so the page is never
        // momentarily blank; the class's own columns join them when they land.
        rebuildOptions()
        Task { await reloadColumns() }
    }

    func pageDidLoad() {
        let settings = workspace.folderSettings(for: object)
        snapshotKey = settings.sortKey
        snapshotAscending = settings.sortAscending
    }

    func undoToSnapshot() {
        apply(key: snapshotKey, ascending: snapshotAscending)
    }

    /// **Nil, not "manual"** — Default means "whatever this class says", the
    /// same meaning the View page's Default has for `viewMode`. On an IMAP
    /// mailbox it restores Date-descending, not an unsorted listing.
    func restoreDefaults() {
        apply(key: nil, ascending: true)
    }

    private func reloadColumns() async {
        guard let container = object as? (WPObject & WPContainer) else { return }
        let children = (try? await workspace.contents(of: container)) ?? []
        providerColumns = await workspace.detailsColumns(for: container, children: children)
        rebuildOptions()
    }

    private func rebuildOptions() {
        options = ObjectSortRules.options(columns: providerColumns)
        for view in keyStack.arrangedSubviews { view.removeFromSuperview() }
        keyButtons = options.enumerated().map { index, option in
            let button = NSButton(
                radioButtonWithTitle: option.title, target: self,
                action: #selector(keyChanged(_:)))
            button.tag = index
            keyStack.addArrangedSubview(button)
            return button
        }
        reflect()
    }

    @objc private func keyChanged(_ sender: NSButton) {
        guard options.indices.contains(sender.tag) else { return }
        let option = options[sender.tag]
        // A newly chosen attribute adopts the direction its column declares, so
        // picking Date gives newest-first rather than 1970-first. Re-picking the
        // attribute already in effect leaves the direction alone.
        let current = resolvedSelection()
        let ascending = option.key == current.key
            ? workspace.folderSettings(for: object).sortAscending
            : option.initialAscending
        apply(key: option.key, ascending: ascending)
    }

    @objc private func directionChanged(_ sender: NSButton) {
        apply(key: resolvedSelection().key, ascending: sender === ascendingButton)
    }

    private func apply(key: String?, ascending: Bool) {
        Task {
            do {
                try await workspace.updateFolderSettings(for: object) { settings in
                    settings.sortKey = key
                    settings.sortAscending = ascending
                }
            } catch {
                presentSettingsError(error, workspace: workspace)
            }
            reflect()
        }
    }

    /// What the container is *actually* sorted by right now, persisted or not —
    /// so a page nobody has touched shows the class's own answer selected
    /// instead of a misleading Manual.
    private func resolvedSelection() -> (key: String, hasDirection: Bool, ascending: Bool) {
        let settings = workspace.folderSettings(for: object)
        let resolved = ObjectSortRules.resolve(
            sortKey: settings.sortKey, ascending: settings.sortAscending,
            columns: providerColumns,
            isLiveResultContainer: object is any WPLiveResultContainer)
        switch resolved {
        case .manual:
            return (ObjectSortRules.manualKey, false, true)
        case .key(let key):
            return (
                ObjectSortRules.persistedKey(for: key.attribute), true, key.ascending)
        }
    }

    private func reflect() {
        let selection = resolvedSelection()
        for (index, button) in keyButtons.enumerated() {
            button.state = options[index].key == selection.key ? .on : .off
        }
        ascendingButton.state = selection.ascending ? .on : .off
        descendingButton.state = selection.ascending ? .off : .on
        ascendingButton.isEnabled = selection.hasDirection
        descendingButton.isEnabled = selection.hasDirection
    }
}

// MARK: - Window page

@MainActor
final class WindowPageController: NSObject, NotebookPageController {
    let view: NSView
    private let object: WPObject
    private unowned let workspace: WorkspaceController
    private var snapshotFrame: EARect?

    init(object: WPObject, workspace: WorkspaceController) {
        self.object = object
        self.workspace = workspace

        let explanation = makeLabel(
            "The window's size and position are saved automatically\nwhen you move or resize it.")
        let forgetButton = NSButton(
            title: "Forget Saved Size and Position", target: nil,
            action: #selector(forgetPressed(_:)))
        forgetButton.bezelStyle = .rounded
        let note = makeLabel(
            "The window opens at the default size and position next time.", size: 11)
        note.textColor = .darkGray
        view = makePageView(stacking: [explanation, forgetButton, note], spacing: 12)

        super.init()
        forgetButton.target = self
    }

    func pageDidLoad() {
        snapshotFrame = workspace.folderSettings(for: object).windowFrame
    }

    func undoToSnapshot() {
        apply(frame: snapshotFrame)
    }

    func restoreDefaults() {
        apply(frame: nil)
    }

    @objc private func forgetPressed(_ sender: Any?) {
        apply(frame: nil)
    }

    private func apply(frame: EARect?) {
        Task {
            do {
                try await workspace.updateFolderSettings(for: object) { settings in
                    settings.windowFrame = frame
                }
            } catch {
                presentSettingsError(error, workspace: workspace)
            }
        }
    }
}
