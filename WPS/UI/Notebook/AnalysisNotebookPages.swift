import AppKit
import WPSKit

/// The Analysis notebook: **Source** ("what to read") and **Filter** ("what to
/// keep") (`54 §5`).
///
/// Standard shell pages rather than `ShellObjectProvider` pages, for the ADR-0091
/// reason the Tags, Rules, Search and Calendars pages are: they need the
/// workspace — the INI store to list eligible sources, the LLM registry to name
/// the default model, and the runner to show the last run.

/// Shared mutable payload for one open notebook, so Source and Filter never
/// write over each other. Persistence is read-modify-write on the record
/// (ADR-0077), and every write republishes so an open Analysis window drops its
/// held listing and re-runs.
@MainActor
final class AnalysisNotebookModel {
    let recordID: String
    let analysisURI: ObjectURI
    private(set) var payload: WPAnalysisPayload
    private unowned let workspace: WorkspaceController
    var onChange: (@MainActor () -> Void)?

    init(
        recordID: String, analysisURI: ObjectURI, payload: WPAnalysisPayload,
        workspace: WorkspaceController
    ) {
        self.recordID = recordID
        self.analysisURI = analysisURI
        self.payload = payload
        self.workspace = workspace
    }

    var lastRun: AnalysisLastRun? { workspace.analysisRuns?.lastRun(for: analysisURI) }
    var isRunning: Bool { workspace.analysisRuns?.isRunning(analysisURI) ?? false }

    func apply(_ replacement: WPAnalysisPayload) {
        payload = replacement
        persist()
    }

    func setSource(_ selection: AnalysisSourceCandidate?) {
        var payload = payload
        payload.sourceHandle = selection?.handle
        payload.sourceURI = selection?.uri
        payload.sourceTitle = selection?.title ?? ""
        payload.sourceClassName = selection?.className ?? ""
        apply(payload)
    }

    func setFilterEnabled(_ enabled: Bool) {
        var payload = payload
        payload.filterEnabled = enabled
        apply(payload)
    }

    func setFilterText(_ text: String) {
        guard payload.filterText != text else { return }
        var payload = payload
        payload.filterText = text
        apply(payload)
    }

    /// The filter's model route (`56 §7`). **Routed to the broad hook, unlike
    /// the report's**: a different judge selects different members, so the held
    /// listing and the verdict memo — which are the previous judge's work —
    /// must not answer for it. `WPAnalysisRunKey` reads this field, so the
    /// invalidation is structural; this call only triggers the republish.
    func setFilterModelRoute(_ route: AnalysisModelRoute) {
        guard payload.filterModelRoute != route else { return }
        var payload = payload
        payload.filterModelRoute = route
        apply(payload)
    }

    /// The report task (`55 §4`). **Routed to the narrow hook**, unlike every
    /// other write on this model: editing it must leave the filter's held
    /// listing, verdict memo and retained texts untouched and regenerate only
    /// the report. Sending this through `apply` — and so through
    /// `analysisConfigurationChanged` — is the one-line mistake that would
    /// destroy the plan's entire point.
    func setAnalysisText(_ text: String) {
        guard payload.analysisText != text else { return }
        payload.analysisText = text
        persistReportOnly()
    }

    /// The report's model route (`56 §7`). **The narrow hook**, for exactly the
    /// reason `setAnalysisText` uses it: `WPAnalysisRunKey` never reads this
    /// field, so switching the report between Local and Frontier regenerates the
    /// report over the objects the filter already kept and performs no filter
    /// work at all. Sending it through `apply` would compile, look right, and
    /// silently re-run an hour-long filter on a report-only change.
    func setAnalysisModelRoute(_ route: AnalysisModelRoute) {
        guard payload.analysisModelRoute != route else { return }
        payload.analysisModelRoute = route
        persistReportOnly()
    }

    private func persistReportOnly() {
        let updated = payload
        onChange?()
        Task { [weak self] in
            guard let self else { return }
            await workspace.updateAnalysisPayload(recordID: recordID) { $0 = updated }
            workspace.analysisReportChanged(
                analysisURI, producesReport: updated.producesReport)
        }
    }

