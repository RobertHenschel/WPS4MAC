import AppKit
import Foundation
import WPSKit

@MainActor
final class LocalLLMNotebookPage: NSObject, NotebookPageController, NSTableViewDataSource, NSTableViewDelegate {
    let view: NSView
    private let registry: LocalLLMRegistry
    private let environment: LocalLLMEnvironment
    private let service: LocalLLMService
    private let table: NSTableView
    private let removeButton: NSButton
    private let deleteDownloadButton: NSButton
    private let status = NSTextField(wrappingLabelWithString: "")
    private var models: [LocalLLMModelDisplay] = []
    private var defaultModelID: String?
    private var downloadTask: Task<Void, Never>?
    private var downloadProgress: LLMDownloadProgressController?

    init(registry: LocalLLMRegistry, environment: LocalLLMEnvironment, service: LocalLLMService) {
        self.registry = registry; self.environment = environment; self.service = service
        let table = NSTableView(); self.table = table
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder; scroll.documentView = table
        [("Model", 140.0), ("Repository", 220.0), ("Source", 80.0), ("State", 120.0)]
            .forEach { title, width in
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
                column.title = title
                column.width = width
                table.addTableColumn(column)
        }
        let refresh = NSButton(title: "Refresh Models", target: nil, action: #selector(refreshModels))
        let add = NSButton(title: "Add…", target: nil, action: #selector(addModel))
        let remove = NSButton(title: "Remove Entry", target: nil, action: #selector(removeModel))
        remove.isEnabled = false
        self.removeButton = remove
        let `default` = NSButton(title: "Make Default", target: nil, action: #selector(makeDefault))
        let setup = NSButton(title: "Set Up LLM Environment", target: nil, action: #selector(setUp))
        let download = NSButton(title: "Download Selected", target: nil, action: #selector(downloadSelected))
        let deleteDownload = NSButton(
            title: "Delete Download…", target: nil, action: #selector(deleteDownloadedModel))
        deleteDownload.isEnabled = false
        self.deleteDownloadButton = deleteDownload
        let test = NSButton(title: "Test Selected", target: nil, action: #selector(testSelected))
        let testAll = NSButton(title: "Test All", target: nil, action: #selector(testAll))
        // Keep related actions together, but split them into compact rows so
        // this page fits in the notebook's normal width.
        let modelActions = NSStackView(views: [refresh, add, remove, `default`])
        modelActions.orientation = .horizontal
        modelActions.spacing = 8
        let environmentActions = NSStackView(views: [setup, download, deleteDownload])
        environmentActions.orientation = .horizontal
        environmentActions.spacing = 8
        let testActions = NSStackView(views: [test, testAll])
        testActions.orientation = .horizontal
        testActions.spacing = 8
        let actions = NSStackView(views: [modelActions, environmentActions, testActions])
        actions.orientation = .vertical
        actions.alignment = .leading
        actions.spacing = 6

        let stack = NSStackView(views: [scroll, actions, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view = NSView()
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 220),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        super.init()
        table.dataSource = self
        table.delegate = self
        [refresh, add, remove, `default`, setup, download, deleteDownload, test, testAll]
            .forEach { $0.target = self }
    }

    func pageDidLoad() { Task { [weak self] in await self?.reload() } }
    func undoToSnapshot() { Task { await reload() } }
    func restoreDefaults() { Task { try? await registry.setDefaultModelID(nil); await modelSelectionChanged(); await reload() } }

    /// Every path that changes which model inference will use goes through here.
    /// Terminating the resident helper is the old half; telling the detection
    /// engine to drop its cached verdicts is the new one (`42 §7.3`) — a cached
    /// outcome belongs to the model that produced it.
    private func modelSelectionChanged() async {
        await service.defaultModelChanged()
        DetectionNotifications.postLLMDefaultModelDidChange()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { models.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let field = NSTextField(labelWithString: ""); guard row < models.count else { return field }; let model = models[row]
        switch column?.identifier.rawValue {
        case "Model":
            let isDefault = model.model.repoID == defaultModelID
            field.stringValue = isDefault ? "Default — \(model.model.displayName)" : model.model.displayName
            field.toolTip = isDefault ? "Current default model" : nil
        case "Repository": field.stringValue = model.model.repoID
        case "Source": field.stringValue = sourceText(model.source)
        case "State": field.stringValue = stateText(model.readiness)
        default: break
        }
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateSelectionControls()
    }

    @objc private func refreshModels() { Task { await reload() } }
    @objc private func addModel() {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "owner/model"
        let alert = NSAlert(); alert.messageText = "Add Hugging Face Model"; alert.informativeText = "Repository ID (for example, owner/model):"; alert.accessoryView = field
        alert.addButton(withTitle: "Add"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { [weak self] in
            guard let self else { return }
            do { try await registry.addModel(repoID: field.stringValue); status.stringValue = "Model added." }
            catch { status.stringValue = error.localizedDescription }
            await reload()
        }
    }
    @objc private func removeModel() {
        guard let selected = selectedModelDisplay else {
            status.stringValue = "Select an added model to remove."
            return
        }
        guard selected.source == .added else {
            status.stringValue = selected.source == .builtin
                ? "Built-in models cannot be removed."
                : "Discovered models come from the shared Hugging Face cache and are not registry entries."
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await registry.removeModel(repoID: selected.model.repoID)
                let remainsDiscovered = environment.isModelDownloaded(selected.model.repoID)
                await reload()
                status.stringValue = remainsDiscovered
                    ? "Removed the registry entry. Its shared cached weights remain visible as Discovered."
                    : "Model removed."
            } catch {
                status.stringValue = error.localizedDescription
            }
        }
    }
    @objc private func makeDefault() {
        guard let selected = selectedModel else { return }
        Task { [weak self] in
            guard let self else { return }
            do { try await registry.setDefaultModelID(selected.repoID); await modelSelectionChanged(); status.stringValue = "Default model: \(selected.displayName)." }
            catch { status.stringValue = error.localizedDescription }
            await reload()
        }
    }
    @objc private func setUp() {
        Task { [weak self] in
            guard let self, let model = await registry.defaultModelID() else { return }
            do { try await environment.setUp(selectedModel: model) { _ in }; status.stringValue = "LLM environment ready."; await reload() }
            catch { status.stringValue = error.localizedDescription }
        }
    }
    @objc private func testSelected() {
        Task { [weak self] in
            guard let self, table.selectedRow >= 0, table.selectedRow < models.count else { return }
            let model = models[table.selectedRow].model.repoID
            let probe = LocalLLMClient(environment: environment)
            do { _ = try await probe.measure(model: model, prompt: "Reply briefly.", content: "Test."); await probe.terminate(); await registry.recordTestSuccess(model); status.stringValue = "\(model) is ready." }
            catch { await probe.terminate(); await registry.recordTestFailure(model, message: error.localizedDescription); status.stringValue = error.localizedDescription }
            await reload()
        }
    }
    @objc private func downloadSelected() {
        guard downloadTask == nil, let selected = selectedModel, let parentWindow = view.window
        else { return }
        let progress = LLMDownloadProgressController(modelName: selected.displayName)
        progress.onCancel = { [weak self] in self?.downloadTask?.cancel() }
        downloadProgress = progress
        progress.present(for: parentWindow)
        downloadTask = Task { [weak self, weak progress] in
            guard let self else { return }
            let resultMessage: String
            do {
                try await environment.downloadModel(selected.repoID) { [weak progress] message in
                    Task { @MainActor in progress?.update(message) }
                }
                try Task.checkCancellation()
                resultMessage = "Downloaded \(selected.displayName)."
            } catch is CancellationError {
                resultMessage = "Download canceled."
            } catch {
                resultMessage = error.localizedDescription
            }
            await reload()
            status.stringValue = resultMessage
            progress?.dismiss()
            downloadTask = nil
            downloadProgress = nil
            updateSelectionControls()
        }
    }
    @objc private func deleteDownloadedModel() {
        guard downloadTask == nil, let selected = selectedModelDisplay,
              environment.isModelDownloaded(selected.model.repoID)
        else {
            status.stringValue = "The selected model has no completed download to delete."
            return
        }

        let alert = NSAlert()
        alert.messageText = "Delete Downloaded Model?"
        alert.informativeText = """
            Move \(selected.model.repoID) from the shared Hugging Face cache to Trash?

            Other applications using the same cache will no longer find these weights. \
            Empty Trash later to reclaim the disk space.
            """
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                if await registry.defaultModelID() == selected.model.repoID {
                    await modelSelectionChanged()
                }
                try environment.trashDownloadedModel(selected.model.repoID)
                await registry.clearTestResult(selected.model.repoID)
                await reload()
                status.stringValue = "Moved \(selected.model.displayName)'s downloaded weights to Trash."
            } catch {
                status.stringValue = error.localizedDescription
            }
        }
    }
    @objc private func testAll() {
        Task { [weak self] in
            guard let self else { return }
            for model in models where environment.isModelDownloaded(model.model.repoID) {
                let probe = LocalLLMClient(environment: environment)
                do { _ = try await probe.measure(model: model.model.repoID, prompt: "Reply briefly.", content: "Test."); await registry.recordTestSuccess(model.model.repoID) }
                catch { await registry.recordTestFailure(model.model.repoID, message: error.localizedDescription) }
                await probe.terminate()
            }
            status.stringValue = "Finished testing downloaded models."
            await reload()
        }
    }
    private var selectedModel: LocalLLMModel? {
        selectedModelDisplay?.model
    }
    private var selectedModelDisplay: LocalLLMModelDisplay? {
        guard table.selectedRow >= 0, table.selectedRow < models.count else { return nil }
        return models[table.selectedRow]
    }
    private func updateSelectionControls() {
        let selected = selectedModelDisplay
        removeButton.isEnabled = selected?.source == .added
        deleteDownloadButton.isEnabled = downloadTask == nil
            && selected.map { environment.isModelDownloaded($0.model.repoID) } == true
        switch selected?.source {
        case .builtin:
            removeButton.toolTip = "Built-in models cannot be removed."
        case .discovered:
            removeButton.toolTip = "Discovered models are supplied by the shared Hugging Face cache."
        default:
            removeButton.toolTip = nil
        }
        deleteDownloadButton.toolTip = deleteDownloadButton.isEnabled
            ? "Move this model's downloaded weights from the shared cache to Trash."
            : nil
    }
    private func reload() async {
        defaultModelID = await registry.defaultModelID()
        models = await registry.allModels()
        status.stringValue = environment.isVenvReady ? "Environment ready." : "Environment not set up."
        table.reloadData()
        updateSelectionControls()
    }
    private func sourceText(_ source: LocalLLMModelSource) -> String { switch source { case .builtin: "Built-in"; case .added: "Added"; case .discovered: "Discovered" } }
    private func stateText(_ state: LocalLLMModelReadiness) -> String { switch state { case .notDownloaded: "Not Downloaded"; case .downloadedUntested: "Downloaded, untested"; case .ready: "Ready"; case .failed(let error): "Failed: \(error)" } }
}

@MainActor
private final class LLMDownloadProgressController: NSWindowController {
    var onCancel: (() -> Void)?

    private let message = NSTextField(wrappingLabelWithString: "Preparing download…")
    private let indicator = NSProgressIndicator()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    init(modelName: String) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 154),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.title = "Download Model"
        window.isReleasedWhenClosed = false

        let title = NSTextField(labelWithString: "Downloading \(modelName)")
        title.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle

        indicator.style = .bar
        indicator.isIndeterminate = true
        indicator.controlSize = .regular

        cancelButton.target = nil
        cancelButton.action = #selector(cancelDownload)
        cancelButton.keyEquivalent = "\u{1b}"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [spacer, cancelButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY

        let stack = NSStackView(views: [title, message, indicator, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            title.widthAnchor.constraint(equalTo: stack.widthAnchor),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor),
            indicator.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        super.init(window: window)
        cancelButton.target = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    func present(for parentWindow: NSWindow) {
        indicator.startAnimation(nil)
        parentWindow.beginSheet(window!)
    }

    func update(_ text: String) {
        message.stringValue = text
    }

    func dismiss() {
        indicator.stopAnimation(nil)
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            close()
        }
    }

    @objc private func cancelDownload() {
        cancelButton.isEnabled = false
        cancelButton.title = "Canceling…"
        message.stringValue = "Stopping the download…"
        onCancel?()
    }
}
