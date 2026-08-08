import AppKit
import Foundation
import WPSKit

/// A small find-as-you-type tag checklist. It deliberately has no creation
/// control: New Tag templates are the sole creation gesture.
@MainActor
final class TagsNotebookPage: NSObject, NotebookPageController, NSSearchFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate
{
    let view: NSView
    private let object: WPObject
    private unowned let workspace: WorkspaceController
    private let search = NSSearchField()
    private let table = NSTableView()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private var allTags: [WPTag] = []
    private var displayed: [WPTag] = []
    private var memberships = Set<ObjectURI>()
    /// Tags whose rules currently fire for this object (`32 §8`). They sort
    /// above the recently-used ordering and wear the `+` prefix; checking one
    /// applies it exactly like any other row, after which it re-sorts as a
    /// normal checked tag. There is no dismissal gesture here — that stays on
    /// the pill in the Tags column.
    private var suggestedRecordIDs = Set<String>()

    init(object: WPObject, workspace: WorkspaceController) {
        self.object = object
        self.workspace = workspace
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tag"))
        column.title = "Tag"
        column.width = 320
        table.addTableColumn(column)
        table.headerView = nil
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        hint.textColor = .secondaryLabelColor
        hint.maximumNumberOfLines = 2
        let stack = NSStackView(views: [search, scroll, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view = NSView()
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            search.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 220),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        super.init()
        search.delegate = self
        search.placeholderString = "Find tags"
        table.dataSource = self
        table.delegate = self
    }

    func pageDidLoad() { Task { await reload() } }
    func undoToSnapshot() { Task { await reload() } }
    func restoreDefaults() { search.stringValue = ""; applyFilter() }

    func controlTextDidChange(_ notification: Notification) { applyFilter() }

    func numberOfRows(in tableView: NSTableView) -> Int { displayed.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard row < displayed.count else { return nil }
        let tag = displayed[row]
        let isSuggested = suggestedRecordIDs.contains(tag.recordID)
        let item = NSButton(
            checkboxWithTitle: isSuggested ? "+ \(tag.title)" : tag.title,
            target: self, action: #selector(toggle(_:)))
        item.state = memberships.contains(tag.uri) ? .on : .off
        item.tag = row
        return item
    }

    @objc private func toggle(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < displayed.count else { return }
        let tag = displayed[sender.tag]
        Task {
            do {
                if sender.state == .on {
                    _ = try await workspace.applyTag(tag, to: object)
                } else {
                    try await workspace.removeTag(tag, from: object)
                }
                memberships = try await workspace.tags.tags(containing: object)
                // Newly applied tags move only in the unfiltered list. Keeping
                // a filtered list stable avoids a click changing the row below
                // the pointer.
                if search.stringValue.isEmpty {
                    allTags = workspace.tags.ordered(try await workspace.tags.allTags())
                    // An applied tag is no longer suggested, so it re-sorts as
                    // an ordinary checked row (`32 §8`).
                    let data = try await workspace.tags.tagColumnData(forDisplayIn: [object])
                    suggestedRecordIDs = Set(
                        (data.suggestions[object.uri] ?? []).map(\.tagRecordID))
                }
                applyFilter()
            } catch {
                workspace.presentError("Could not update tags", error)
                sender.state = memberships.contains(tag.uri) ? .on : .off
            }
        }
    }

    private func reload() async {
        do {
            allTags = workspace.tags.ordered(try await workspace.tags.allTags())
            memberships = try await workspace.tags.tags(containing: object)
            // The same evaluator the Tags column uses, over a one-object
            // listing (`32 §8`).
            let data = try await workspace.tags.tagColumnData(forDisplayIn: [object])
            let suggestions = data.suggestions[object.uri]
                ?? data.suggestions[(object as? WPShadow)?.target?.uri ?? object.uri]
                ?? []
            suggestedRecordIDs = Set(suggestions.map(\.tagRecordID))
            applyFilter()
        } catch {
            hint.stringValue = error.localizedDescription
        }
    }

    private func applyFilter() {
        let query = ProviderTagNormalization.normalize(search.stringValue)
        let matching = query.isEmpty ? allTags : allTags.filter {
            ProviderTagNormalization.normalize($0.title).contains(query)
        }
        // Suggested tags float to the top; within each half `allTags` keeps
        // the recently-used ordering it arrived in.
        displayed = matching.filter { suggestedRecordIDs.contains($0.recordID) }
            + matching.filter { !suggestedRecordIDs.contains($0.recordID) }
        table.reloadData()
        if displayed.isEmpty {
            hint.stringValue = allTags.isEmpty || !query.isEmpty
                ? "No matching tag. Tags are created in the Tags folder." : ""
        } else {
            hint.stringValue = ""
        }
    }
}