    var lastReport: AnalysisLastReport? {
        workspace.analysisRuns?.lastReport(for: analysisURI)
    }

    var isGeneratingReport: Bool {
        workspace.analysisRuns?.isGeneratingReport(analysisURI) ?? false
    }

    /// Every eligible source in the workspace: every Tag, every Search Folder.
    ///
    /// A **flat list**, not the `SearchContainerBrowser` drill-down the plan
    /// proposed: that browser walks a *provider's* `rootObjects()`/`children(of:)`
    /// tree, and neither a Tag nor a Search Folder is reachable that way — both
    /// are shell abstracts located wherever the owner dropped them (`54 §15`,
    /// ADR-0177).
    func eligibleSources() async -> [AnalysisSourceCandidate] {
        await workspace.analysisSourceCandidates()
    }

    private func persist() {
        let payload = payload
        onChange?()
        Task { [weak self] in
            guard let self else { return }
            await workspace.updateAnalysisPayload(recordID: recordID) { $0 = payload }
            workspace.analysisConfigurationChanged(analysisURI)
        }
    }
}

/// The Local / Frontier radio pair both stages carry (`56 §7`, `§7.5`).
///
/// One control class rather than two hand-built pairs, because the Filter page
/// and the Analysis page must offer *identically* worded choices — the whole
/// point is that the owner reads one idea in two places.
@MainActor
final class AnalysisModelRouteControl: NSObject {
    let view: NSStackView
    private let localButton: NSButton
    private let frontierButton: NSButton
    var onChange: ((AnalysisModelRoute) -> Void)?

    override init() {
        localButton = NSButton(
            radioButtonWithTitle: AnalysisModelRoute.local.displayName,
            target: nil, action: nil)
        frontierButton = NSButton(
            radioButtonWithTitle: AnalysisModelRoute.frontier.displayName,
            target: nil, action: nil)
        view = NSStackView(views: [localButton, frontierButton])
        view.orientation = .horizontal
        view.spacing = 16
        super.init()
        // Same action, same superview: AppKit makes the pair mutually exclusive,
        // which is exactly the "exactly one is checked" rule the owner asked for.
        for button in [localButton, frontierButton] {
            button.target = self
            button.action = #selector(routeClicked)
        }
    }

    var route: AnalysisModelRoute {
        get { frontierButton.state == .on ? .frontier : .local }
        set {
            localButton.state = newValue == .local ? .on : .off
            frontierButton.state = newValue == .frontier ? .on : .off
        }
    }

    @objc private func routeClicked() { onChange?(route) }
}

/// One candidate source, resolved enough to store without resolving again.
struct AnalysisSourceCandidate: Sendable, Hashable {
    let uri: ObjectURI
    let handle: WPHandle?
    let title: String
    let className: String

    var kind: AnalysisSourceKind? { AnalysisSourceKind.kind(ofClassName: className) }
}

// MARK: - Source

@MainActor
final class AnalysisSourceNotebookPage: NSObject, NotebookPageController {
    let view: NSView

    private let model: AnalysisNotebookModel
    private unowned let workspace: WorkspaceController
    private let stack = NSStackView()
    private let dropWell: AnalysisSourceDropWell
    private var undoSnapshot: WPAnalysisPayload

    init(model: AnalysisNotebookModel, workspace: WorkspaceController) {
        self.model = model
        self.workspace = workspace
        self.undoSnapshot = model.payload
        dropWell = AnalysisSourceDropWell()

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
        dropWell.onDrop = { [weak self] uri in self?.acceptDroppedURI(uri) }
        model.onChange = { [weak self] in self?.rebuild() }
        rebuild()
    }

    func pageDidLoad() { undoSnapshot = model.payload }
    func undoToSnapshot() { model.apply(undoSnapshot) }

    /// Restoring defaults clears the source — the state a torn-off Analysis has
    /// (`54 §4.3`). The filter task is the Filter page's to reset.
    func restoreDefaults() { model.setSource(nil) }

