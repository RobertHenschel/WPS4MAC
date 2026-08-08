import Foundation

/// The pure, dependency-free half of Frontier Models (`56-frontier-models.md`):
/// the vocabulary, the shipped candidate lists, the **argv builders**, the CLI
/// output parsers, the probe verdict rules, the character-based measurement and
/// the binary-discovery rules.
///
/// Free of AppKit, of `Process`, and of every shell service — like
/// `WPAnalysisModel.swift` and `DetectionContract.swift` — so the test bundle
/// compiles and covers it directly. **The argv builders being pure is the point:
/// the safety story of this plan is "the CLIs are used as model gateways, never
/// as agents", and that promise is only checkable if the arguments are a value a
/// test can assert on.**

// MARK: - Vocabulary

/// The two installed CLI agents this cut knows about (`56 §4.1`).
enum FrontierProvider: String, Codable, Sendable, Hashable, CaseIterable {
    case claudeCode
    case codex

    var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    /// The executable's name, looked for in `FrontierCLIDiscovery.searchPaths`.
    var binaryName: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        }
    }

    /// Whether this provider supports several signed-in accounts. Claude does,
    /// through `CLAUDE_CONFIG_DIR` (`56 §2.2`); Codex's `CODEX_HOME` equivalent
    /// is deliberately out of scope, so it has exactly one implicit account.
    var supportsMultipleAccounts: Bool { self == .claudeCode }
}

/// One signed-in account. Claude may have several; Codex has exactly one, whose
/// `configDirectory` is always nil.
///
/// **WPS never stores a credential.** The CLI owns its own storage (Keychain,
/// its config directory); all that is persisted here is which directory to point
/// the CLI at.
struct FrontierAccount: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var provider: FrontierProvider
    /// nil means the CLI's own default location — the owner's existing login,
    /// adopted as Account 1 (D3).
    var configDirectory: String?
    /// The email once `auth status` has reported one; a placeholder until then.
    var label: String

    init(
        id: String, provider: FrontierProvider, configDirectory: String? = nil,
        label: String
    ) {
        self.id = id
        self.provider = provider
        self.configDirectory = configDirectory
        self.label = label
    }

    /// The adopted default account, whose id is fixed so a stored default choice
    /// naming it survives a relaunch (`56 §4.4`).
    static func adoptedDefault(for provider: FrontierProvider) -> FrontierAccount {
        FrontierAccount(
            id: "default:\(provider.rawValue)", provider: provider,
            configDirectory: nil,
            label: provider == .claudeCode ? "Signed-in account" : "ChatGPT")
    }

    var isAdoptedDefault: Bool { configDirectory == nil }
}

/// One row of the Frontier Models table: a model, on a provider, through an
/// account.
struct FrontierModelChoice: Codable, Sendable, Hashable {
    var provider: FrontierProvider
    var accountID: String
    var modelID: String

    init(provider: FrontierProvider, accountID: String, modelID: String) {
        self.provider = provider
        self.accountID = accountID
        self.modelID = modelID
    }
}

/// A model this shell knows how to offer. Populated, never downloaded — the
/// owner scoped this page to "you can populate the list" (`56 §4.3`).
struct FrontierCandidateModel: Sendable, Hashable {
    let provider: FrontierProvider
    let modelID: String
    let displayName: String
    /// What to assume before a probe has reported the real number. Conservative
    /// on purpose: under-estimating the window splits input into more parts than
    /// necessary, while over-estimating overflows it (`56 §6.3`).
    let assumedContextWindow: Int
}

// MARK: - Candidates

enum FrontierLLMCandidates {
    /// Used when neither a probe nor a shipped candidate knows better.
    static let fallbackContextWindow = 200_000

    /// `claude-fable-5`'s window was **measured** at 1,000,000 with
    /// `maxOutputTokens` 64,000 (`56 §2.4`); the others take the family's
    /// standard 200,000.
    static let claudeCode: [FrontierCandidateModel] = [
        FrontierCandidateModel(
            provider: .claudeCode, modelID: "claude-fable-5",
            displayName: "Fable 5", assumedContextWindow: 1_000_000),
        FrontierCandidateModel(
            provider: .claudeCode, modelID: "claude-opus-5",
            displayName: "Opus 5", assumedContextWindow: 200_000),
        FrontierCandidateModel(
            provider: .claudeCode, modelID: "claude-sonnet-5",
            displayName: "Sonnet 5", assumedContextWindow: 200_000),
        FrontierCandidateModel(
            provider: .claudeCode, modelID: "claude-haiku-4-5-20251001",
            displayName: "Haiku 4.5", assumedContextWindow: 200_000),
    ]

