import Foundation
import WPSKit

/// The frontier half of the shell's LLM stack (`56 §6`): it hands a prompt and
/// content to an installed CLI agent and returns text.
///
/// Deliberately unlike `LocalLLMService` in one respect — there is **no resident
/// helper and no idle timer**. Every call is one short-lived process, because
/// each CLI manages its own daemons, caches and prompt caching far better than a
/// shell could from outside. And unlike the local stack it touches **no Python
/// environment at all**: both CLIs are self-contained native binaries (`56 §2.8`).

// MARK: - The process seam

struct FrontierProcessResult: Sendable, Hashable {
    var exitCode: Int32
    var standardOutput: String
    var standardError: String

    /// What to show when a run failed and produced no parseable answer: the
    /// CLI's own last word, never a sentence this shell invented.
    var failureText: String {
        FrontierLLMParsing.trimmedFailure(standardError)
            ?? FrontierLLMParsing.trimmedFailure(standardOutput)
            ?? "exit code \(exitCode)"
    }
}

/// Running one CLI invocation. A protocol so the service's whole orchestration —
/// scanning, probing, generating, the failure paths — is testable without the
/// real binaries, the `LocalLLMGenerating` shape.
protocol FrontierProcessRunning: Sendable {
    func run(
        executable: String, arguments: [String], environment: [String: String],
        workingDirectory: String?, input: String?, timeout: TimeInterval
    ) async throws -> FrontierProcessResult
}

// MARK: - The service

