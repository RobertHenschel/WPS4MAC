import Foundation
import WPSKit

/// Shell-global frontier-model configuration (`56 §4.2`) — the
/// `LocalLLMRegistry` shape, one file beside it.
///
/// **Persisted:** the accounts the owner added, which model choices they
/// enabled, and which one is the default. **Session-only:** every probe verdict,
/// every detected binary path and version, every `auth status` answer — exactly
/// the `tested` map's stance in `LocalLLMRegistry`, because all of it can change
/// under the shell and re-deriving it is cheap.
///
/// **No credential ever reaches this file.** An account is a directory path; the
/// CLI owns what is in it.
private struct FrontierRegistryFile: Codable, Sendable {
    var schemaVersion: Int = 1
    var accounts: [FrontierAccount] = []
    var enabledChoices: [FrontierModelChoice] = []
    var defaultChoice: FrontierModelChoice?
}

/// One provider's detected state this session.
struct FrontierProviderStatus: Sendable, Hashable {
    var provider: FrontierProvider
    /// nil when no binary was found in any searched directory.
    var binaryPath: String?
    var version: String?

    var isInstalled: Bool { binaryPath != nil }
}

/// One account's detected state this session.
struct FrontierAccountStatus: Sendable, Hashable {
    var account: FrontierAccount
    var auth: FrontierAuthStatus?

    /// What the Account column shows.
    var description: String {
        guard let auth, auth.isSignedIn else { return "\(account.label) — signed out" }
        return auth.describe(fallback: account.label)
    }

    var isSignedIn: Bool { auth?.isSignedIn == true }
}

/// One row of the Frontier Models table.
struct FrontierModelRow: Sendable, Hashable {
    var choice: FrontierModelChoice
    var displayName: String
    var accountDescription: String
    var isEnabled: Bool
    var isDefault: Bool
    var isSignedIn: Bool
    var verdict: FrontierProbeVerdict?

    /// The State column (`56 §5`). Disabled reads as Disabled regardless of what
    /// a probe once said — the owner turned the row off, and that is the fact.
    var stateText: String {
        guard isEnabled else { return "Disabled" }
        guard isSignedIn else { return "Signed out" }
        return FrontierLLMMessages.stateText(verdict)
    }
}