    /// Codex reports no context window anywhere in its output (`56 §2.5` — its
    /// `turn.completed` usage carries token counts only), so these keep the
    /// conservative fallback and a probe never improves on it.
    static let codex: [FrontierCandidateModel] = [
        FrontierCandidateModel(
            provider: .codex, modelID: "gpt-5.6-sol",
            displayName: "GPT-5.6 Sol", assumedContextWindow: fallbackContextWindow),
        FrontierCandidateModel(
            provider: .codex, modelID: "gpt-5.5",
            displayName: "GPT-5.5", assumedContextWindow: fallbackContextWindow),
    ]

    static func models(for provider: FrontierProvider) -> [FrontierCandidateModel] {
        switch provider {
        case .claudeCode: return claudeCode
        case .codex: return codex
        }
    }

    static func candidate(
        provider: FrontierProvider, modelID: String
    ) -> FrontierCandidateModel? {
        models(for: provider).first { $0.modelID == modelID }
    }

    /// The display name for a model id, falling back to the id itself so a
    /// model seeded from the owner's own `config.toml` still reads sensibly.
    static func displayName(provider: FrontierProvider, modelID: String) -> String {
        candidate(provider: provider, modelID: modelID)?.displayName ?? modelID
    }

    /// Candidates plus anything the owner's own Codex config names, so the model
    /// they actually use is offered even when it postdates this build
    /// (`56 §4.3`). Order is stable: shipped first, discovered after.
    static func models(
        for provider: FrontierProvider, includingConfigured configured: [String]
    ) -> [FrontierCandidateModel] {
        var result = models(for: provider)
        let known = Set(result.map(\.modelID))
        for modelID in configured where !known.contains(modelID) && !modelID.isEmpty {
            result.append(
                FrontierCandidateModel(
                    provider: provider, modelID: modelID, displayName: modelID,
                    assumedContextWindow: fallbackContextWindow))
        }
        return result
    }

    /// The one line of `~/.codex/config.toml` this plan reads: `model = "…"`
    /// (`56 §2.1`). A whole TOML parser for one seed value would be cost with no
    /// benefit, and a miss simply means the shipped candidates stand alone.
    static func configuredCodexModel(fromConfigTOML text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Only the top-level key: a `[profiles.x]` section's own `model =`
            // is not the default, and sections come after the preamble.
            if trimmed.hasPrefix("[") { break }
            guard trimmed.hasPrefix("model") else { continue }
            let remainder = trimmed.dropFirst("model".count)
                .trimmingCharacters(in: .whitespaces)
            guard remainder.hasPrefix("=") else { continue }
            let value = remainder.dropFirst().trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 else {
                continue
            }
            let model = String(value.dropFirst().dropLast())
            return model.isEmpty ? nil : model
        }
        return nil
    }
}

// MARK: - Discovery

/// Where to look for the CLIs. A GUI application inherits **no login-shell
/// `PATH`**, so `/usr/bin/env claude` finds nothing — the paths have to be
/// searched explicitly. `~/.local/bin` is first because that is where both
/// binaries were measured on this machine (`56 §2.1`).
enum FrontierCLIDiscovery {
    static let relativeSearchDirectories = [
        ".local/bin",
        "bin",
        ".bun/bin",
        ".npm-global/bin",
    ]