actor FrontierLLMService {
    /// Status calls are sub-second; a generation over a large kept set is not, so
    /// it gets a genuinely long ceiling. Both exist so a wedged CLI cannot hang a
    /// report forever.
    static let statusTimeout: TimeInterval = 30
    static let generationTimeout: TimeInterval = 900
    /// Matches the local stack's chat-template headroom.
    static let headroomTokens = 128

    /// Every WPS-spawned CLI runs here rather than in a real project directory.
    ///
    /// `claude -p` has no `--ephemeral`, so its runs land in
    /// `~/.claude/projects/<cwd-slug>/` — which plan 52's Agent Chats provider
    /// browses. A fixed working directory makes every one of them group under a
    /// single recognizable slug instead of scattering through the owner's real
    /// projects (`56 §2.9`).
    static var defaultWorkDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/WPS2/FrontierLLM/work", isDirectory: true)
    }

    private let registry: FrontierLLMRegistry
    private let runner: any FrontierProcessRunning
    private let workDirectory: URL
    private let home: String

    init(
        registry: FrontierLLMRegistry,
        runner: (any FrontierProcessRunning)? = nil,
        workDirectory: URL = FrontierLLMService.defaultWorkDirectory,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.registry = registry
        self.runner = runner ?? FrontierProcessRunner()
        self.workDirectory = workDirectory
        self.home = home
    }

    // MARK: - Scanning

    /// Detects both CLIs and reads their authentication state (`56 §5`).
    ///
    /// **Spends no tokens** (D5): everything here is a file-existence check or a
    /// sub-second status subcommand. That is why it can run on every page load.
    func scan() async {
        for provider in FrontierProvider.allCases {
            guard let path = locateBinary(provider) else {
                await registry.setProviderStatus(
                    FrontierProviderStatus(provider: provider, binaryPath: nil, version: nil))
                continue
            }
            let version = try? await runner.run(
                executable: path, arguments: FrontierLLMCommand.version(),
                environment: [:], workingDirectory: nil, input: nil,
                timeout: Self.statusTimeout)
            await registry.setProviderStatus(
                FrontierProviderStatus(
                    provider: provider, binaryPath: path,
                    version: version.flatMap {
                        FrontierCLIDiscovery.version(fromVersionOutput: $0.standardOutput)
                    }))
            if provider == .codex {
                await registry.setConfiguredModels(configuredCodexModels(), for: provider)
            }
            for account in await registry.accounts(for: provider) {
                await registry.setAuthStatus(
                    await authStatus(provider: provider, path: path, account: account),
                    forAccount: account.id)
            }
        }
    }

    /// Signs one account out through the CLI's own `auth logout`, then re-reads
    /// its state. WPS holds no credential to discard, so this **is** the whole
    /// operation — which is also why it reaches outside WPS and the page warns
    /// before calling it.
    func signOut(accountID: String) async {
        guard let account = await registry.account(id: accountID),
              account.provider == .claudeCode,
              let path = await resolvedBinaryPath(for: account.provider)
        else { return }
        _ = try? await runner.run(
            executable: path, arguments: FrontierLLMCommand.signOut(),
            environment: FrontierLLMCommand.environment(
                forConfigDirectory: account.configDirectory),
            workingDirectory: nil, input: nil, timeout: Self.statusTimeout)
        await registry.clearVerdicts(forAccount: accountID)
        await refreshAuth(accountID: accountID)
    }

    /// Re-reads one account's authentication state, after a sign-in or sign-out.
    func refreshAuth(accountID: String) async {
        guard let account = await registry.account(id: accountID),
              let path = await resolvedBinaryPath(for: account.provider)
        else { return }
        await registry.setAuthStatus(
            await authStatus(provider: account.provider, path: path, account: account),
            forAccount: accountID)
    }

    private func authStatus(
        provider: FrontierProvider, path: String, account: FrontierAccount
    ) async -> FrontierAuthStatus? {
        let result = try? await runner.run(
            executable: path, arguments: FrontierLLMCommand.authStatus(provider: provider),
            environment: FrontierLLMCommand.environment(
                forConfigDirectory: account.configDirectory),
            workingDirectory: nil, input: nil, timeout: Self.statusTimeout)
        guard let result else { return nil }
        switch provider {
        case .claudeCode:
            // Signed out exits **non-zero** while still printing usable JSON, so
            // the exit code must not gate the parse (`56 §2.1`).
            return FrontierLLMParsing.claudeAuthStatus(stdout: result.standardOutput)
        case .codex:
            return FrontierLLMParsing.codexAuthStatus(
                stdout: result.standardOutput + result.standardError,
                exitCode: result.exitCode)
        }
    }

    private func locateBinary(_ provider: FrontierProvider) -> String? {
        FrontierCLIDiscovery.candidatePaths(for: provider, home: home)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The CLI's path, **located on demand** when no scan has cached one.
    ///
    /// Readiness must never depend on the Frontier Models page having been
    /// opened. `LocalLLMService` answers `isVenvReady` and `isModelDownloaded`
    /// from the filesystem on every call, so it is correct in a session where no
    /// notebook was ever shown — this is the same rule, and forgetting it is
    /// what made a freshly launched app report "Claude Code is not installed"
    /// while the page (which had scanned) showed the model Ready (`56 §18`).
    ///
    /// Cheap enough to redo: one `isExecutableFile` per candidate directory. A
    /// scan additionally learns versions and sign-in state, which readiness does
    /// not need.
    private func resolvedBinaryPath(for provider: FrontierProvider) async -> String? {
        if let cached = await registry.binaryPath(for: provider) { return cached }
        guard let path = locateBinary(provider) else { return nil }
        await registry.setProviderStatus(
            FrontierProviderStatus(provider: provider, binaryPath: path, version: nil))
        return path
    }

    private func configuredCodexModels() -> [String] {
        let url = URL(filePath: home)
            .appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let model = FrontierLLMCandidates.configuredCodexModel(fromConfigTOML: text)
        else { return [] }
        return [model]
    }

    // MARK: - Probing

    /// One short generation through exactly the arguments a real report would
    /// use, so what is tested is what will run (`56 §5`). Spends plan usage.
    func probe(_ choice: FrontierModelChoice) async -> FrontierProbeVerdict {
        let verdict: FrontierProbeVerdict
        do {
            verdict = try await invoke(
                choice: choice, prompt: FrontierLLMCommand.probePrompt, content: "",
                timeout: Self.statusTimeout * 4
            ).verdict
        } catch {
            verdict = .failed(error.localizedDescription)
        }
        await registry.recordVerdict(verdict, for: choice)
        return verdict
    }

    // MARK: - Generation

    /// Readiness, answered rather than thrown — the `AnalysisLocalLLMInference`
    /// stance (`56 §6.4`).
    func isReady() async -> Bool { await unavailableReason() == nil }

    /// nil when a generation would work. Every string names the Frontier Models
    /// page, the way the local ones name LLM Settings.
    func unavailableReason() async -> String? {
        guard let choice = await registry.defaultChoice() else {
            return "No Frontier model is designated on the LLM Settings object's "
                + "Frontier Models page."
        }
        guard await resolvedBinaryPath(for: choice.provider) != nil else {
            return "\(choice.provider.displayName) is not installed."
        }
        guard let account = await registry.account(id: choice.accountID) else {
            return "The Frontier model's account is no longer configured."
        }
        if let auth = await registry.authStatus(forAccount: account.id), !auth.isSignedIn {
            return "\(choice.provider.displayName) is signed out for \(account.label)."
        }
        return nil
    }

    /// The model id the caption and the Last report row show.
    func modelID() async -> String? { await registry.defaultChoice()?.modelID }

    func generate(
        prompt: String, content: String, maxOutputTokens: Int
    ) async throws -> String {
        let choice = try await usableDefaultChoice()
        // `maxOutputTokens` is deliberately **not** forwarded. Neither CLI can
        // enforce an output cap usefully: Claude's environment variable turns an
        // over-long answer into a hard API error instead of truncating it, and
        // Codex's config override is ignored outright (both measured, `56 §2.6`).
        // Passing it would therefore either break long reports or do nothing —
        // and plan 55's owner decision 4 says the report's length is not
        // framework-limited anyway.
        let outcome = try await invoke(
            choice: choice, prompt: prompt, content: content,
            timeout: Self.generationTimeout)
        switch outcome {
        case .success(let text, _, _):
            return text
        case .noAccess(let reason), .failed(let reason):
            throw ProviderError.operationFailed(reason)
        }
    }

    /// Sizing without a tokenizer (`56 §6.3`). The estimate errs high, so it can
    /// only split input earlier than strictly necessary — never overflow.
    func measure(
        prompt: String, content: String
    ) async throws -> FrontierMeasurement.Result {
        let choice = try await usableDefaultChoice()
        return FrontierMeasurement.Result(
            inputTokens: FrontierMeasurement.estimatedInputTokens(
                prompt: prompt, content: content),
            contextWindow: await contextWindow(for: choice))
    }

    /// The same contract `LocalLLMService.partition` has: one element back means
    /// it already fits. No measuring calls — the estimate is pure arithmetic.
    func partition(
        prompt: String, content: String, outputBudget: Int
    ) async throws -> [String] {
        let choice = try await usableDefaultChoice()
        let window = await contextWindow(for: choice)
        let reserve = outputBudget + Self.headroomTokens
        guard window > reserve else {
            throw ProviderError.operationFailed(
                "The Frontier model has too little context to answer this question.")
        }
        let inputTokens = FrontierMeasurement.estimatedInputTokens(
            prompt: prompt, content: content)
        if inputTokens + reserve <= window { return [content] }
        let promptTokens = FrontierMeasurement.estimatedTokens(characters: prompt.count)
        let available = window - reserve - promptTokens
        guard available > 0 else {
            throw ProviderError.operationFailed(
                "The Frontier model has too little context to answer this question.")
        }
        return Self.split(
            content,
            maximumCharacters: max(1_024, available * FrontierMeasurement.charactersPerToken))
    }

    private func contextWindow(for choice: FrontierModelChoice) async -> Int {
        var probed: Int?
        if case .ready(let contextWindow, _) = await registry.verdict(for: choice) {
            probed = contextWindow
        }
        return FrontierMeasurement.contextWindow(
            provider: choice.provider, modelID: choice.modelID, probed: probed)
    }

    private func usableDefaultChoice() async throws -> FrontierModelChoice {
        if let reason = await unavailableReason() {
            throw ProviderError.operationFailed(reason)
        }
        guard let choice = await registry.defaultChoice() else {
            throw ProviderError.operationFailed("No Frontier model is designated.")
        }
        return choice
    }

    /// One CLI invocation, from argv to parsed outcome.
    private func invoke(
        choice: FrontierModelChoice, prompt: String, content: String, timeout: TimeInterval
    ) async throws -> FrontierGenerationOutcome {
        guard let path = await resolvedBinaryPath(for: choice.provider) else {
            throw ProviderError.operationFailed(
                FrontierCLIDiscovery.notFoundMessage(for: choice.provider))
        }
        let account = await registry.account(id: choice.accountID)
        try? FileManager.default.createDirectory(
            at: workDirectory, withIntermediateDirectories: true)
        let result = try await runner.run(
            executable: path,
            arguments: FrontierLLMCommand.generate(
                provider: choice.provider, modelID: choice.modelID),
            environment: FrontierLLMCommand.environment(
                forConfigDirectory: account?.configDirectory),
            workingDirectory: workDirectory.path,
            input: FrontierLLMCommand.input(prompt: prompt, content: content),
            timeout: timeout)
        switch choice.provider {
        case .claudeCode:
            let outcome = FrontierLLMParsing.claudeOutcome(
                stdout: result.standardOutput, modelID: choice.modelID)
            // A non-zero exit with no parseable JSON is a launch or crash
            // failure, and the CLI's own stderr says more than we could.
            if case .failed = outcome, result.exitCode != 0 {
                return .failed(result.failureText)
            }
            return outcome
        case .codex:
            let outcome = FrontierLLMParsing.codexOutcome(stdout: result.standardOutput)
            if case .failed = outcome, result.exitCode != 0 {
                return .failed(result.failureText)
            }
            return outcome
        }
    }

    /// Line-boundary splitting, the `LocalLLMService.splitOversize` shape.
    static func split(_ source: String, maximumCharacters: Int) -> [String] {
        guard source.count > maximumCharacters, maximumCharacters > 0 else { return [source] }
        var result: [String] = []
        var remaining = source[...]
        while remaining.count > maximumCharacters {
            let offset = remaining.index(remaining.startIndex, offsetBy: maximumCharacters)
            let boundary = remaining[..<offset].lastIndex(of: "\n") ?? offset
            // A single line longer than the budget would otherwise loop forever.
            let cut = boundary == remaining.startIndex ? offset : boundary
            result.append(String(remaining[..<cut]))
            remaining = remaining[cut...]
        }
        if !remaining.isEmpty { result.append(String(remaining)) }
        return result
    }
}

