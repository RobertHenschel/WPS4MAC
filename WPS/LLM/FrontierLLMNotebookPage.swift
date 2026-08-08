import AppKit
import Foundation
import WPSKit

/// The **Frontier Models** page (`56 §5`) — the third page of the LLM Settings
/// notebook, after Models and Detections.
///
/// Deliberately the `LocalLLMNotebookPage` shape: a table, rows of actions, a
/// status line, instant apply, no OK button. The differences are all consequences
/// of what a frontier model *is*: nothing is downloaded (the candidates are
/// populated), models are per **account**, and testing spends real plan usage —
/// so the page never generates anything the owner did not ask it to (D5).
@MainActor
final class FrontierLLMNotebookPage: NSObject, NotebookPageController,
    NSTableViewDataSource, NSTableViewDelegate
{
    let view: NSView

    private let registry: FrontierLLMRegistry
    private let service: FrontierLLMService
    private let table = NSTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let enableButton: NSButton
    private let disableButton: NSButton
    private let defaultButton: NSButton
    private let signInButton: NSButton
    private let signOutButton: NSButton
    private let removeAccountButton: NSButton
    private let testButton: NSButton
    private let testAllButton: NSButton
    private var rows: [FrontierModelRow] = []
    private var signInController: FrontierSignInController?
    private var busy = false

    init(registry: FrontierLLMRegistry, service: FrontierLLMService) {
        self.registry = registry
        self.service = service

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        for (title, width) in [
            ("Model", 150.0), ("Provider", 100.0), ("Account", 210.0), ("State", 200.0),
        ] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }

        let scan = NSButton(title: "Scan", target: nil, action: #selector(scan))
        signInButton = NSButton(
            title: "Sign In Claude Account…", target: nil, action: #selector(signIn))
        signOutButton = NSButton(title: "Sign Out", target: nil, action: #selector(signOut))
        removeAccountButton = NSButton(
            title: "Remove Account…", target: nil, action: #selector(removeAccount))
        enableButton = NSButton(title: "Enable", target: nil, action: #selector(enable))
        disableButton = NSButton(title: "Disable", target: nil, action: #selector(disable))
        defaultButton = NSButton(
            title: "Make Default", target: nil, action: #selector(makeDefault))
        testButton = NSButton(
            title: "Test Selected", target: nil, action: #selector(testSelected))
        testAllButton = NSButton(
            title: "Test All Enabled", target: nil, action: #selector(testAllEnabled))

        let accountActions = NSStackView(views: [
            scan, signInButton, signOutButton, removeAccountButton,
        ])
        accountActions.orientation = .horizontal
        accountActions.spacing = 8
        let modelActions = NSStackView(views: [enableButton, disableButton, defaultButton])
        modelActions.orientation = .horizontal
        modelActions.spacing = 8
        let testActions = NSStackView(views: [testButton, testAllButton])
        testActions.orientation = .horizontal
        testActions.spacing = 8
        let actions = NSStackView(views: [accountActions, modelActions, testActions])
        actions.orientation = .vertical
        actions.alignment = .leading
        actions.spacing = 6

        let note = NSTextField(wrappingLabelWithString: FrontierLLMMessages.probeCostNote)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [scroll, actions, note, status])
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
            note.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        super.init()
        table.dataSource = self
        table.delegate = self
        for button in [
            scan, signInButton, signOutButton, removeAccountButton, enableButton,
            disableButton, defaultButton, testButton, testAllButton,
        ] {
            button.target = self
        }
    }

    /// Scanning on load is free (D5): file-existence checks and two sub-second
    /// status subcommands. Nothing here generates.
    func pageDidLoad() {
        Task { [weak self] in
            await self?.service.scan()
            await self?.reload()
        }
    }

    func undoToSnapshot() { Task { [weak self] in await self?.reload() } }

    /// Clears the designated default. Deliberately does **not** sign anyone out
    /// or delete an account: those are the owner's own credentials, and
    /// "restore defaults" on a settings page must not throw them away.
    func restoreDefaults() {
        Task { [weak self] in
            guard let self else { return }
            try? await registry.setDefaultChoice(nil)
            FrontierLLMNotifications.postDefaultChoiceDidChange()
            await reload()
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(
        _ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int
    ) -> NSView? {
        let field = NSTextField(labelWithString: "")
        guard row < rows.count else { return field }
        let entry = rows[row]
        switch column?.identifier.rawValue {
        case "Model":
            field.stringValue = FrontierLLMMessages.defaultPrefixed(
                entry.displayName, isDefault: entry.isDefault)
            field.toolTip = entry.isDefault
                ? "Analyses set to Frontier use this model." : entry.choice.modelID
        case "Provider": field.stringValue = entry.choice.provider.displayName
        case "Account": field.stringValue = entry.accountDescription
        case "State":
            field.stringValue = entry.stateText
            field.toolTip = entry.stateText
        default: break
        }
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateSelectionControls()
    }

    private var selected: FrontierModelRow? {
        guard table.selectedRow >= 0, table.selectedRow < rows.count else { return nil }
        return rows[table.selectedRow]
    }

    private func updateSelectionControls() {
        let row = selected
        enableButton.isEnabled = !busy && row.map { !$0.isEnabled } == true
        disableButton.isEnabled = !busy && row?.isEnabled == true
        defaultButton.isEnabled = !busy && row.map { !$0.isDefault } == true
        testButton.isEnabled = !busy && row != nil
        testAllButton.isEnabled = !busy && rows.contains { $0.isEnabled }
        signInButton.isEnabled = !busy
        // Only a WPS-created account can be signed out of or removed from here.
        // The adopted account is the command line's own login: signing it out
        // would reach well outside WPS, and deleting its directory is not ours
        // to do (D3, `56 §4.4`).
        let isRemovable = row.map { isRemovableAccount($0.choice.accountID) } ?? false
        signOutButton.isEnabled = !busy && isRemovable
        removeAccountButton.isEnabled = !busy && isRemovable
        let tip = isRemovable
            ? nil : "Only accounts added in WPS can be signed out or removed here."
        signOutButton.toolTip = tip
        removeAccountButton.toolTip = tip
    }

    private var removableAccountIDs: Set<String> = []

    private func isRemovableAccount(_ id: String) -> Bool {
        removableAccountIDs.contains(id)
    }

    private func reload() async {
        rows = await registry.rows()
        removableAccountIDs = Set(
            await registry.accounts().filter { !$0.isAdoptedDefault }.map(\.id))
        let versions = await registry.versions()
        status.stringValue = FrontierLLMMessages.summary(
            versions: versions, defaultDescription: await registry.defaultDescription())
        if rows.isEmpty {
            let missing = FrontierProvider.allCases
                .filter { versions[$0] == nil }
                .map { FrontierCLIDiscovery.notFoundMessage(for: $0) }
            if !missing.isEmpty { status.stringValue = missing.joined(separator: " ") }
        }
        table.reloadData()
        updateSelectionControls()
    }

    private func setBusy(_ value: Bool, message: String? = nil) {
        busy = value
        if let message { status.stringValue = message }
        updateSelectionControls()
    }

    // MARK: - Actions

    @objc private func scan() {
        setBusy(true, message: "Scanning for installed command line agents…")
        Task { [weak self] in
            guard let self else { return }
            await service.scan()
            setBusy(false)
            await reload()
        }
    }

    @objc private func enable() {
        guard let row = selected else { return }
        apply { try await self.registry.setEnabled(true, for: row.choice) }
    }

    @objc private func disable() {
        guard let row = selected else { return }
        let wasDefault = row.isDefault
        apply {
            try await self.registry.setEnabled(false, for: row.choice)
            // Disabling the default clears it, so every analysis routed to
            // Frontier has to be told the model it was going to use is gone.
            if wasDefault { FrontierLLMNotifications.postDefaultChoiceDidChange() }
        }
    }

    @objc private func makeDefault() {
        guard let row = selected else { return }
        apply {
            try await self.registry.setDefaultChoice(row.choice)
            FrontierLLMNotifications.postDefaultChoiceDidChange()
        }
    }

    @objc private func testSelected() {
        guard let row = selected else { return }
        setBusy(true, message: "Testing \(row.displayName)…")
        Task { [weak self] in
            guard let self else { return }
            let verdict = await service.probe(row.choice)
            setBusy(false)
            await reload()
            status.stringValue = "\(row.displayName): "
                + FrontierLLMMessages.stateText(verdict)
        }
    }

    /// Only **enabled** rows, and only on signed-in accounts: testing every
    /// candidate on every account would spend plan usage on rows the owner has
    /// already said they do not want.
    @objc private func testAllEnabled() {
        let targets = rows.filter { $0.isEnabled && $0.isSignedIn }
        guard !targets.isEmpty else {
            status.stringValue = "Enable a model on a signed-in account first."
            return
        }
        setBusy(true, message: "Testing \(targets.count) enabled models…")
        Task { [weak self] in
            guard let self else { return }
            for (index, row) in targets.enumerated() {
                status.stringValue =
                    "Testing \(row.displayName) (\(index + 1) of \(targets.count))…"
                _ = await service.probe(row.choice)
            }
            setBusy(false)
            await reload()
            status.stringValue = "Finished testing \(targets.count) models."
        }
    }

    @objc private func signIn() {
        Task { [weak self] in
            guard let self else { return }
            guard let path = await registry.binaryPath(for: .claudeCode) else {
                status.stringValue = FrontierCLIDiscovery.notFoundMessage(for: .claudeCode)
                return
            }
            guard let parent = view.window else { return }
            let account: FrontierAccount
            do {
                account = try await registry.addClaudeAccount()
            } catch {
                status.stringValue = error.localizedDescription
                return
            }
            let controller = FrontierSignInController(
                accountLabel: account.label,
                session: FrontierSignInSession(
                    executable: path, configDirectory: account.configDirectory,
                    email: nil))
            signInController = controller
            controller.onFinish = { [weak self] succeeded in
                guard let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    await service.refreshAuth(accountID: account.id)
                    // An abandoned sign-in leaves an empty directory and a row
                    // reading "signed out", which is noise the owner did not
                    // ask for — so an account that never signed in is removed.
                    let signedIn = await registry.authStatus(forAccount: account.id)?
                        .isSignedIn == true
                    if !signedIn { try? await registry.removeAccount(id: account.id) }
                    await reload()
                    status.stringValue = signedIn
                        ? "Signed in." : (succeeded ? "Sign-in did not complete." : "Sign-in cancelled.")
                    signInController = nil
                }
            }
            controller.present(for: parent)
        }
    }

    @objc private func signOut() {
        guard let row = selected, isRemovableAccount(row.choice.accountID) else { return }
        let alert = NSAlert()
        alert.messageText = "Sign Out of This Account?"
        alert.informativeText = FrontierLLMMessages.signOutWarning
        alert.addButton(withTitle: "Sign Out")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        setBusy(true, message: "Signing out…")
        Task { [weak self] in
            guard let self else { return }
            await signOutAccount(row.choice.accountID)
            setBusy(false)
            await reload()
        }
    }

    @objc private func removeAccount() {
        guard let row = selected, isRemovableAccount(row.choice.accountID) else { return }
        let alert = NSAlert()
        alert.messageText = "Remove This Account?"
        alert.informativeText = """
            Its stored sign-in is deleted from WPS. Models on this account stop \
            being offered, and any of them designated as the default is cleared.
            """
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let accountID = row.choice.accountID
        Task { [weak self] in
            guard let self else { return }
            setBusy(true, message: "Removing account…")
            let wasDefault = await registry.defaultChoice()?.accountID == accountID
            await signOutAccount(accountID)
            do { try await registry.removeAccount(id: accountID) }
            catch { status.stringValue = error.localizedDescription }
            if wasDefault { FrontierLLMNotifications.postDefaultChoiceDidChange() }
            setBusy(false)
            await reload()
        }
    }

    private func signOutAccount(_ accountID: String) async {
        await service.signOut(accountID: accountID)
    }

    /// One registry mutation plus a redraw, the shape every button here shares.
    private func apply(_ work: @escaping () async throws -> Void) {
        Task { [weak self] in
            guard let self else { return }
            do { try await work() }
            catch { status.stringValue = error.localizedDescription }
            await reload()
        }
    }
}

// MARK: - The sign-in sheet

/// Drives `claude auth login --claudeai` (`56 §2.3`, D4).
///
/// The CLI does the hard part: it opens the browser itself and prints the URL as
/// a fallback. This sheet only has to show what it printed, offer the URL to
/// copy, and forward a pasted code to its stdin. **No credential passes through
/// WPS** — the CLI writes its own into the account's config directory.
@MainActor
private final class FrontierSignInController: NSWindowController {
    var onFinish: ((Bool) -> Void)?

    private let session: FrontierSignInSession
    private let transcript = NSTextField(wrappingLabelWithString: "Starting sign-in…")
    private let codeField = NSTextField(string: "")
    private let submitButton = NSButton(title: "Submit Code", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Sign-In Link", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var signInURL: String?
    private var finished = false

    init(accountLabel: String, session: FrontierSignInSession) {
        self.session = session
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 250),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Sign In to Claude"
        window.isReleasedWhenClosed = false

        let title = NSTextField(labelWithString: "Signing in \(accountLabel)")
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        transcript.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        transcript.textColor = .secondaryLabelColor
        transcript.lineBreakMode = .byWordWrapping
        transcript.maximumNumberOfLines = 6
        codeField.placeholderString = "Paste the code here if the browser shows one"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [copyButton, spacer, cancelButton, submitButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8

        let stack = NSStackView(views: [title, transcript, codeField, buttons])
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
            transcript.widthAnchor.constraint(equalTo: stack.widthAnchor),
            codeField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        super.init(window: window)
        submitButton.target = self
        submitButton.action = #selector(submitCode)
        submitButton.keyEquivalent = "\r"
        copyButton.target = self
        copyButton.action = #selector(copyLink)
        copyButton.isEnabled = false
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func present(for parent: NSWindow) {
        session.onOutput = { [weak self] text in self?.show(text) }
        session.onFinish = { [weak self] status in self?.finish(succeeded: status == 0) }
        guard let window else { return }
        parent.beginSheet(window)
        do { try session.start() }
        catch {
            transcript.stringValue = error.localizedDescription
            finish(succeeded: false)
        }
    }

    private func show(_ text: String) {
        // The tail is what matters: the URL, then the "Paste code here" prompt.
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        transcript.stringValue = lines.suffix(5).joined(separator: "\n")
        if let url = lines.compactMap(Self.url(in:)).last {
            signInURL = url
            copyButton.isEnabled = true
        }
    }

    static func url(in line: String) -> String? {
        guard let range = line.range(of: "https://") else { return nil }
        let candidate = line[range.lowerBound...]
            .prefix { !$0.isWhitespace }
        return candidate.isEmpty ? nil : String(candidate)
    }

    @objc private func submitCode() {
        session.submit(codeField.stringValue)
        codeField.stringValue = ""
        transcript.stringValue = "Code submitted — finishing sign-in…"
    }

    @objc private func copyLink() {
        guard let signInURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(signInURL, forType: .string)
        copyButton.title = "Link Copied"
    }

    @objc private func cancel() {
        session.cancel()
        finish(succeeded: false)
    }

    private func finish(succeeded: Bool) {
        guard !finished else { return }
        finished = true
        session.onOutput = nil
        session.onFinish = nil
        if let window {
            if let parent = window.sheetParent { parent.endSheet(window) } else { close() }
        }
        onFinish?(succeeded)
    }
}