    static let absoluteSearchDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
    ]

    /// Every path worth stat-ing for this provider's binary, in order.
    static func candidatePaths(
        for provider: FrontierProvider, home: String
    ) -> [String] {
        let name = provider.binaryName
        let trimmedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        return relativeSearchDirectories.map { "\(trimmedHome)/\($0)/\(name)" }
            + absoluteSearchDirectories.map { "\($0)/\(name)" }
    }

    /// What the page says when a provider is missing — naming the directories
    /// searched, because "not installed" without them is unactionable.
    static func notFoundMessage(for provider: FrontierProvider) -> String {
        let directories = (relativeSearchDirectories.map { "~/\($0)" }
            + absoluteSearchDirectories).joined(separator: ", ")
        return "\(provider.displayName) is not installed — looked in \(directories)."
    }

    /// `claude --version` prints `2.1.210 (Claude Code)`; `codex --version`
    /// prints `codex-cli 0.144.1`. Both are one line and neither is worth a
    /// grammar — the whole trimmed line is the version string shown.
    static func version(fromVersionOutput output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let line else { return nil }
        return String(line).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - The spawn contract

/// Every argument vector WPS ever passes to a frontier CLI (`56 §6.1`).
///
/// **Three rules hold this file together, and each is test-pinned:**
///
/// 1. **Never `--bare`.** Its own help says authentication becomes strictly
///    `ANTHROPIC_API_KEY` — i.e. it disables the OAuth/Keychain path that *is*
///    a subscription account, so it would break the only auth this plan uses
///    (`56 §2.7`).
/// 2. **Never any `--dangerously-*` flag.** Generation is all this needs.
/// 3. **Tools off, sandbox read-only, approvals never requested.** The CLIs are
///    used as model gateways, not as agents. Widening this is a different plan
///    with a different name.
enum FrontierLLMCommand {
    /// The prompt and content are joined and delivered on **stdin**, never as an
    /// argument: report content runs to megabytes and `ARG_MAX` is not a risk
    /// worth taking. Both CLIs read a prompt from stdin (`56 §2.4`, `§2.5`).
    static func input(prompt: String, content: String) -> String {
        content.isEmpty ? prompt : prompt + "\n\n" + content
    }

    /// One text generation.
    ///
    /// `--setting-sources ""` and `--disable-slash-commands` are **load-bearing**
    /// beyond tidiness: without them the CLI loads the owner's own settings,
    /// hooks, plugins, `CLAUDE.md` and skills into a WPS report generation. With
    /// them the measured run reported exactly one model in `modelUsage` instead
    /// of two (`56 §16.2`).
    static func generate(provider: FrontierProvider, modelID: String) -> [String] {
        switch provider {
        case .claudeCode:
            return [
                "-p",
                "--model", modelID,
                "--output-format", "json",
                "--max-turns", "1",
                "--tools", "",
                "--setting-sources", "",
                "--disable-slash-commands",
            ]
        case .codex:
            return [
                "exec",
                "--skip-git-repo-check",
                // Writes no session file, so WPS's own generations never appear
                // in the Agent Chats provider's listings (`56 §2.5`).
                "--ephemeral",
                "-s", "read-only",
                "--json",
                "-m", modelID,
                // Read the prompt from stdin.
                "-",
            ]
        }
    }

    /// A probe is an ordinary generation — same arguments, tiny prompt — so the
    /// thing being tested is exactly the thing that will run (`56 §5`).
    static let probePrompt = "Reply with exactly: OK"

    static func probe(provider: FrontierProvider, modelID: String) -> [String] {
        generate(provider: provider, modelID: modelID)
    }

    static func authStatus(provider: FrontierProvider) -> [String] {
        switch provider {
        case .claudeCode: return ["auth", "status", "--json"]
        case .codex: return ["login", "status"]
        }
    }

    static func version() -> [String] { ["--version"] }

    /// Claude only — Codex account management stays out of scope (`56 §4.4`).
    static func signIn(email: String?) -> [String] {
        var arguments = ["auth", "login", "--claudeai"]
        if let email, !email.trimmingCharacters(in: .whitespaces).isEmpty {
            arguments += ["--email", email.trimmingCharacters(in: .whitespaces)]
        }
        return arguments
    }

    static func signOut() -> [String] { ["auth", "logout"] }

    /// The one environment variable WPS sets, and only for an account that has
    /// its own directory. The adopted default account passes nothing, so it uses
    /// whatever the CLI itself would (`56 §2.2`).
    static func environment(forConfigDirectory directory: String?) -> [String: String] {
        guard let directory, !directory.isEmpty else { return [:] }
        return ["CLAUDE_CONFIG_DIR": directory]
    }
}

// MARK: - Parsing

/// What a `claude auth status --json` / `codex login status` answered.
struct FrontierAuthStatus: Sendable, Hashable {
    var isSignedIn: Bool
    var email: String?
    var plan: String?

    /// `robert@example.com (Max)`, or the fallback the page shows instead.
    func describe(fallback: String) -> String {
        let name = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = (name?.isEmpty == false ? name! : fallback)
        if let plan = plan?.trimmingCharacters(in: .whitespacesAndNewlines),
           !plan.isEmpty
        {
            text += " (\(plan.capitalizedFirst))"
        }
        return text
    }
}

/// What one probe established about one model on one account (`56 §4.2`).
enum FrontierProbeVerdict: Sendable, Hashable {
    /// The model answered. Metadata is present only when the CLI reported it.
    case ready(contextWindow: Int?, maxOutputTokens: Int?)
    /// The CLI answered clearly that this account's plan cannot use this model —
    /// the 404/400 shapes measured in `56 §2.4`/`§2.5`. Carries the CLI's own
    /// words, never an invented sentence.
    case noAccess(String)
    /// Anything else: the binary would not run, the output did not parse, the
    /// request failed for a reason that is not about model access.
    case failed(String)
}

/// One completed generation, however the CLI phrased it.
enum FrontierGenerationOutcome: Sendable, Hashable {
    case success(text: String, contextWindow: Int?, maxOutputTokens: Int?)
    case noAccess(String)
    case failed(String)

    var verdict: FrontierProbeVerdict {
        switch self {
        case .success(_, let contextWindow, let maxOutputTokens):
            return .ready(contextWindow: contextWindow, maxOutputTokens: maxOutputTokens)
        case .noAccess(let reason): return .noAccess(reason)
        case .failed(let reason): return .failed(reason)
        }
    }
}

enum FrontierLLMParsing {
    /// HTTP statuses that mean "this account cannot use this model", as opposed
    /// to "the request went wrong". 401 is deliberately **not** here: it is a
    /// sign-in problem, which is a different row state and a different fix.
    static let noAccessStatuses: Set<Int> = [400, 403, 404]

    // MARK: Claude Code

    /// `claude -p --output-format json` prints exactly one JSON object
    /// (`56 §2.4`). Success carries `result` plus a `modelUsage` map whose entry
    /// for the requested model reports `contextWindow` and `maxOutputTokens`;
    /// failure carries `is_error: true`, an `api_error_status` and the CLI's own
    /// explanation in `result`.
    static func claudeOutcome(
        stdout: String, modelID: String
    ) -> FrontierGenerationOutcome {
        guard let object = firstJSONObject(in: stdout) else {
            return .failed(
                trimmedFailure(stdout) ?? "Claude Code returned no usable output.")
        }
        let message = (object["result"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if object["is_error"] as? Bool == true {
            let status = integer(object["api_error_status"])
            let reason = message.isEmpty
                ? "Claude Code reported an error." : message
            if let status, noAccessStatuses.contains(status) { return .noAccess(reason) }
            return .failed(reason)
        }
        guard !message.isEmpty else {
            return .failed("Claude Code returned an empty answer.")
        }
        // The exact requested model only. A settings-loading run also reports the
        // CLI's own internal helper model here, and adopting the wrong entry
        // would size a report's context from the wrong window.
        let usage = (object["modelUsage"] as? [String: Any])?[modelID] as? [String: Any]
        return .success(
            text: message,
            contextWindow: usage.flatMap { integer($0["contextWindow"]) },
            maxOutputTokens: usage.flatMap { integer($0["maxOutputTokens"]) })
    }

    /// `claude auth status --json`. Exits **non-zero** when signed out, so the
    /// caller must not treat a failed exit as an unparseable answer (`56 §2.1`).
    static func claudeAuthStatus(stdout: String) -> FrontierAuthStatus? {
        guard let object = firstJSONObject(in: stdout) else { return nil }
        let signedIn = object["loggedIn"] as? Bool ?? false
        return FrontierAuthStatus(
            isSignedIn: signedIn,
            email: signedIn ? object["email"] as? String : nil,
            plan: signedIn ? object["subscriptionType"] as? String : nil)
    }

    // MARK: Codex

    /// `codex exec --json` prints JSONL events (`56 §2.5`). The answer is the
    /// `agent_message` item; a failure arrives as an `error` event or
    /// `turn.failed`, whose message is itself frequently a **nested JSON
    /// document** — unwrapped here so the page shows the sentence a person can
    /// read rather than an escaped envelope.
    static func codexOutcome(stdout: String) -> FrontierGenerationOutcome {
        var answer: String?
        var failure: String?
        for line in stdout.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, let event = firstJSONObject(in: text) else { continue }
            let type = event["type"] as? String
            if type == "item.completed", let item = event["item"] as? [String: Any] {
                if item["type"] as? String == "agent_message",
                   let value = item["text"] as? String
                {
                    answer = value
                } else if item["type"] as? String == "error",
                          let message = item["message"] as? String
                {
                    // Metadata warnings arrive this way too, so an error *item*
                    // is only remembered — never returned while an answer may
                    // still follow.
                    failure = failure ?? unwrapCodexMessage(message)
                }
                continue
            }
            if type == "error", let message = event["message"] as? String {
                failure = unwrapCodexMessage(message)
                continue
            }
            if type == "turn.failed" {
                let message = (event["error"] as? [String: Any])?["message"] as? String
                failure = message.map(unwrapCodexMessage) ?? failure
            }
        }
        if let answer, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Codex reports no context window anywhere, so metadata is always nil
            // and the shipped constant stands (`56 §6.3`).
            return .success(text: answer, contextWindow: nil, maxOutputTokens: nil)
        }
        guard let failure else {
            return .failed(
                trimmedFailure(stdout) ?? "Codex returned no usable output.")
        }
        return isCodexModelRejection(failure) ? .noAccess(failure) : .failed(failure)
    }

    /// `codex login status` prints `Logged in using ChatGPT` and exits 0.
    ///
    /// The check is a **prefix**, not a substring: "Not logged in" contains
    /// "logged in", so a `contains` test reads a signed-out account as signed in.
    /// (Written that way first; a test caught it immediately.)
    static func codexAuthStatus(stdout: String, exitCode: Int32) -> FrontierAuthStatus {
        let line = stdout.split(whereSeparator: \.isNewline)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let signedIn = exitCode == 0 && line.lowercased().hasPrefix("logged in")
        // **No plan string.** Codex reports no plan tier, and the adopted
        // account's own label is already "ChatGPT" — filling this in rendered
        // the account column as "ChatGPT (ChatGPT)".
        return FrontierAuthStatus(isSignedIn: signedIn, email: nil, plan: nil)
    }

    /// A model rejection rather than a transport failure. Measured shape:
    /// "The 'gpt-nonexistent-9' model is not supported when using Codex with a
    /// ChatGPT account."
    static func isCodexModelRejection(_ message: String) -> Bool {
        let lowered = message.lowercased()
        guard lowered.contains("model") else { return false }
        return lowered.contains("not supported")
            || lowered.contains("not found")
            || lowered.contains("does not exist")
            || lowered.contains("access")
    }

    /// Codex wraps API failures as a JSON string inside the event's `message`.
    /// Two levels down (`error.message`) is the human sentence.
    static func unwrapCodexMessage(_ message: String) -> String {
        guard let object = firstJSONObject(in: message) else {
            return message.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let error = object["error"] as? [String: Any],
           let text = error["message"] as? String, !text.isEmpty
        {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let text = object["message"] as? String, !text.isEmpty {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Shared

    /// The last non-empty line of a non-zero exit's output — the CLI's own last
    /// word, which beats any sentence this shell could invent.
    static func trimmedFailure(_ output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline)
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let line else { return nil }
        let text = String(line).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    /// The same balanced-span scanner `AnalysisFilterContract` uses, for the same
    /// reason: a CLI may print a progress line before its JSON, and a `}` inside
    /// a quoted message must not close the span early.
    static func firstJSONObject(in response: String) -> [String: Any]? {
        let characters = Array(response)
        var index = 0
        while index < characters.count {
            guard characters[index] == "{" else {
                index += 1
                continue
            }
            var depth = 0
            var inString = false
            var escaped = false
            var scan = index
            while scan < characters.count {
                let character = characters[scan]
                if escaped {
                    escaped = false
                } else if character == "\\" && inString {
                    escaped = true
                } else if character == "\"" {
                    inString.toggle()
                } else if !inString {
                    if character == "{" { depth += 1 }
                    if character == "}" {
                        depth -= 1
                        if depth == 0 {
                            let span = String(characters[index...scan])
                            if let data = span.data(using: .utf8),
                               let object = try? JSONSerialization.jsonObject(with: data),
                               let dictionary = object as? [String: Any]
                            {
                                return dictionary
                            }
                            break
                        }
                    }
                }
                scan += 1
            }
            index += 1
        }
        return nil
    }
}

// MARK: - Measurement

/// Sizing a generation without a tokenizer (`56 §6.3`).
///
/// Neither CLI exposes a token-count endpoint, and neither needs to: the report
/// stage only has to decide **how many pieces the input takes**, and an estimate
/// that errs high can only split earlier than necessary. Erring *low* would
/// overflow the window, so every constant here leans the safe way.
enum FrontierMeasurement {
    /// Characters per token. English averages roughly four; three is a
    /// deliberate ~33 % over-estimate of the token count.
    static let charactersPerToken = 3

    /// The frontier stack's own measurement type rather than
    /// `LocalLLMMeasurement`. Identical in shape, deliberately unrelated in
    /// dependency: nothing here should need the local MLX client, which is what
    /// keeps this file compilable into the test bundle on its own.
    struct Result: Sendable, Hashable {
        let inputTokens: Int
        let contextWindow: Int
    }

    static func estimatedTokens(characters: Int) -> Int {
        guard characters > 0 else { return 0 }
        return (characters + charactersPerToken - 1) / charactersPerToken
    }

    static func estimatedInputTokens(prompt: String, content: String) -> Int {
        estimatedTokens(characters: prompt.count + content.count + 2)
    }

    /// Probed metadata beats the shipped candidate beats the floor.
    static func contextWindow(
        provider: FrontierProvider, modelID: String, probed: Int?
    ) -> Int {
        if let probed, probed > 0 { return probed }
        if let candidate = FrontierLLMCandidates.candidate(
            provider: provider, modelID: modelID)
        {
            return candidate.assumedContextWindow
        }
        return FrontierLLMCandidates.fallbackContextWindow
    }
}

// MARK: - Page strings

/// Everything the Frontier Models page says, pure so the wording is pinned by
/// tests rather than by reading view code (`56 §5`).
enum FrontierLLMMessages {
    static let probeCostNote =
        "Testing a model sends one short request and spends a small amount of "
        + "that account's plan usage."

    static let noDefault =
        "No Frontier model is designated. Analyses set to Frontier will report "
        + "that it is unavailable."

    static let signOutWarning =
        "Signing out affects the Claude Code command line itself, not just WPS."

    static func stateText(_ verdict: FrontierProbeVerdict?) -> String {
        guard let verdict else { return "Untested" }
        switch verdict {
        case .ready: return "Ready"
        case .noAccess(let reason): return "No access — \(reason)"
        case .failed(let reason): return "Failed — \(reason)"
        }
    }

    static func defaultPrefixed(_ name: String, isDefault: Bool) -> String {
        isDefault ? "Default — \(name)" : name
    }

    static func summary(
        versions: [FrontierProvider: String], defaultDescription: String?
    ) -> String {
        var parts = FrontierProvider.allCases.map { provider -> String in
            versions[provider].map { "\(provider.displayName) \($0)" }
                ?? "\(provider.displayName) not installed"
        }
        parts.append("Default: \(defaultDescription ?? "none")")
        return parts.joined(separator: " · ")
    }

    /// `Fable 5 · Claude Code · robert@example.com (Max)`
    static func choiceDescription(
        modelName: String, provider: FrontierProvider, account: String
    ) -> String {
        "\(modelName) · \(provider.displayName) · \(account)"
    }
}

// MARK: - Notifications

/// Posted when the **default model of either group** changes, so the Analysis
/// runner can drop the report caches that model wrote (`56 §7.6`).
///
/// The `DetectionNotifications` shape, and posted through a `@MainActor` helper
/// for the same reason: `NotificationCenter` delivers on the *posting* thread,
/// and every observer here is `@MainActor` (ADR-0121).
enum FrontierLLMNotifications {
    static let defaultChoiceDidChange =
        Notification.Name("org.wps.frontier.defaultChoiceDidChange")

    @MainActor
    static func postDefaultChoiceDidChange() {
        NotificationCenter.default.post(name: defaultChoiceDidChange, object: nil)
    }
}

private extension String {
    var capitalizedFirst: String {
        guard let first else { return self }
        return String(first).uppercased() + dropFirst()
    }
}