    private func rebuild() {
        for subview in stack.arrangedSubviews {
            stack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        stack.addArrangedSubview(label("Source", bold: true))
        let help = label(
            "An analysis reads its members from a Search Folder or a Tag.", size: 11)
        help.textColor = .secondaryLabelColor
        stack.addArrangedSubview(help)

        // Rendered from the payload alone — never resolved — so this page opens
        // instantly even when the source's provider is unreachable (`54 §5.1`).
        let payload = model.payload
        if payload.hasSource {
            let kind = AnalysisSourceKind.kind(ofClassName: payload.sourceClassName)
            let name = payload.sourceTitle.isEmpty
                ? (payload.sourceURI?.rawValue ?? "Unnamed source")
                : payload.sourceTitle
            stack.addArrangedSubview(label(name, bold: true, size: 12))
            let subtitle = label(kind?.displayName ?? "Unknown kind", size: 11)
            subtitle.textColor = .secondaryLabelColor
            stack.addArrangedSubview(subtitle)
        } else {
            let none = label("None", size: 12)
            none.textColor = .systemOrange
            stack.addArrangedSubview(none)
        }

        let browse = NSButton(
            title: "Choose Source…", target: self, action: #selector(browseClicked))
        let clear = NSButton(title: "Clear", target: self, action: #selector(clearClicked))
        clear.isEnabled = payload.hasSource
        let row = NSStackView(views: [browse, clear])
        row.orientation = .horizontal
        row.spacing = 8
        stack.addArrangedSubview(row)

        dropWell.title = "Drop a Search Folder or Tag here"
        stack.addArrangedSubview(dropWell)
    }

    @objc private func clearClicked() { model.setSource(nil) }

    @objc private func browseClicked() {
        guard let window = view.window else { return }
        Task { [weak self] in
            guard let self else { return }
            let candidates = await model.eligibleSources()
            guard let chosen = await AnalysisSourcePicker.present(
                candidates: candidates, in: window)
            else { return }
            self.model.setSource(chosen)
        }
    }

    /// A dropped object may itself be a shadow of a Tag or a Search Folder, which
    /// is how most tags reach a desktop; it is resolved to its target before the
    /// eligibility check so the obvious gesture works.
    private func acceptDroppedURI(_ uri: ObjectURI) {
        Task { [weak self] in
            guard let self,
                  let object = try? await workspace.resolve(uri),
                  let target = try? await workspace.resolvedShadowTarget(for: object),
                  AnalysisSourceKind.kind(ofClassName: target.className) != nil
            else { return }
            self.model.setSource(
                AnalysisSourceCandidate(
                    uri: target.uri,
                    handle: await self.workspace.durableHandle(for: target),
                    title: target.title, className: target.className))
        }
    }

    private func label(_ text: String, bold: Bool = false, size: CGFloat = 12) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = bold
            ? NSFont.systemFont(ofSize: size, weight: .bold)
            : NSFont.systemFont(ofSize: size)
        return field
    }
}

/// The Source page's drop target. A plain dashed box that accepts one WPS object
/// drag; everything about eligibility is decided after the drop, because the
/// pasteboard carries only a URI.
@MainActor
final class AnalysisSourceDropWell: NSView {
    var onDrop: ((ObjectURI) -> Void)?
    var title: String = "" {
        didSet { label.stringValue = title; needsDisplay = true }
    }

    private let label = NSTextField(labelWithString: "")
    private var isTargeted = false { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            heightAnchor.constraint(equalToConstant: 44),
        ])
        registerForDraggedTypes([WPSPasteboardType.objectURI])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        // `dirtyRect.intersection(bounds)`, never the raw dirty rect: AppKit can
        // hand a subview a rect wider than its own bounds (the WarpCenter border
        // lesson, `LEARNINGS.md`).
        let area = dirtyRect.intersection(bounds)
        guard !area.isEmpty else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
        path.lineWidth = 1
        path.setLineDash([4, 3], count: 2, phase: 0)
        (isTargeted ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.stroke()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        isTargeted = uri(from: sender) != nil
        return isTargeted ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { isTargeted = false }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isTargeted = false
        guard let uri = uri(from: sender) else { return false }
        onDrop?(uri)
        return true
    }

    private func uri(from sender: any NSDraggingInfo) -> ObjectURI? {
        guard let raw = sender.draggingPasteboard.string(
            forType: WPSPasteboardType.objectURI), !raw.isEmpty
        else { return nil }
        return ObjectURI(raw)
    }
}

/// The flat "choose a Search Folder or a Tag" sheet (`54 §15`, ADR-0177).
@MainActor
final class AnalysisSourcePicker: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let candidates: [AnalysisSourceCandidate]
    private let tableView = NSTableView()