actor FrontierLLMRegistry {
    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WPS2/LLM", isDirectory: true)
            .appendingPathComponent("frontier.json")
    }

    /// Where WPS-created Claude account directories live. Each is one account's
    /// entire CLI configuration, created empty and signed into.
    static var defaultAccountsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/WPS2/FrontierLLM/claude-accounts",
                isDirectory: true)
    }

    private let fileURL: URL
    private let accountsRoot: URL
    private var file: FrontierRegistryFile

    // Session-only state.
    private var providerStatuses: [FrontierProvider: FrontierProviderStatus] = [:]
    private var authStatuses: [String: FrontierAuthStatus] = [:]
    private var verdicts: [FrontierModelChoice: FrontierProbeVerdict] = [:]
    /// Models seeded from the owner's own Codex config (`56 §4.3`).
    private var configuredModels: [FrontierProvider: [String]] = [:]

    init(
        fileURL: URL = FrontierLLMRegistry.defaultFileURL,
        accountsRoot: URL = FrontierLLMRegistry.defaultAccountsRoot
    ) {
        self.fileURL = fileURL
        self.accountsRoot = accountsRoot
        self.file = Self.load(from: fileURL)
        Self.normalize(&file)
    }

    // MARK: - Accounts

    func accounts() -> [FrontierAccount] {
        Self.normalize(&file)
        return file.accounts
    }

    func accounts(for provider: FrontierProvider) -> [FrontierAccount] {
        accounts().filter { $0.provider == provider }
    }

    /// Creates an empty WPS-owned config directory and records the account. The
    /// caller signs into it afterwards; an account that is never signed into is
    /// harmless — its rows simply read "Signed out".
    func addClaudeAccount(label: String? = nil) throws -> FrontierAccount {
        let id = UUID().uuidString
        let directory = accountsRoot.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = accounts(for: .claudeCode).count
        let account = FrontierAccount(
            id: id, provider: .claudeCode, configDirectory: directory.path,
            label: label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "Account \(existing + 1)")
        file.accounts.append(account)
        try persist()
        return account
    }

    /// Removes an account **and its configuration directory**: the CLI stores
    /// that account's credentials there, so deleting it is what makes removal
    /// mean removal. The adopted default account cannot be removed — it is the
    /// CLI's own login, which WPS did not create and must not delete.
    func removeAccount(id: String) throws {
        guard let account = file.accounts.first(where: { $0.id == id }),
              let directory = account.configDirectory
        else {
            throw ProviderError.unsupportedOperation("remove the command line's own account")
        }
        file.accounts.removeAll { $0.id == id }
        // Any choice naming it goes too, default included, or a stale default
        // would point at an account that no longer exists.
        file.enabledChoices.removeAll { $0.accountID == id }
        if file.defaultChoice?.accountID == id { file.defaultChoice = nil }
        authStatuses[id] = nil
        verdicts = verdicts.filter { $0.key.accountID != id }
        try persist()
        try? FileManager.default.removeItem(at: URL(filePath: directory))
    }

    func setAccountLabel(_ label: String, for id: String) throws {
        guard let index = file.accounts.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, file.accounts[index].label != trimmed else { return }
        file.accounts[index].label = trimmed
        try persist()
    }

    // MARK: - Session state

    func setProviderStatus(_ status: FrontierProviderStatus) {
        providerStatuses[status.provider] = status
    }

    func providerStatus(_ provider: FrontierProvider) -> FrontierProviderStatus? {
        providerStatuses[provider]
    }

    func binaryPath(for provider: FrontierProvider) -> String? {
        providerStatuses[provider]?.binaryPath
    }

    func versions() -> [FrontierProvider: String] {
        providerStatuses.compactMapValues(\.version)
    }

    func setAuthStatus(_ status: FrontierAuthStatus?, forAccount id: String) {
        authStatuses[id] = status
        // The account's own label follows the email the CLI reports, so a
        // signed-in account stops reading "Account 2".
        if let email = status?.email?.trimmingCharacters(in: .whitespacesAndNewlines),
           !email.isEmpty,
           let index = file.accounts.firstIndex(where: { $0.id == id }),
           file.accounts[index].label != email,
           file.accounts[index].configDirectory != nil
        {
            file.accounts[index].label = email
            try? persist()
        }
    }

    func authStatus(forAccount id: String) -> FrontierAuthStatus? { authStatuses[id] }

    func accountStatuses(for provider: FrontierProvider) -> [FrontierAccountStatus] {
        accounts(for: provider).map {
            FrontierAccountStatus(account: $0, auth: authStatuses[$0.id])
        }
    }

    func setConfiguredModels(_ models: [String], for provider: FrontierProvider) {
        configuredModels[provider] = models
    }

    func recordVerdict(_ verdict: FrontierProbeVerdict, for choice: FrontierModelChoice) {
        verdicts[choice] = verdict
    }

    func verdict(for choice: FrontierModelChoice) -> FrontierProbeVerdict? {
        verdicts[choice]
    }

    func clearVerdicts(forAccount id: String) {
        verdicts = verdicts.filter { $0.key.accountID != id }
    }

    // MARK: - Choices

    /// Every row the page draws: each installed provider's candidate models,
    /// once per account it has.
    func rows() -> [FrontierModelRow] {
        Self.normalize(&file)
        let enabled = Set(file.enabledChoices)
        var result: [FrontierModelRow] = []
        for provider in FrontierProvider.allCases {
            guard providerStatuses[provider]?.isInstalled ?? false else { continue }
            let models = FrontierLLMCandidates.models(
                for: provider, includingConfigured: configuredModels[provider] ?? [])
            for account in accounts(for: provider) {
                let status = FrontierAccountStatus(
                    account: account, auth: authStatuses[account.id])
                for model in models {
                    let choice = FrontierModelChoice(
                        provider: provider, accountID: account.id, modelID: model.modelID)
                    result.append(
                        FrontierModelRow(
                            choice: choice,
                            displayName: model.displayName,
                            accountDescription: status.description,
                            isEnabled: enabled.contains(choice),
                            isDefault: file.defaultChoice == choice,
                            isSignedIn: status.isSignedIn,
                            verdict: verdicts[choice]))
                }
            }
        }
        return result
    }

    func setEnabled(_ enabled: Bool, for choice: FrontierModelChoice) throws {
        if enabled {
            guard !file.enabledChoices.contains(choice) else { return }
            file.enabledChoices.append(choice)
        } else {
            file.enabledChoices.removeAll { $0 == choice }
            // A disabled row cannot stay the default: the default *is* the model
            // an analysis will use, and using a row the owner just switched off
            // would be the opposite of what they asked for.
            if file.defaultChoice == choice { file.defaultChoice = nil }
        }
        try persist()
    }

    func isEnabled(_ choice: FrontierModelChoice) -> Bool {
        file.enabledChoices.contains(choice)
    }

    /// The designated default, or nil. **nil is the whole no-behaviour-change
    /// guarantee** (`56 §4.2`): until the owner designates one, an analysis set
    /// to Frontier has nothing to route to and says so.
    func defaultChoice() -> FrontierModelChoice? {
        Self.normalize(&file)
        return file.defaultChoice
    }

    /// Designating a default enables it too — a default nobody enabled would be
    /// invisible in the table it is supposed to be a row of.
    func setDefaultChoice(_ choice: FrontierModelChoice?) throws {
        guard let choice else {
            file.defaultChoice = nil
            try persist()
            return
        }
        guard file.accounts.contains(where: { $0.id == choice.accountID }) else {
            throw ProviderError.operationFailed("That account is no longer configured.")
        }
        if !file.enabledChoices.contains(choice) { file.enabledChoices.append(choice) }
        file.defaultChoice = choice
        try persist()
    }

    /// How the default reads on the page and in the analysis notebook's Model
    /// row. nil when none is designated.
    func defaultDescription() -> String? {
        guard let choice = file.defaultChoice else { return nil }
        let account = file.accounts.first { $0.id == choice.accountID }
        let status = account.map {
            FrontierAccountStatus(account: $0, auth: authStatuses[$0.id])
        }
        return FrontierLLMMessages.choiceDescription(
            modelName: FrontierLLMCandidates.displayName(
                provider: choice.provider, modelID: choice.modelID),
            provider: choice.provider,
            account: status?.description ?? "unknown account")
    }

    func account(id: String) -> FrontierAccount? {
        accounts().first { $0.id == id }
    }

    // MARK: - Persistence

    private static func load(from url: URL) -> FrontierRegistryFile {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(FrontierRegistryFile.self, from: data),
              decoded.schemaVersion == 1
        else { return FrontierRegistryFile() }
        return decoded
    }

    /// Both adopted default accounts always exist — they are the CLIs' own
    /// logins, which need no setup and cannot be removed (D3).
    private static func normalize(_ file: inout FrontierRegistryFile) {
        for provider in FrontierProvider.allCases {
            let adopted = FrontierAccount.adoptedDefault(for: provider)
            if !file.accounts.contains(where: { $0.id == adopted.id }) {
                file.accounts.insert(adopted, at: 0)
            }
        }
        // A default that is not enabled, or names an account that is gone, is not
        // a default anyone can act on.
        if let choice = file.defaultChoice {
            let accountExists = file.accounts.contains { $0.id == choice.accountID }
            if !accountExists {
                file.defaultChoice = nil
            } else if !file.enabledChoices.contains(choice) {
                file.enabledChoices.append(choice)
            }
        }
        file.enabledChoices.removeAll { choice in
            !file.accounts.contains { $0.id == choice.accountID }
        }
    }

    private func persist() throws {
        Self.normalize(&file)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: fileURL, options: .atomic)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