// MARK: - The real runner

/// One `Process` invocation, drained safely and cancelled properly.
///
/// Both pipes are drained **concurrently while the child runs** — the deadlock
/// `LocalLLMEnvironment.run` documents, one level worse here because stdout and
/// stderr are kept separate (the CLI's JSON must not be interleaved with its
/// progress chatter).
struct FrontierProcessRunner: FrontierProcessRunning {
    func run(
        executable: String, arguments: [String], environment: [String: String],
        workingDirectory: String?, input: String?, timeout: TimeInterval
    ) async throws -> FrontierProcessResult {
        let box = FrontierProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = URL(filePath: executable)
                process.arguments = arguments
                var childEnvironment = ProcessInfo.processInfo.environment
                environment.forEach { childEnvironment[$0.key] = $0.value }
                process.environment = childEnvironment
                if let workingDirectory {
                    process.currentDirectoryURL = URL(filePath: workingDirectory)
                }

                let outputPipe = Pipe()
                let errorPipe = Pipe()
                let standardInput = Pipe()
                process.standardOutput = outputPipe
                process.standardError = errorPipe
                process.standardInput = standardInput

                let collected = FrontierOutputCollector()
                outputPipe.fileHandleForReading.readabilityHandler = { handle in
                    collected.appendOutput(handle.availableData)
                }
                errorPipe.fileHandleForReading.readabilityHandler = { handle in
                    collected.appendError(handle.availableData)
                }

                process.terminationHandler = { finished in
                    outputPipe.fileHandleForReading.readabilityHandler = nil
                    errorPipe.fileHandleForReading.readabilityHandler = nil
                    collected.appendOutput(
                        (try? outputPipe.fileHandleForReading.readToEnd()) ?? Data())
                    collected.appendError(
                        (try? errorPipe.fileHandleForReading.readToEnd()) ?? Data())
                    box.finishWatchdog()
                    guard box.claimCompletion() else { return }
                    let timedOut = box.didTimeOut
                    continuation.resume(
                        returning: FrontierProcessResult(
                            exitCode: finished.terminationStatus,
                            standardOutput: collected.output,
                            standardError: timedOut
                                ? collected.error
                                    + "\nThe command did not finish within \(Int(timeout)) seconds."
                                : collected.error))
                }

                do {
                    try process.run()
                } catch {
                    outputPipe.fileHandleForReading.readabilityHandler = nil
                    errorPipe.fileHandleForReading.readabilityHandler = nil
                    process.terminationHandler = nil
                    guard box.claimCompletion() else { return }
                    continuation.resume(
                        throwing: ProviderError.operationFailed(
                            "Could not launch \(executable): \(error.localizedDescription)"))
                    return
                }
                box.install(process, timeout: timeout)

                // Written off the calling thread: a large report's content can
                // exceed the pipe buffer, and the child only drains it once it
                // starts reading.
                DispatchQueue.global(qos: .userInitiated).async {
                    if let input, let data = input.data(using: .utf8) {
                        try? standardInput.fileHandleForWriting.write(contentsOf: data)
                    }
                    try? standardInput.fileHandleForWriting.close()
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// Holds the running child so cancellation and the timeout can reach it, and
/// makes "who resumes the continuation" a single decision.
private final class FrontierProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var completed = false
    private var timedOut = false
    private var watchdog: DispatchWorkItem?

    func install(_ process: Process, timeout: TimeInterval) {
        lock.lock()
        let alreadyCancelled = cancelled
        self.process = process
        let item = DispatchWorkItem { [weak self] in self?.fireTimeout() }
        watchdog = item
        lock.unlock()
        if alreadyCancelled {
            if process.isRunning { process.terminate() }
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: item)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        watchdog?.cancel()
        lock.unlock()
        if running?.isRunning == true { running?.terminate() }
    }

    private func fireTimeout() {
        lock.lock()
        timedOut = true
        let running = process
        lock.unlock()
        if running?.isRunning == true { running?.terminate() }
    }

    func finishWatchdog() {
        lock.lock()
        watchdog?.cancel()
        watchdog = nil
        lock.unlock()
    }

    /// True exactly once, for whichever path gets there first.
    func claimCompletion() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }
}

private final class FrontierOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var outputData = Data()
    private var errorData = Data()