    static func present(
        candidates: [AnalysisSourceCandidate], in window: NSWindow
    ) async -> AnalysisSourceCandidate? {
        await AnalysisSourcePicker(candidates: candidates).runSheet(in: window)
    }

    private init(candidates: [AnalysisSourceCandidate]) {
        self.candidates = candidates
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("source"))
        column.width = 410
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 22
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
    }

    private func runSheet(in window: NSWindow) async -> AnalysisSourceCandidate? {
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        // `NSAlert` sizes an accessory view from its **frame**, not its
        // constraints, so it needs an explicit one or the list collapses to a
        // sliver (the `SearchContainerBrowser` lesson).
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 250))
        accessory.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: accessory.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: accessory.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: accessory.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: accessory.bottomAnchor),
        ])

        let alert = NSAlert()
        alert.messageText = "Choose a source"
        alert.informativeText = candidates.isEmpty
            ? "There are no Search Folders or Tags to analyse yet."
            : "An analysis reads its members from a Search Folder or a Tag."
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Choose")
        alert.addButton(withTitle: "Cancel")

        let response = await alert.beginSheetModal(for: window)
        guard response == .alertFirstButtonReturn,
              candidates.indices.contains(tableView.selectedRow)
        else { return nil }
        return candidates[tableView.selectedRow]
    }

    func numberOfRows(in tableView: NSTableView) -> Int { candidates.count }

    func tableView(
        _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
    ) -> NSView? {
        guard candidates.indices.contains(row) else { return nil }
        let candidate = candidates[row]
        let identifier = NSUserInterfaceItemIdentifier("analysis-source")
        let field = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField
            ?? NSTextField(labelWithString: "")
        field.identifier = identifier
        let kind = candidate.kind?.displayName ?? "Object"
        field.stringValue = "\(candidate.title)  —  \(kind)"
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }
}

// MARK: - Filter

@MainActor
final class AnalysisFilterNotebookPage: NSObject, NotebookPageController, NSTextViewDelegate {
    let view: NSView

    private let model: AnalysisNotebookModel
    private unowned let workspace: WorkspaceController
    private let stack = NSStackView()
    private let enabledCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let taskView = NSTextView()
    private let routeControl = AnalysisModelRouteControl()
    private let modelLabel = NSTextField(labelWithString: "")
    private let lastRunLabel = NSTextField(labelWithString: "")
    private var undoSnapshot: WPAnalysisPayload

    /// The page's own explanation, from `54 §5.2` — the owner's requirement that
    /// the include/exclude framing be unmistakable. "the default local model"
    /// became "the model chosen below" with plan 56: the stage's route is now
    /// the owner's to pick, so naming one group here would be wrong.
    static let explanation = """
        The task is sent to the model chosen below once per object, together \
        with that object's content, and must lead to a clear include or exclude \
        decision — phrase it as a rule that can be answered yes or no for a \
        single object. Example: "Include only messages where the customer \
        reports a crash or a hang."

        Only objects that can return their content as text can be filtered \
        (mail messages, tracker issues and tickets, agent chat sessions); \
        anything else is reported as not filterable.
        """

    /// The honest cost sentence (`56 §7.5`). Filtering asks **once per object**,
    /// so an 830-member source is 830 metered requests — the owner opts into
    /// that per analysis, and must be able to read what they are opting into.
    static let frontierFilterCost = """
        The Frontier model is asked once per object, so a large source spends \
        a correspondingly large amount of that account's plan usage.
        """

