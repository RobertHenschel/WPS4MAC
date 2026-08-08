import AppKit
import WPSKit

struct SearchContainerSelection {
    let uri: ObjectURI
    /// The chosen container's own title ("INBOX"). The Sources page adds the
    /// owning scope when it draws the row (`37 §16.6`), so this deliberately is
    /// not the picker's full breadcrumb.
    let title: String
    /// The full breadcrumb, for the tooltip and for logging.
    let displayPath: String
}

/// A small provider-generic drill-down sheet for choosing search roots
/// (`37 §5.1`), ported from V1.
///
/// It traverses only the containers a provider returns from its **ordinary**
/// `rootObjects` / `children(of:)` contract, so IMAP mailboxes need no
/// search-specific picker — and neither will a Slurm cluster's partitions or an
/// RT account's queues when those providers adopt search.
@MainActor
final class SearchContainerBrowser: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private unowned let workspace: WorkspaceController
    private let providerDisplayName: String
    private let rootContainers: [WPObject & WPContainer]

    private let tableView = NSTableView()
    private let breadcrumbLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let backButton = NSButton(title: "Back", target: nil, action: nil)
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private var nodes: [WPObject & WPContainer]
    private var path: [WPObject & WPContainer] = []
    private var history: [[WPObject & WPContainer]] = []
    private var loadGeneration = 0
    private var alert: NSAlert?

    static func present(
        workspace: WorkspaceController,
        providerID: String,
        providerDisplayName: String,
        in window: NSWindow
    ) async -> SearchContainerSelection? {
        let roots = await workspace.searchRootContainers(providerID: providerID)
        let browser = SearchContainerBrowser(
            workspace: workspace, providerDisplayName: providerDisplayName, roots: roots)
        return await browser.runSheet(in: window)
    }

    private init(
        workspace: WorkspaceController,
        providerDisplayName: String,
        roots: [WPObject & WPContainer]
    ) {
        self.workspace = workspace
        self.providerDisplayName = providerDisplayName
        self.rootContainers = roots
        self.nodes = roots
        super.init()

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        column.width = 410
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 22
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openSelected(_:))

        backButton.target = self
        backButton.action = #selector(goBack(_:))
        openButton.target = self
        openButton.action = #selector(openSelected(_:))

        breadcrumbLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        breadcrumbLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.font = .systemFont(ofSize: 10)
        statusLabel.textColor = .secondaryLabelColor
        updatePresentation()
    }

    private func runSheet(in window: NSWindow) async -> SearchContainerSelection? {
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        breadcrumbLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        let buttonRow = NSStackView(views: [backButton, openButton, statusLabel])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        // `NSAlert` sizes an accessory view from its **frame**, not from its
        // constraints, so this must be created with an explicit one (the V1
        // browser does the same). An `NSView()` with only a width constraint
        // collapses the whole picker to a sliver between the buttons.
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 290))
        accessory.addSubview(breadcrumbLabel)
        accessory.addSubview(scrollView)
        accessory.addSubview(buttonRow)
        NSLayoutConstraint.activate([
            breadcrumbLabel.topAnchor.constraint(equalTo: accessory.topAnchor),
            breadcrumbLabel.leadingAnchor.constraint(equalTo: accessory.leadingAnchor),
            breadcrumbLabel.trailingAnchor.constraint(equalTo: accessory.trailingAnchor),
            scrollView.topAnchor.constraint(
                equalTo: breadcrumbLabel.bottomAnchor, constant: 7),
            scrollView.leadingAnchor.constraint(equalTo: accessory.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: accessory.trailingAnchor),
            scrollView.heightAnchor.constraint(equalToConstant: 235),
            buttonRow.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 7),
            buttonRow.leadingAnchor.constraint(equalTo: accessory.leadingAnchor),
            buttonRow.trailingAnchor.constraint(
                lessThanOrEqualTo: accessory.trailingAnchor),
            buttonRow.bottomAnchor.constraint(
                lessThanOrEqualTo: accessory.bottomAnchor),
        ])

        let alert = NSAlert()
        alert.messageText = "Choose a folder in \(providerDisplayName)"
        alert.informativeText =
            "Double-click a folder (or select it and click Open) to see what is "
            + "inside it. Choose takes the selected folder — or the one you have "
            + "opened — and the search then covers it and everything below it."
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Choose")
        alert.addButton(withTitle: "Cancel")
        self.alert = alert

        let response = await alert.beginSheetModal(for: window)
        self.alert = nil
        guard response == .alertFirstButtonReturn else { return nil }
        let row = tableView.selectedRow
        // With nothing selected, the folder currently *open* is the choice — the
        // natural reading of having drilled into it.
        let chosen: (WPObject & WPContainer)?
        if nodes.indices.contains(row) { chosen = nodes[row] }
        else { chosen = path.last }
        guard let chosen else { return nil }
        return SearchContainerSelection(
            uri: chosen.uri, title: chosen.title,
            displayPath: displayPath(for: chosen))
    }

    private func displayPath(for container: WPObject & WPContainer) -> String {
        var names = path.map(\.title)
        if names.last != container.title { names.append(container.title) }
        return names.joined(separator: " ▸ ")
    }

    @objc private func openSelected(_ sender: Any?) {
        let row = tableView.selectedRow
        guard nodes.indices.contains(row) else { return }
        let container = nodes[row]
        loadGeneration += 1
        let generation = loadGeneration
        statusLabel.stringValue = "Loading…"
        Task { [weak self] in
            guard let self else { return }
            let children = await workspace.searchChildContainers(of: container)
            guard generation == loadGeneration else { return }
            // A leaf is a legitimate choice, so stepping into an empty container
            // is not an error — it just has nothing further to offer.
            history.append(nodes)
            path.append(container)
            nodes = children
            statusLabel.stringValue = children.isEmpty ? "No folders inside." : ""
            tableView.reloadData()
            updatePresentation()
        }
    }

    @objc private func goBack(_ sender: Any?) {
        guard let previous = history.popLast() else { return }
        _ = path.popLast()
        nodes = previous
        loadGeneration += 1
        statusLabel.stringValue = ""
        tableView.reloadData()
        updatePresentation()
    }

    private func updatePresentation() {
        breadcrumbLabel.stringValue = path.isEmpty
            ? providerDisplayName
            : ([providerDisplayName] + path.map(\.title)).joined(separator: " ▸ ")
        backButton.isEnabled = !history.isEmpty
        openButton.isEnabled = tableView.selectedRow >= 0
    }

    func numberOfRows(in tableView: NSTableView) -> Int { nodes.count }

    func tableView(
        _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
    ) -> NSView? {
        guard nodes.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("search-container")
        let label = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField
            ?? NSTextField(labelWithString: "")
        label.identifier = identifier
        label.stringValue = nodes[row].title
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updatePresentation()
    }
}