    func appendOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        outputData.append(data)
        lock.unlock()
    }

    func appendError(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        errorData.append(data)
        lock.unlock()
    }

    var output: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: outputData, as: UTF8.self)
    }

    var error: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: errorData, as: UTF8.self)
    }
}

// MARK: - Sign-in

/// Drives `claude auth login --claudeai` for one account (`56 §2.3`).
///
/// Validated headless: the CLI opens the browser itself, prints the URL as a
/// fallback, and then waits on **stdin** for a pasted code. So the sheet needs
/// exactly three things — show what the CLI printed, forward a pasted code, and
/// report the exit. WPS never sees a credential; the CLI writes its own.
@MainActor
final class FrontierSignInSession {
    private let executable: String
    private let configDirectory: String?
    private let email: String?
    private var process: Process?
    private var input: Pipe?
    private let collector = FrontierOutputCollector()

    /// Called on the main actor whenever the CLI has printed something.
    var onOutput: ((String) -> Void)?
    /// Called once, with the exit code.
    var onFinish: ((Int32) -> Void)?

    init(executable: String, configDirectory: String?, email: String?) {
        self.executable = executable
        self.configDirectory = configDirectory
        self.email = email
    }

    func start() throws {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = FrontierLLMCommand.signIn(email: email)
        var environment = ProcessInfo.processInfo.environment
        FrontierLLMCommand.environment(forConfigDirectory: configDirectory)
            .forEach { environment[$0.key] = $0.value }
        process.environment = environment

        let output = Pipe()
        let standardInput = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = standardInput
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.collector.appendOutput(data)
            let text = self?.collector.output ?? ""
            Task { @MainActor [weak self] in self?.onOutput?(text) }
        }
        process.terminationHandler = { [weak self] finished in
            output.fileHandleForReading.readabilityHandler = nil
            let status = finished.terminationStatus
            Task { @MainActor [weak self] in
                self?.process = nil
                self?.input = nil
                self?.onFinish?(status)
            }
        }
        try process.run()
        self.process = process
        self.input = standardInput
    }

    /// Forwards the code the owner pasted, which is what the CLI's
    /// `Paste code here if prompted >` prompt is waiting for.
    func submit(_ code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let input else { return }
        try? input.fileHandleForWriting.write(contentsOf: Data((trimmed + "\n").utf8))
    }

    func cancel() {
        if process?.isRunning == true { process?.terminate() }
        process = nil
        input = nil
    }

    var isRunning: Bool { process?.isRunning == true }
}