    init(model: AnalysisNotebookModel, workspace: WorkspaceController) {
        self.model = model
        self.workspace = workspace
        self.undoSnapshot = model.payload

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
        ])
        view = container

        super.init()
        build()
        applyPayload()
        Task { [weak self] in await self?.loadModelName() }
    }

    func pageDidLoad() {
        undoSnapshot = model.payload
        refreshLastRun()
    }

    func undoToSnapshot() {
        model.apply(undoSnapshot)
        applyPayload()
    }

    /// A fresh Analysis filters, with nothing to say yet (`54 §4.3`), on the
    /// local model (`56 §7.1` — Local is the default everywhere).
    func restoreDefaults() {
        var payload = model.payload
        payload.filterEnabled = true
        payload.filterText = ""
        payload.filterModelRoute = .default
        model.apply(payload)
        applyPayload()
    }

    private func build() {
        stack.addArrangedSubview(label("Filter", bold: true))

        // "with the local model" dropped: the radio pair below now names the
        // route, and a checkbox promising *local* while the route says Frontier
        // would be the page contradicting itself (`56 §7.5`).
        enabledCheckbox.title = "Filter objects with a model"
        enabledCheckbox.target = self
        enabledCheckbox.action = #selector(enabledToggled)
        stack.addArrangedSubview(enabledCheckbox)

        let taskLabel = label("Filter task", size: 11)
        taskLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(taskLabel)

        taskView.delegate = self
        taskView.isRichText = false
        taskView.font = .systemFont(ofSize: 12)
        taskView.isAutomaticQuoteSubstitutionEnabled = false
        taskView.textContainerInset = NSSize(width: 4, height: 4)
        let scrollView = NSScrollView()
        scrollView.documentView = taskView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        // A text view inside a scroll view needs its width pinned to the clip
        // view or it lays out at its intrinsic zero width and shows nothing.
        taskView.autoresizingMask = [.width]
        taskView.minSize = NSSize(width: 0, height: 90)
        taskView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        taskView.isVerticallyResizable = true
        taskView.isHorizontallyResizable = false
        taskView.textContainer?.widthTracksTextView = true
        NSLayoutConstraint.activate([
            scrollView.heightAnchor.constraint(equalToConstant: 96),
            scrollView.widthAnchor.constraint(greaterThanOrEqualToConstant: 380),
        ])
        stack.addArrangedSubview(scrollView)

        let explanation = label(Self.explanation, size: 11)
        explanation.textColor = .secondaryLabelColor
        explanation.lineBreakMode = .byWordWrapping
        explanation.preferredMaxLayoutWidth = 380
        explanation.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(explanation)

        let modelHeading = label("Model", size: 11)
        modelHeading.textColor = .secondaryLabelColor
        stack.addArrangedSubview(modelHeading)
        routeControl.onChange = { [weak self] route in
            guard let self else { return }
            model.setFilterModelRoute(route)
            applyPayload()
        }
        stack.addArrangedSubview(routeControl.view)

        modelLabel.font = .systemFont(ofSize: 11)
        modelLabel.textColor = .secondaryLabelColor
        modelLabel.lineBreakMode = .byWordWrapping
        modelLabel.preferredMaxLayoutWidth = 380
        stack.addArrangedSubview(modelLabel)

        lastRunLabel.font = .systemFont(ofSize: 11)
        lastRunLabel.textColor = .secondaryLabelColor
        lastRunLabel.lineBreakMode = .byWordWrapping
        lastRunLabel.preferredMaxLayoutWidth = 380
        stack.addArrangedSubview(lastRunLabel)
    }

    private func applyPayload() {
        let payload = model.payload
        enabledCheckbox.state = payload.filterEnabled ? .on : .off
        if taskView.string != payload.filterText { taskView.string = payload.filterText }
        taskView.isEditable = payload.filterEnabled
        taskView.textColor = payload.filterEnabled ? .labelColor : .disabledControlTextColor
        routeControl.route = payload.filterModelRoute
        refreshLastRun()
        Task { [weak self] in await self?.loadModelName() }
    }

    private func loadModelName() async {
        let route = model.payload.filterModelRoute
        var text = await workspace.analysisModelRowText(for: route)
        if route == .frontier { text += "\n" + Self.frontierFilterCost }
        modelLabel.stringValue = text
    }

    private func refreshLastRun() {
        if model.isRunning {
            lastRunLabel.stringValue = "Last run: filtering now."
            return
        }
        guard let run = model.lastRun else {
            lastRunLabel.stringValue = "Last run: not run yet this session."
            return
        }
        var text: String
        if run.cancelled {
            text = "Last run: cancelled after \(run.counters.processed) of "
                + "\(run.counters.total), \(run.counters.included) included"
        } else {
            text = "Last run: \(run.counters.included) of \(run.counters.total) included"
            if run.counters.failed > 0 { text += ", \(run.counters.failed) failed" }
            if run.counters.notFilterable > 0 {
                text += ", \(run.counters.notFilterable) not filterable"
            }
            if run.counters.chunked > 0 { text += ", \(run.counters.chunked) chunked" }
        }
        text += " · \(run.counters.inferences) "
            + (run.counters.inferences == 1 ? "inference" : "inferences")
        if run.counters.memoHits > 0 { text += " (\(run.counters.memoHits) reused)" }
        text += " · \(AnalysisRunMessages.durationPhrase(run.seconds))"
        if let modelID = run.modelID { text += " · \(modelID)" }
        if let note = run.note { text += " · \(note)" }
        lastRunLabel.stringValue = text
    }

    @objc private func enabledToggled() {
        model.setFilterEnabled(enabledCheckbox.state == .on)
        applyPayload()
    }

    /// Instant-apply on every edit, like every other shell page. Each write
    /// invalidates the held listing, which is exactly right: the question
    /// changed, so the previous answer is not an answer to it.
    func textDidChange(_ notification: Notification) {
        model.setFilterText(taskView.string)
    }

    private func label(_ text: String, bold: Bool = false, size: CGFloat = 12) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = bold
            ? NSFont.systemFont(ofSize: size, weight: .bold)
            : NSFont.systemFont(ofSize: size)
        field.isSelectable = false
        return field
    }
}

// MARK: - Analysis (the report task)

/// The third page (`55 §5.1`): what to do with the objects the filter keeps.
///
/// Structurally the Filter page's twin — a task field, an explanation, a model
/// row and a record row — with one load-bearing difference: every write goes
/// through `setAnalysisText`, which uses the **narrow** invalidation hook.
@MainActor
final class AnalysisReportNotebookPage: NSObject, NotebookPageController, NSTextViewDelegate {
    let view: NSView

    private let model: AnalysisNotebookModel
    private unowned let workspace: WorkspaceController
    private let stack = NSStackView()
    private let taskView = NSTextView()
    private let routeControl = AnalysisModelRouteControl()
    private let modelLabel = NSTextField(labelWithString: "")
    private let lastReportLabel = NSTextField(labelWithString: "")
    private var undoSnapshot: WPAnalysisPayload

    /// From `55 §5.1`, including the length sentence the owner asked for: the
    /// report's length is not framework-limited, so the task is where it has to
    /// be said. "the default local model" became "the model chosen below" with
    /// plan 56 — this stage's route is the owner's to pick.
    static let explanation = """
        The task is sent to the model chosen below together with the content of \
        the objects this analysis keeps — the ones its filter includes. The model \
        answers with a formatted report, shown beneath the listing when the \
        analysis is open. Describe the report you want: groupings, tables, lists, \
        comparisons. Formatted text only — the report cannot contain images or \
        links.

        Say how long the report should be as part of the task ("about one page", \
        "a short table only") — its length is not limited otherwise.

        Editing this task, or switching the model, reuses the already-filtered \
        objects; only the report is regenerated. Editing the Filter or Source \
        re-runs everything.
        """

    init(model: AnalysisNotebookModel, workspace: WorkspaceController) {
        self.model = model
        self.workspace = workspace
        self.undoSnapshot = model.payload

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
        ])
        view = container

        super.init()
        build()
        applyPayload()
        Task { [weak self] in await self?.loadModelName() }
    }

    func pageDidLoad() {
        undoSnapshot = model.payload
        refreshLastReport()
    }

    func undoToSnapshot() {
        model.setAnalysisText(undoSnapshot.analysisText)
        model.setAnalysisModelRoute(undoSnapshot.analysisModelRoute)
        applyPayload()
    }

    /// A fresh Analysis has no report task (`54 §4.3`) and reports on the local
    /// model. Restoring defaults here clears only this page's fields — the
    /// Source and Filter pages own theirs, including the filter's own route.
    func restoreDefaults() {
        model.setAnalysisText("")
        model.setAnalysisModelRoute(.default)
        applyPayload()
    }

    private func build() {
        stack.addArrangedSubview(label("Analysis", bold: true))

        let taskLabel = label("Analysis task", size: 11)
        taskLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(taskLabel)

        taskView.delegate = self
        taskView.isRichText = false
        taskView.font = .systemFont(ofSize: 12)
        taskView.isAutomaticQuoteSubstitutionEnabled = false
        taskView.textContainerInset = NSSize(width: 4, height: 4)
        taskView.autoresizingMask = [.width]
        taskView.minSize = NSSize(width: 0, height: 90)
        taskView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        taskView.isVerticallyResizable = true
        taskView.isHorizontallyResizable = false
        taskView.textContainer?.widthTracksTextView = true
        let scrollView = NSScrollView()
        scrollView.documentView = taskView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.heightAnchor.constraint(equalToConstant: 96),
            scrollView.widthAnchor.constraint(greaterThanOrEqualToConstant: 380),
        ])
        stack.addArrangedSubview(scrollView)

        let explanation = label(Self.explanation, size: 11)
        explanation.textColor = .secondaryLabelColor
        explanation.lineBreakMode = .byWordWrapping
        explanation.preferredMaxLayoutWidth = 380
        explanation.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(explanation)

        let modelHeading = label("Model", size: 11)
        modelHeading.textColor = .secondaryLabelColor
        stack.addArrangedSubview(modelHeading)
        routeControl.onChange = { [weak self] route in
            guard let self else { return }
            model.setAnalysisModelRoute(route)
            applyPayload()
        }
        stack.addArrangedSubview(routeControl.view)

        modelLabel.font = .systemFont(ofSize: 11)
        modelLabel.textColor = .secondaryLabelColor
        modelLabel.lineBreakMode = .byWordWrapping
        modelLabel.preferredMaxLayoutWidth = 380
        stack.addArrangedSubview(modelLabel)

        lastReportLabel.font = .systemFont(ofSize: 11)
        lastReportLabel.textColor = .secondaryLabelColor
        lastReportLabel.lineBreakMode = .byWordWrapping
        lastReportLabel.preferredMaxLayoutWidth = 380
        stack.addArrangedSubview(lastReportLabel)
    }

    private func applyPayload() {
        if taskView.string != model.payload.analysisText {
            taskView.string = model.payload.analysisText
        }
        routeControl.route = model.payload.analysisModelRoute
        refreshLastReport()
        Task { [weak self] in await self?.loadModelName() }
    }

    private func loadModelName() async {
        modelLabel.stringValue = await workspace.analysisModelRowText(
            for: model.payload.analysisModelRoute)
    }

    private func refreshLastReport() {
        lastReportLabel.stringValue = AnalysisReportMessages.lastReportRow(
            model.lastReport, isRunning: model.isGeneratingReport)
    }

    /// Instant-apply on every keystroke, like every other shell page — and each
    /// write invalidates only the report.
    func textDidChange(_ notification: Notification) {
        model.setAnalysisText(taskView.string)
        refreshLastReport()
    }

    private func label(_ text: String, bold: Bool = false, size: CGFloat = 12) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = bold
            ? NSFont.systemFont(ofSize: size, weight: .bold)
            : NSFont.systemFont(ofSize: size)
        field.isSelectable = false
        return field
    }
}
