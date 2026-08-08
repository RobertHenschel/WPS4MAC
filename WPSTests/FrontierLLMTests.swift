import Foundation
import XCTest
@testable import WPSKit

/// Frontier Models (`56-frontier-models.md`): the spawn contract, the CLI output
/// parsers, the registry's account and default rules, the service's
/// orchestration, and the per-stage model routing the Analysis object gained.
///
/// **Every CLI fixture in this file is a real measured output** captured from
/// `claude` 2.1.210 and `codex-cli` 0.144.1 on 2026-08-08 (`56 §2`), trimmed of
/// irrelevant keys but never reshaped. Parsing tests written against invented
/// JSON would prove nothing about either tool.

// MARK: - Fixtures

private enum CLIFixture {
    /// `claude -p --model claude-haiku-4-5-20251001 --output-format json …`
    static let claudeSuccess = """
        {"type":"result","subtype":"success","is_error":false,"api_error_status":null,\
        "duration_ms":1959,"num_turns":1,"result":"OK","stop_reason":"end_turn",\
        "session_id":"81eb153e-cdce-4fb9-8602-6993934d19ee","total_cost_usd":0.014913,\
        "modelUsage":{"claude-haiku-4-5-20251001":{"inputTokens":531,"outputTokens":108,\
        "costUSD":0.014913,"contextWindow":200000,"maxOutputTokens":32000}}}
        """

    /// The same call with `--model fable`, which reports the **full** id back and
    /// a 1,000,000-token window — the measurement the whole length policy rests on.
    static let claudeFableSuccess = """
        {"type":"result","subtype":"success","is_error":false,"api_error_status":null,\
        "result":"OK","stop_reason":"end_turn",\
        "modelUsage":{"claude-haiku-4-5-20251001":{"inputTokens":521,"outputTokens":12,\
        "contextWindow":200000,"maxOutputTokens":32000},\
        "claude-fable-5":{"inputTokens":2,"outputTokens":4,\
        "contextWindow":1000000,"maxOutputTokens":64000}}}
        """

    /// `--model claude-nonexistent-9`: a clean, parseable rejection.
    static let claudeNoAccess = """
        {"type":"result","subtype":"success","is_error":true,"api_error_status":404,\
        "duration_ms":789,"num_turns":1,\
        "result":"There's an issue with the selected model (claude-nonexistent-9). \
        It may not exist or you may not have access to it.",\
        "stop_reason":"stop_sequence","total_cost_usd":0,"modelUsage":{}}
        """

    static let claudeSignedIn = """
        {"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty",\
        "email":"henschel.robert@gmail.com","orgId":"aaa4ef71-fdbf-4ad3-8d2a-6f8b87eb77d9",\
        "orgName":"henschel.robert@gmail.com's Organization","subscriptionType":"max"}
        """

    /// A fresh `CLAUDE_CONFIG_DIR` — the account-isolation measurement.
    static let claudeSignedOut = """
        {"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}
        """

    static let codexSuccess = """
        {"type":"thread.started","thread_id":"019fe0b3-4adb-7b73-8d20-d6e419b15549"}
        {"type":"turn.started"}
        {"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"OK"}}
        {"type":"turn.completed","usage":{"input_tokens":13026,"cached_input_tokens":8960,\
        "output_tokens":5,"reasoning_output_tokens":0}}
        """

    /// `-m gpt-nonexistent-9`: note the metadata warning *item* arrives first and
    /// the real failure is a **nested JSON document** inside `message`.
    static let codexNoAccess = """
        {"type":"thread.started","thread_id":"019fe0b3-6c9b-7a21-98d9-ecbada6cd849"}
        {"type":"item.completed","item":{"id":"item_0","type":"error","message":\
        "Model metadata for `gpt-nonexistent-9` not found. Defaulting to fallback metadata; \
        this can degrade performance and cause issues."}}
        {"type":"turn.started"}
        {"type":"error","message":"{\\"type\\":\\"error\\",\\"status\\":400,\\"error\\":\
        {\\"type\\":\\"invalid_request_error\\",\\"message\\":\\"The 'gpt-nonexistent-9' model \
        is not supported when using Codex with a ChatGPT account.\\"}}"}
        {"type":"turn.failed","error":{"message":"{\\"type\\":\\"error\\",\\"status\\":400,\
        \\"error\\":{\\"type\\":\\"invalid_request_error\\",\\"message\\":\\"The \
        'gpt-nonexistent-9' model is not supported when using Codex with a ChatGPT \
        account.\\"}}"}}
        """
}

// MARK: - The spawn contract

/// **The safety suite.** This plan's promise is that the CLIs are used as model
/// gateways and never as agents; these tests are what make that promise
/// checkable rather than merely intended (`56 §6.1`).
final class FrontierCommandTests: XCTestCase {
    /// `--bare` disables OAuth in favour of `ANTHROPIC_API_KEY`, so it would
    /// break the only authentication a subscription account has (`56 §2.7`).
    /// It looks like exactly the flag someone would reach for later.
    func testNoArgumentVectorEverUsesBareOrADangerousFlag() {
        var vectors: [[String]] = [
            FrontierLLMCommand.version(),
            FrontierLLMCommand.signOut(),
            FrontierLLMCommand.signIn(email: nil),
            FrontierLLMCommand.signIn(email: "someone@example.com"),
        ]
        for provider in FrontierProvider.allCases {
            vectors.append(FrontierLLMCommand.generate(provider: provider, modelID: "m"))
            vectors.append(FrontierLLMCommand.probe(provider: provider, modelID: "m"))
            vectors.append(FrontierLLMCommand.authStatus(provider: provider))
        }
        for vector in vectors {
            XCTAssertFalse(vector.contains("--bare"), "\(vector)")
            XCTAssertFalse(
                vector.contains { $0.hasPrefix("--dangerously") }, "\(vector)")
        }
    }

    /// Tools off, one turn, and no user settings, hooks, plugins, `CLAUDE.md` or
    /// skills loaded into a WPS generation.
    func testTheClaudeGenerationIsToolLessAndSettingIsolated() {
        let vector = FrontierLLMCommand.generate(
            provider: .claudeCode, modelID: "claude-fable-5")
        XCTAssertEqual(
            vector,
            [
                "-p", "--model", "claude-fable-5", "--output-format", "json",
                "--max-turns", "1", "--tools", "", "--setting-sources", "",
                "--disable-slash-commands",
            ])
    }

    /// Read-only sandbox, no approvals, and `--ephemeral` so WPS's own runs never
    /// appear in the Agent Chats provider's Codex listings (`56 §2.5`).
    func testTheCodexGenerationIsSandboxedAndEphemeral() {
        let vector = FrontierLLMCommand.generate(provider: .codex, modelID: "gpt-5.6-sol")
        XCTAssertEqual(
            vector,
            [
                "exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only",
                "--json", "-m", "gpt-5.6-sol", "-",
            ])
    }

    /// A probe must be the same call a report makes, or testing a row proves
    /// something about a configuration nothing else uses.
    func testAProbeUsesExactlyTheGenerationArguments() {
        for provider in FrontierProvider.allCases {
            XCTAssertEqual(
                FrontierLLMCommand.probe(provider: provider, modelID: "m"),
                FrontierLLMCommand.generate(provider: provider, modelID: "m"))
        }
    }

    /// The adopted account passes nothing, so it uses the CLI's own login (D3);
    /// only a WPS-created account redirects the config directory.
    func testTheConfigDirectoryIsSetOnlyForAnAccountThatHasOne() {
        XCTAssertEqual(FrontierLLMCommand.environment(forConfigDirectory: nil), [:])
        XCTAssertEqual(FrontierLLMCommand.environment(forConfigDirectory: ""), [:])
        XCTAssertEqual(
            FrontierLLMCommand.environment(forConfigDirectory: "/tmp/acct"),
            ["CLAUDE_CONFIG_DIR": "/tmp/acct"])
    }

    func testTheSignInFlowIsSubscriptionAuthAndCanPreFillAnEmail() {
        XCTAssertEqual(
            FrontierLLMCommand.signIn(email: nil), ["auth", "login", "--claudeai"])
        XCTAssertEqual(
            FrontierLLMCommand.signIn(email: "  a@b.c  "),
            ["auth", "login", "--claudeai", "--email", "a@b.c"])
        XCTAssertEqual(
            FrontierLLMCommand.signIn(email: "   "), ["auth", "login", "--claudeai"])
    }

    func testPromptAndContentAreJoinedForStdin() {
        XCTAssertEqual(FrontierLLMCommand.input(prompt: "P", content: ""), "P")
        XCTAssertEqual(FrontierLLMCommand.input(prompt: "P", content: "C"), "P\n\nC")
    }
}

// MARK: - Parsing

final class FrontierParsingTests: XCTestCase {
    func testAClaudeSuccessYieldsTheAnswerAndItsWindow() {
        let outcome = FrontierLLMParsing.claudeOutcome(
            stdout: CLIFixture.claudeSuccess, modelID: "claude-haiku-4-5-20251001")
        guard case .success(let text, let window, let maxOutput) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
        XCTAssertEqual(text, "OK")
        XCTAssertEqual(window, 200_000)
        XCTAssertEqual(maxOutput, 32_000)
    }

    /// Only the **requested** model's entry. A run that loads the owner's
    /// settings also reports the CLI's own internal helper model here, and
    /// adopting that entry would size a report from a 200k window while the
    /// model actually has 1M.
    func testOnlyTheRequestedModelsUsageEntryIsRead() {
        guard case .success(_, let window, let maxOutput) =
            FrontierLLMParsing.claudeOutcome(
                stdout: CLIFixture.claudeFableSuccess, modelID: "claude-fable-5")
        else { return XCTFail("expected success") }
        XCTAssertEqual(window, 1_000_000)
        XCTAssertEqual(maxOutput, 64_000)

        // A model that is not in the map at all still succeeds — it simply has
        // no metadata, and the shipped constant stands.
        guard case .success(_, let missing, _) = FrontierLLMParsing.claudeOutcome(
            stdout: CLIFixture.claudeFableSuccess, modelID: "claude-opus-5")
        else { return XCTFail("expected success") }
        XCTAssertNil(missing)
    }

    func testAClaude404IsNoAccessCarryingTheCLIsOwnWords() {
        let outcome = FrontierLLMParsing.claudeOutcome(
            stdout: CLIFixture.claudeNoAccess, modelID: "claude-nonexistent-9")
        guard case .noAccess(let reason) = outcome else {
            return XCTFail("expected noAccess, got \(outcome)")
        }
        XCTAssertTrue(reason.contains("may not have access to it"), reason)
    }

    /// 401 is a sign-out, not a plan limitation — a different row state with a
    /// different fix, so it must not read as "no access".
    func testAnAuthenticationErrorIsAFailureNotAPlanLimitation() {
        let json = """
            {"is_error":true,"api_error_status":401,"result":"Authentication failed."}
            """
        guard case .failed = FrontierLLMParsing.claudeOutcome(stdout: json, modelID: "m")
        else { return XCTFail("401 must not read as noAccess") }
    }

    func testGarbageOutputFailsRatherThanCrashing() {
        for text in ["", "not json at all", "{", "{\"broken\": "] {
            guard case .failed = FrontierLLMParsing.claudeOutcome(
                stdout: text, modelID: "m")
            else { return XCTFail("expected failure for \(text.debugDescription)") }
            guard case .failed = FrontierLLMParsing.codexOutcome(stdout: text)
            else { return XCTFail("expected failure for \(text.debugDescription)") }
        }
    }

    func testACodexAgentMessageIsTheAnswer() {
        guard case .success(let text, let window, _) =
            FrontierLLMParsing.codexOutcome(stdout: CLIFixture.codexSuccess)
        else { return XCTFail("expected success") }
        XCTAssertEqual(text, "OK")
        // Codex reports no context window anywhere, so the shipped constant is
        // always what sizes a generation on it.
        XCTAssertNil(window)
    }

    /// The nested JSON envelope is unwrapped to the sentence a person can read.
    func testACodexModelRejectionIsNoAccessWithTheUnwrappedMessage() {
        let outcome = FrontierLLMParsing.codexOutcome(stdout: CLIFixture.codexNoAccess)
        guard case .noAccess(let reason) = outcome else {
            return XCTFail("expected noAccess, got \(outcome)")
        }
        XCTAssertEqual(
            reason,
            "The 'gpt-nonexistent-9' model is not supported when using Codex with a "
                + "ChatGPT account.")
        XCTAssertFalse(reason.contains("\\"), "the JSON envelope leaked through")
    }

    /// The metadata warning arrives as an error *item* before the answer, so an
    /// error item must never pre-empt a successful turn.
    func testAMetadataWarningBeforeAnAnswerDoesNotFailTheRun() {
        let stream = """
            {"type":"item.completed","item":{"type":"error","message":"Model metadata \
            for `x` not found. Defaulting to fallback metadata."}}
            {"type":"item.completed","item":{"type":"agent_message","text":"the answer"}}
            {"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}
            """
        guard case .success(let text, _, _) =
            FrontierLLMParsing.codexOutcome(stdout: stream)
        else { return XCTFail("expected success") }
        XCTAssertEqual(text, "the answer")
    }

    func testClaudeAuthStatusReadsBothStates() {
        let signedIn = FrontierLLMParsing.claudeAuthStatus(stdout: CLIFixture.claudeSignedIn)
        XCTAssertEqual(signedIn?.isSignedIn, true)
        XCTAssertEqual(signedIn?.email, "henschel.robert@gmail.com")
        XCTAssertEqual(signedIn?.plan, "max")
        XCTAssertEqual(
            signedIn?.describe(fallback: "Account 2"),
            "henschel.robert@gmail.com (Max)")

        let signedOut = FrontierLLMParsing.claudeAuthStatus(stdout: CLIFixture.claudeSignedOut)
        XCTAssertEqual(signedOut?.isSignedIn, false)
        XCTAssertNil(signedOut?.email)
    }

    /// The account column read "ChatGPT (ChatGPT)" until the plan string went:
    /// Codex reports no plan tier, and the adopted account is already labelled.
    func testASignedInCodexAccountDescribesItselfOnce() {
        let status = FrontierLLMParsing.codexAuthStatus(
            stdout: "Logged in using ChatGPT\n", exitCode: 0)
        XCTAssertEqual(status.describe(fallback: "ChatGPT"), "ChatGPT")
    }

    func testCodexAuthStatusNeedsBothAZeroExitAndTheWords() {
        XCTAssertTrue(
            FrontierLLMParsing.codexAuthStatus(
                stdout: "Logged in using ChatGPT\n", exitCode: 0).isSignedIn)
        XCTAssertFalse(
            FrontierLLMParsing.codexAuthStatus(
                stdout: "Logged in using ChatGPT\n", exitCode: 1).isSignedIn)
        XCTAssertFalse(
            FrontierLLMParsing.codexAuthStatus(stdout: "Not logged in", exitCode: 0)
                .isSignedIn)
    }

    func testTheVersionLineIsTakenWhole() {
        XCTAssertEqual(
            FrontierCLIDiscovery.version(fromVersionOutput: "2.1.210 (Claude Code)\n"),
            "2.1.210 (Claude Code)")
        XCTAssertEqual(
            FrontierCLIDiscovery.version(fromVersionOutput: "\ncodex-cli 0.144.1\n"),
            "codex-cli 0.144.1")
        XCTAssertNil(FrontierCLIDiscovery.version(fromVersionOutput: "  \n \n"))
    }
}

// MARK: - Candidates and discovery

final class FrontierCandidateTests: XCTestCase {
    /// The measured window, because the whole map-reduce decision hangs on it.
    func testFableCarriesTheMeasuredMillionTokenWindow() {
        let fable = FrontierLLMCandidates.candidate(
            provider: .claudeCode, modelID: "claude-fable-5")
        XCTAssertEqual(fable?.assumedContextWindow, 1_000_000)
        XCTAssertEqual(fable?.displayName, "Fable 5")
    }

    func testAConfiguredCodexModelIsOfferedAfterTheShippedOnes() {
        let models = FrontierLLMCandidates.models(
            for: .codex, includingConfigured: ["gpt-5.6-sol", "gpt-9-unreleased"])
        let ids = models.map(\.modelID)
        XCTAssertEqual(ids.last, "gpt-9-unreleased", "discovered models come last")
        XCTAssertEqual(ids.filter { $0 == "gpt-5.6-sol" }.count, 1, "no duplicate")
    }

    /// The one line of `config.toml` this plan reads (`56 §2.1`).
    func testTheCodexDefaultModelIsReadFromTheTopLevelKeyOnly() {
        XCTAssertEqual(
            FrontierLLMCandidates.configuredCodexModel(
                fromConfigTOML: "model = \"gpt-5.6-sol\"\nmodel_reasoning_effort = \"high\"\n"),
            "gpt-5.6-sol")
        // A profile's own model is not the default, and sections follow the
        // preamble — so the scan stops at the first table header.
        XCTAssertNil(
            FrontierLLMCandidates.configuredCodexModel(
                fromConfigTOML: "[profiles.x]\nmodel = \"gpt-other\"\n"))
        XCTAssertNil(FrontierLLMCandidates.configuredCodexModel(fromConfigTOML: ""))
        XCTAssertNil(
            FrontierLLMCandidates.configuredCodexModel(fromConfigTOML: "model_family = \"x\""))
    }

    /// A GUI app inherits no login-shell `PATH`, so the measured install
    /// location has to be searched explicitly and first (`56 §2.1`).
    func testDiscoveryLooksInTheMeasuredInstallLocationFirst() {
        let paths = FrontierCLIDiscovery.candidatePaths(for: .claudeCode, home: "/Users/x")
        XCTAssertEqual(paths.first, "/Users/x/.local/bin/claude")
        XCTAssertTrue(paths.contains("/opt/homebrew/bin/claude"))
        XCTAssertTrue(paths.contains("/usr/local/bin/claude"))
        // A trailing slash on home must not produce a doubled separator.
        XCTAssertEqual(
            FrontierCLIDiscovery.candidatePaths(for: .codex, home: "/Users/x/").first,
            "/Users/x/.local/bin/codex")
    }

    /// "Not installed" without the directories searched is unactionable.
    func testTheNotFoundMessageNamesWhereItLooked() {
        let message = FrontierCLIDiscovery.notFoundMessage(for: .codex)
        XCTAssertTrue(message.contains("Codex"))
        XCTAssertTrue(message.contains("~/.local/bin"))
    }
}

// MARK: - Measurement

final class FrontierMeasurementTests: XCTestCase {
    /// The estimate must err **high**: splitting earlier than necessary costs a
    /// map stage, while erring low overflows the model's window (`56 §6.3`).
    func testTheTokenEstimateIsConservativeAndMonotone() {
        XCTAssertEqual(FrontierMeasurement.estimatedTokens(characters: 0), 0)
        XCTAssertEqual(FrontierMeasurement.estimatedTokens(characters: 1), 1)
        XCTAssertEqual(FrontierMeasurement.estimatedTokens(characters: 3), 1)
        XCTAssertEqual(FrontierMeasurement.estimatedTokens(characters: 4), 2)
        // English averages ~4 characters per token, so 3 over-estimates by ~33 %.
        XCTAssertGreaterThan(
            FrontierMeasurement.estimatedTokens(characters: 4_000), 1_000)
        var previous = 0
        for characters in stride(from: 0, through: 5_000, by: 137) {
            let tokens = FrontierMeasurement.estimatedTokens(characters: characters)
            XCTAssertGreaterThanOrEqual(tokens, previous)
            previous = tokens
        }
    }

    func testProbedMetadataBeatsTheShippedConstantBeatsTheFloor() {
        XCTAssertEqual(
            FrontierMeasurement.contextWindow(
                provider: .claudeCode, modelID: "claude-opus-5", probed: 512_000),
            512_000)
        XCTAssertEqual(
            FrontierMeasurement.contextWindow(
                provider: .claudeCode, modelID: "claude-fable-5", probed: nil),
            1_000_000)
        XCTAssertEqual(
            FrontierMeasurement.contextWindow(
                provider: .codex, modelID: "gpt-9-unreleased", probed: nil),
            FrontierLLMCandidates.fallbackContextWindow)
        // A nonsense probe result never wins over a known constant.
        XCTAssertEqual(
            FrontierMeasurement.contextWindow(
                provider: .claudeCode, modelID: "claude-fable-5", probed: 0),
            1_000_000)
    }

    /// A line longer than the whole budget must still terminate.
    func testSplittingTerminatesOnASingleOversizeLine() {
        let pieces = FrontierLLMService.split(
            String(repeating: "x", count: 50), maximumCharacters: 10)
        XCTAssertEqual(pieces.joined(), String(repeating: "x", count: 50))
        XCTAssertGreaterThan(pieces.count, 1)
    }

    func testSplittingPrefersLineBoundaries() {
        let source = "alpha\nbeta\ngamma\ndelta"
        let pieces = FrontierLLMService.split(source, maximumCharacters: 12)
        XCTAssertEqual(pieces.joined(), source)
        XCTAssertTrue(pieces[0].hasPrefix("alpha"))
    }
}

// MARK: - The registry

final class FrontierRegistryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(filePath: NSTemporaryDirectory())
            .appendingPathComponent("frontier-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func makeRegistry() -> FrontierLLMRegistry {
        FrontierLLMRegistry(
            fileURL: directory.appendingPathComponent("frontier.json"),
            accountsRoot: directory.appendingPathComponent("accounts", isDirectory: true))
    }

    /// **The no-behaviour-change guarantee** (`56 §4.2`): with nothing
    /// configured there is no default, so an analysis routed to Frontier reports
    /// that it is unavailable rather than silently using something.
    func testAFreshRegistryHasNoDefault() async {
        let registry = makeRegistry()
        let choice = await registry.defaultChoice()
        let description = await registry.defaultDescription()
        XCTAssertNil(choice)
        XCTAssertNil(description)
    }

    /// Both CLIs' own logins are adopted (D3) and are always present.
    func testTheAdoptedAccountsExistWithoutSetup() async {
        let registry = makeRegistry()
        let accounts = await registry.accounts()
        XCTAssertEqual(accounts.count, FrontierProvider.allCases.count)
        XCTAssertTrue(accounts.allSatisfy(\.isAdoptedDefault))
    }

    func testConfigurationRoundTripsThroughTheFile() async throws {
        let registry = makeRegistry()
        let account = try await registry.addClaudeAccount()
        let choice = FrontierModelChoice(
            provider: .claudeCode, accountID: account.id, modelID: "claude-fable-5")
        try await registry.setDefaultChoice(choice)

        let reopened = makeRegistry()
        let storedDefault = await reopened.defaultChoice()
        let storedEnabled = await reopened.isEnabled(choice)
        let storedAccounts = await reopened.accounts()
        XCTAssertEqual(storedDefault, choice)
        XCTAssertTrue(storedEnabled)
        XCTAssertTrue(storedAccounts.contains { $0.id == account.id })
    }

    /// Designating a default enables it — a default that is not in the table it
    /// is a row of would be invisible.
    func testDesignatingADefaultEnablesIt() async throws {
        let registry = makeRegistry()
        let choice = FrontierModelChoice(
            provider: .claudeCode,
            accountID: FrontierAccount.adoptedDefault(for: .claudeCode).id,
            modelID: "claude-opus-5")
        let enabledBefore = await registry.isEnabled(choice)
        XCTAssertFalse(enabledBefore)
        try await registry.setDefaultChoice(choice)
        let enabledAfter = await registry.isEnabled(choice)
        XCTAssertTrue(enabledAfter)
    }

    /// Disabling the default clears it: using a row the owner just switched off
    /// would be the opposite of what they asked for.
    func testDisablingTheDefaultClearsIt() async throws {
        let registry = makeRegistry()
        let choice = FrontierModelChoice(
            provider: .claudeCode,
            accountID: FrontierAccount.adoptedDefault(for: .claudeCode).id,
            modelID: "claude-opus-5")
        try await registry.setDefaultChoice(choice)
        try await registry.setEnabled(false, for: choice)
        let result = await registry.defaultChoice()
        XCTAssertNil(result)
    }

    func testRemovingAnAccountClearsItsChoicesAndItsDefault() async throws {
        let registry = makeRegistry()
        let account = try await registry.addClaudeAccount()
        let choice = FrontierModelChoice(
            provider: .claudeCode, accountID: account.id, modelID: "claude-fable-5")
        try await registry.setDefaultChoice(choice)

        try await registry.removeAccount(id: account.id)
        let result = await registry.defaultChoice()
        let stillEnabled = await registry.isEnabled(choice)
        let remainingAccounts = await registry.accounts()
        XCTAssertNil(result)
        XCTAssertFalse(stillEnabled)
        XCTAssertFalse(remainingAccounts.contains { $0.id == account.id })
    }

    /// The adopted account is the command line's own login: WPS did not create
    /// its directory and must not delete it (`56 §4.4`).
    func testTheAdoptedAccountCannotBeRemoved() async {
        let registry = makeRegistry()
        let adopted = FrontierAccount.adoptedDefault(for: .claudeCode)
        do {
            try await registry.removeAccount(id: adopted.id)
            XCTFail("the command line's own account must not be removable")
        } catch {}
    }

    /// A signed-in account stops reading "Account 2" once the CLI names it.
    func testAnAccountAdoptsTheEmailTheCLIReports() async throws {
        let registry = makeRegistry()
        let account = try await registry.addClaudeAccount()
        await registry.setAuthStatus(
            FrontierAuthStatus(isSignedIn: true, email: "second@example.com", plan: "pro"),
            forAccount: account.id)
        let stored = await registry.account(id: account.id)
        XCTAssertEqual(stored?.label, "second@example.com")
    }

    /// A disabled row reads Disabled whatever a probe once said: the owner
    /// turned it off, and that is the fact worth showing.
    func testRowStateTextPrefersTheOwnersOwnDecisions() {
        var row = FrontierModelRow(
            choice: FrontierModelChoice(
                provider: .claudeCode, accountID: "a", modelID: "m"),
            displayName: "M", accountDescription: "acct", isEnabled: false,
            isDefault: false, isSignedIn: true,
            verdict: .ready(contextWindow: nil, maxOutputTokens: nil))
        XCTAssertEqual(row.stateText, "Disabled")
        row.isEnabled = true
        XCTAssertEqual(row.stateText, "Ready")
        row.isSignedIn = false
        XCTAssertEqual(row.stateText, "Signed out")
        row.isSignedIn = true
        row.verdict = nil
        XCTAssertEqual(row.stateText, "Untested")
        row.verdict = .noAccess("not on this plan")
        XCTAssertEqual(row.stateText, "No access — not on this plan")
    }

    func testRowsAppearOnlyForInstalledProviders() async throws {
        let registry = makeRegistry()
        var rows = await registry.rows()
        XCTAssertTrue(rows.isEmpty, "nothing is installed until a scan says so")

        await registry.setProviderStatus(
            FrontierProviderStatus(
                provider: .claudeCode, binaryPath: "/x/claude", version: "2.1.210"))
        rows = await registry.rows()
        XCTAssertFalse(rows.isEmpty)
        XCTAssertTrue(rows.allSatisfy { $0.choice.provider == .claudeCode })
    }
}

// MARK: - The service

private struct FrontierScriptedRunner: FrontierProcessRunning {
    /// Keyed by the first argument that identifies the call.
    let responses: [String: FrontierProcessResult]
    let log: FrontierRunLog

    func run(
        executable: String, arguments: [String], environment: [String: String],
        workingDirectory: String?, input: String?, timeout: TimeInterval
    ) async throws -> FrontierProcessResult {
        log.record(
            FrontierRunLog.Entry(
                executable: executable, arguments: arguments, environment: environment,
                input: input))
        for (key, result) in responses where arguments.contains(key) { return result }
        return FrontierProcessResult(exitCode: 1, standardOutput: "", standardError: "no stub")
    }
}

private final class FrontierRunLog: @unchecked Sendable {
    struct Entry {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let input: String?
    }

    private let lock = NSLock()
    private var storage: [Entry] = []

    func record(_ entry: Entry) {
        lock.lock()
        storage.append(entry)
        lock.unlock()
    }

    var entries: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class FrontierServiceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(filePath: NSTemporaryDirectory())
            .appendingPathComponent("frontier-svc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func makeRegistry() -> FrontierLLMRegistry {
        FrontierLLMRegistry(
            fileURL: directory.appendingPathComponent("frontier.json"),
            accountsRoot: directory.appendingPathComponent("accounts", isDirectory: true))
    }

    private func makeService(
        registry: FrontierLLMRegistry, log: FrontierRunLog,
        responses: [String: FrontierProcessResult]
    ) -> FrontierLLMService {
        FrontierLLMService(
            registry: registry,
            runner: FrontierScriptedRunner(responses: responses, log: log),
            workDirectory: directory.appendingPathComponent("work", isDirectory: true),
            home: directory.path)
    }

    /// Nothing is designated ⇒ not ready, with a reason naming the page — and
    /// **never** a silent fall-through to some other model (D2).
    func testWithoutADefaultTheServiceIsNotReadyAndSaysWhy() async {
        let registry = makeRegistry()
        let service = makeService(registry: registry, log: FrontierRunLog(), responses: [:])
        let ready = await service.isReady()
        XCTAssertFalse(ready)
        let reason = await service.unavailableReason()
        XCTAssertEqual(
            reason,
            "No Frontier model is designated on the LLM Settings object's "
                + "Frontier Models page.")
    }

    /// **The owner-reported regression** (`56 §18`): the Frontier Models page
    /// showed Opus 5 *Ready* while an Analysis reported "Claude Code is not
    /// installed". Readiness was reading the **session** provider status, which
    /// only a page scan fills in — so a freshly launched app, or any window
    /// opened before that notebook, saw no CLI at all.
    ///
    /// `LocalLLMService` answers `isVenvReady`/`isModelDownloaded` from the
    /// filesystem on every call; this must too. No scan happens in this test.
    func testReadinessLocatesTheCLIWithoutAPriorScan() async throws {
        let registry = makeRegistry()
        // A real executable in the first place discovery looks, with `home`
        // pointed at the temp directory.
        let binDirectory = directory.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binDirectory, withIntermediateDirectories: true)
        let binary = binDirectory.appendingPathComponent("claude")
        try "#!/bin/sh\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let accountID = FrontierAccount.adoptedDefault(for: .claudeCode).id
        try await registry.setDefaultChoice(
            FrontierModelChoice(
                provider: .claudeCode, accountID: accountID, modelID: "claude-opus-5"))
        let service = makeService(registry: registry, log: FrontierRunLog(), responses: [:])

        let reason = await service.unavailableReason()
        XCTAssertNil(reason, "readiness must not require the page to have scanned")
        let ready = await service.isReady()
        XCTAssertTrue(ready)
        // And the discovery is remembered, so it costs one stat, not one per call.
        let cached = await registry.binaryPath(for: .claudeCode)
        XCTAssertEqual(cached, binary.path)
    }

    func testADesignatedModelWhoseCLIIsMissingIsNotReady() async throws {
        let registry = makeRegistry()
        try await registry.setDefaultChoice(
            FrontierModelChoice(
                provider: .claudeCode,
                accountID: FrontierAccount.adoptedDefault(for: .claudeCode).id,
                modelID: "claude-fable-5"))
        let service = makeService(registry: registry, log: FrontierRunLog(), responses: [:])
        let reason = await service.unavailableReason()
        XCTAssertEqual(reason, "Claude Code is not installed.")
    }

    func testASignedOutAccountIsNotReady() async throws {
        let registry = makeRegistry()
        let accountID = FrontierAccount.adoptedDefault(for: .claudeCode).id
        try await registry.setDefaultChoice(
            FrontierModelChoice(
                provider: .claudeCode, accountID: accountID, modelID: "claude-fable-5"))
        await registry.setProviderStatus(
            FrontierProviderStatus(
                provider: .claudeCode, binaryPath: "/x/claude", version: "2.1.210"))
        await registry.setAuthStatus(
            FrontierAuthStatus(isSignedIn: false, email: nil, plan: nil),
            forAccount: accountID)
        let service = makeService(registry: registry, log: FrontierRunLog(), responses: [:])
        let ready = await service.isReady()
        XCTAssertFalse(ready)
    }

    private func readyRegistry(
        modelID: String = "claude-haiku-4-5-20251001"
    ) async throws -> (FrontierLLMRegistry, FrontierModelChoice) {
        let registry = makeRegistry()
        let accountID = FrontierAccount.adoptedDefault(for: .claudeCode).id
        let choice = FrontierModelChoice(
            provider: .claudeCode, accountID: accountID, modelID: modelID)
        try await registry.setDefaultChoice(choice)
        await registry.setProviderStatus(
            FrontierProviderStatus(
                provider: .claudeCode, binaryPath: "/x/claude", version: "2.1.210"))
        await registry.setAuthStatus(
            FrontierAuthStatus(isSignedIn: true, email: "a@b.c", plan: "max"),
            forAccount: accountID)
        return (registry, choice)
    }

    func testAGenerationSendsPromptAndContentOnStdinAndReturnsTheAnswer() async throws {
        let (registry, _) = try await readyRegistry()
        let log = FrontierRunLog()
        let service = makeService(
            registry: registry, log: log,
            responses: [
                "-p": FrontierProcessResult(
                    exitCode: 0, standardOutput: CLIFixture.claudeSuccess,
                    standardError: ""),
            ])
        let answer = try await service.generate(
            prompt: "PROMPT", content: "CONTENT", maxOutputTokens: 4_096)
        XCTAssertEqual(answer, "OK")
        let entry = try XCTUnwrap(log.entries.last)
        XCTAssertEqual(entry.input, "PROMPT\n\nCONTENT")
        XCTAssertEqual(entry.executable, "/x/claude")
        XCTAssertTrue(entry.arguments.contains("--tools"))
    }

    /// Neither CLI can enforce an output cap usefully (`56 §2.6`), so the seam's
    /// budget is accepted and never forwarded — passing it would turn a long
    /// report into a hard API error.
    func testTheOutputBudgetIsNeverForwardedToTheCLI() async throws {
        let (registry, _) = try await readyRegistry()
        let log = FrontierRunLog()
        let service = makeService(
            registry: registry, log: log,
            responses: [
                "-p": FrontierProcessResult(
                    exitCode: 0, standardOutput: CLIFixture.claudeSuccess,
                    standardError: ""),
            ])
        _ = try await service.generate(prompt: "P", content: "C", maxOutputTokens: 16)
        let entry = try XCTUnwrap(log.entries.last)
        XCTAssertFalse(entry.arguments.contains("16"))
        XCTAssertFalse(entry.arguments.contains { $0.contains("max-output") })
        XCTAssertNil(entry.environment["CLAUDE_CODE_MAX_OUTPUT_TOKENS"])
    }

    func testAModelRejectionSurfacesTheCLIsOwnWords() async throws {
        let (registry, _) = try await readyRegistry(modelID: "claude-nonexistent-9")
        let service = makeService(
            registry: registry, log: FrontierRunLog(),
            responses: [
                "-p": FrontierProcessResult(
                    exitCode: 0, standardOutput: CLIFixture.claudeNoAccess,
                    standardError: ""),
            ])
        do {
            _ = try await service.generate(prompt: "P", content: "C", maxOutputTokens: 1)
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("may not have access to it"),
                error.localizedDescription)
        }
    }

    func testProbingRecordsTheVerdictAndItsMetadata() async throws {
        let (registry, choice) = try await readyRegistry()
        let service = makeService(
            registry: registry, log: FrontierRunLog(),
            responses: [
                "-p": FrontierProcessResult(
                    exitCode: 0, standardOutput: CLIFixture.claudeSuccess,
                    standardError: ""),
            ])
        let verdict = await service.probe(choice)
        guard case .ready(let window, _) = verdict else {
            return XCTFail("expected ready, got \(verdict)")
        }
        XCTAssertEqual(window, 200_000)
        let stored = await registry.verdict(for: choice)
        XCTAssertEqual(stored, verdict)
    }

    /// The probed window beats the shipped constant, so a report sizes itself
    /// from what the account really has.
    func testMeasurementUsesTheProbedWindowWhenOneExists() async throws {
        let (registry, choice) = try await readyRegistry()
        let service = makeService(registry: registry, log: FrontierRunLog(), responses: [:])
        var measurement = try await service.measure(prompt: "P", content: "C")
        XCTAssertEqual(measurement.contextWindow, 200_000)

        await registry.recordVerdict(
            .ready(contextWindow: 1_000_000, maxOutputTokens: 64_000), for: choice)
        measurement = try await service.measure(prompt: "P", content: "C")
        XCTAssertEqual(measurement.contextWindow, 1_000_000)
    }

    /// One element back means "it already fits" — the same contract
    /// `LocalLLMService.partition` has, and the common case for a frontier model.
    func testPartitionReturnsOnePieceWhenTheContentFits() async throws {
        let (registry, _) = try await readyRegistry()
        let service = makeService(registry: registry, log: FrontierRunLog(), responses: [:])
        let pieces = try await service.partition(
            prompt: "P", content: "a small amount of content", outputBudget: 1_000)
        XCTAssertEqual(pieces, ["a small amount of content"])
    }

    func testPartitionSplitsContentThatCannotFit() async throws {
        let (registry, _) = try await readyRegistry()
        let service = makeService(registry: registry, log: FrontierRunLog(), responses: [:])
        // 200,000-token window at 3 characters per token ⇒ ~600 kB fits; this is
        // comfortably past it.
        let content = String(repeating: "line of content\n", count: 120_000)
        let pieces = try await service.partition(
            prompt: "P", content: content, outputBudget: 1_000)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertEqual(pieces.joined(), content, "splitting must not lose content")
    }

    /// Scanning is free (D5): file checks and status subcommands, never `-p`.
    func testScanningNeverGenerates() async throws {
        let registry = makeRegistry()
        let log = FrontierRunLog()
        let service = makeService(registry: registry, log: log, responses: [:])
        await service.scan()
        for entry in log.entries {
            XCTAssertFalse(entry.arguments.contains("-p"), "\(entry.arguments)")
            XCTAssertFalse(entry.arguments.contains("exec"), "\(entry.arguments)")
        }
    }
}

// MARK: - Routing: the payload and the two keys (`56 §7.2`)

final class AnalysisModelRouteIdentityTests: XCTestCase {
    /// A plan-55 payload decodes Local/Local, so plan 56 changes nothing at all
    /// until the owner checks a box.
    func testAPayloadWithoutRoutesDecodesAsLocal() throws {
        let legacy: [String: Any] = [
            "schemaVersion": 1, "sourceTitle": "Cendio", "sourceClassName": "WPSavedSearch",
            "filterEnabled": true, "filterText": "Include crashes.", "analysisText": "Group.",
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: legacy, format: .binary, options: 0)
        let payload = try WPAnalysisPayload.decode(data)
        XCTAssertEqual(payload.filterModelRoute, .local)
        XCTAssertEqual(payload.analysisModelRoute, .local)
    }

    /// An unrecognized route must not make the whole analysis undecodable.
    func testAnUnknownRouteFallsBackToLocal() throws {
        let stored: [String: Any] = [
            "schemaVersion": 1, "filterEnabled": true,
            "filterModelRoute": "quantum", "analysisModelRoute": "quantum",
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: stored, format: .binary, options: 0)
        let payload = try WPAnalysisPayload.decode(data)
        XCTAssertEqual(payload.filterModelRoute, .local)
        XCTAssertEqual(payload.analysisModelRoute, .local)
    }

    func testRoutesRoundTrip() throws {
        var payload = WPAnalysisPayload()
        payload.filterModelRoute = .frontier
        payload.analysisModelRoute = .local
        let decoded = try WPAnalysisPayload.decode(try payload.encoded())
        XCTAssertEqual(decoded.filterModelRoute, .frontier)
        XCTAssertEqual(decoded.analysisModelRoute, .local)
    }

    /// **The load-bearing identity rule, widened from ADR-0179.** The run key
    /// must read neither `analysisText` nor `analysisModelRoute`, or switching
    /// the report to a frontier model would re-run an hour-long filter.
    func testTheRunKeyIgnoresBothReportFields() {
        var payload = WPAnalysisPayload()
        payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payload.filterText = "Include only crashes."
        let before = WPAnalysisRunKey(payload: payload)

        payload.analysisText = "Group these by component."
        payload.analysisModelRoute = .frontier
        XCTAssertEqual(before, WPAnalysisRunKey(payload: payload))
    }

    /// The filter's route **is** in the run key: a different judge selects
    /// different members, so the held listing and the verdict memo must not
    /// answer for it.
    func testTheRunKeyChangesWithTheFilterRoute() {
        var payload = WPAnalysisPayload()
        payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payload.filterText = "Include only crashes."
        let before = WPAnalysisRunKey(payload: payload)

        payload.filterModelRoute = .frontier
        XCTAssertNotEqual(before, WPAnalysisRunKey(payload: payload))
    }

    /// A pass-through analysis judges nothing, so its filter route cannot
    /// invalidate a listing — there is no verdict to belong to a model.
    func testAPassThroughAnalysisIgnoresItsFilterRoute() {
        var payload = WPAnalysisPayload()
        payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payload.filterEnabled = false
        let before = WPAnalysisRunKey(payload: payload)

        payload.filterModelRoute = .frontier
        XCTAssertEqual(before, WPAnalysisRunKey(payload: payload))
    }

    /// A report one model wrote can never answer for the other.
    func testTheReportKeyChangesWithTheReportRoute() {
        let members = [(uri: ObjectURI("a"), contentFingerprint: "f1")]
        let local = WPAnalysisReportKey(task: "Group.", members: members, route: .local)
        let frontier = WPAnalysisReportKey(
            task: "Group.", members: members, route: .frontier)
        XCTAssertNotEqual(local, frontier)
        // Switching back reuses the earlier answer: the cache is keyed, not
        // overwritten.
        XCTAssertEqual(
            local, WPAnalysisReportKey(task: "Group.", members: members, route: .local))
    }

    /// The plan-55 default is preserved, so every existing report key is
    /// unchanged by this plan.
    func testTheReportKeyDefaultsToLocal() {
        let members = [(uri: ObjectURI("a"), contentFingerprint: "f1")]
        XCTAssertEqual(
            WPAnalysisReportKey(task: "Group.", members: members),
            WPAnalysisReportKey(task: "Group.", members: members, route: .local))
    }
}

// MARK: - Routing: the runner picks a seam per stage (`56 §7.3`)

@MainActor
private final class RouteStubPayloads: AnalysisPayloadReading {
    var payload = WPAnalysisPayload()
    func payload(forRecordID recordID: String) async throws -> WPAnalysisPayload { payload }
}

@MainActor
private final class RouteStubSources: AnalysisSourceEnumerating {
    var source: WPObject?
    var members: [WPObject] = []
    private(set) var enumerations = 0

    func source(for payload: WPAnalysisPayload) async -> WPObject? { source }

    func members(
        of source: WPObject, reportingTo containerURI: ObjectURI
    ) async throws -> [WPObject] {
        enumerations += 1
        return members
    }
}

@MainActor
private final class RouteStubMembers: AnalysisMemberReading {
    private(set) var textReads = 0
    func judgeable(for member: WPObject) async throws -> WPObject { member }
    func text(of object: WPObject) async throws -> String {
        textReads += 1
        return "content of \(object.uri.rawValue)"
    }
    func detailRows(
        for objects: [WPObject], in container: WPObject & WPContainer
    ) async -> [[(String, String)]] {
        objects.map { _ in [("Object Class", "Tracker Issue")] }
    }
}

/// Counts filter and report calls separately, so a test can assert **which**
/// seam each stage used.
@MainActor
private final class RouteStubInference: AnalysisInferring {
    let name: String
    var ready = true
    init(name: String) { self.name = name }

    private(set) var filterCalls = 0
    private(set) var reportCalls = 0
    private(set) var readinessChecks = 0

    func isReady() async -> Bool {
        readinessChecks += 1
        return ready
    }
    func unavailableReason() async -> String { "\(name) is unavailable." }
    func modelID() async -> String? { name }

    func generate(
        prompt: String, content: String, maxOutputTokens: Int
    ) async throws -> String {
        if prompt.contains("belongs in a filtered subset") {
            filterCalls += 1
            return #"{"include": true}"#
        }
        reportCalls += 1
        return "<h2>\(name)</h2>"
    }

    func partition(
        prompt: String, content: String, outputBudget: Int
    ) async throws -> [String] { [content] }

    func measure(prompt: String, content: String) async throws -> AnalysisMeasurement {
        AnalysisMeasurement(inputTokens: content.count / 4, contextWindow: 100_000)
    }
}

@MainActor
private final class RouteStubActivity: AnalysisActivityReporting {
    func begin(for uri: ObjectURI, message: String) -> ProviderActivityToken {
        ProviderActivityToken(containerURI: uri)
    }
    func update(_ token: ProviderActivityToken, message: String) {}
    func end(_ token: ProviderActivityToken) {}
    func contentsChanged(_ uri: ObjectURI) {}
}

@MainActor
final class AnalysisModelRoutingTests: XCTestCase {
    private var payloads: RouteStubPayloads!
    private var sources: RouteStubSources!
    private var members: RouteStubMembers!
    private var local: RouteStubInference!
    private var frontier: RouteStubInference!
    private var runner: WPAnalysisRunner!

    override func setUp() async throws {
        try await super.setUp()
        payloads = RouteStubPayloads()
        sources = RouteStubSources()
        members = RouteStubMembers()
        local = RouteStubInference(name: "local-model")
        frontier = RouteStubInference(name: "frontier-model")
        sources.source = WPAbstractFolder(
            recordID: "search-1", uri: WPIdentity.abstract(recordID: "search-1").uri,
            className: "WPSavedSearch", providerID: "org.wps.shell",
            title: "Cendio INBOX search", capabilities: [.open, .container])
        sources.members = (1...3).map {
            WPObject(
                uri: ObjectURI("imap://acct/INBOX/\($0)"),
                className: "org.wps.imap.message", providerID: "org.wps.provider.imap",
                title: "Message \($0)", capabilities: [.open, .textContent])
        }
        payloads.payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payloads.payload.filterText = "Include only crashes."
        payloads.payload.analysisText = "Group these by component."
        runner = WPAnalysisRunner(
            payloads: payloads, sources: sources, members: members,
            inference: local, frontierInference: frontier,
            activity: RouteStubActivity())
    }

    private func analysis() -> WPAnalysis {
        WPAnalysis(
            recordID: "analysis-1", title: "Crash Reports", handle: nil, style: [],
            presentation: nil, payload: WPAnalysisPayload())
    }

    private func run(_ analysis: WPAnalysis) async throws {
        _ = try await runner.children(of: analysis)
        for _ in 0..<500 { await Task.yield() }
    }

    /// Both routes Local is exactly plan 55's behaviour: the frontier seam is
    /// never touched.
    func testTheDefaultRoutesUseTheLocalSeamOnly() async throws {
        try await run(analysis())
        XCTAssertEqual(local.filterCalls, 3)
        XCTAssertEqual(local.reportCalls, 1)
        XCTAssertEqual(frontier.filterCalls, 0)
        XCTAssertEqual(frontier.reportCalls, 0)
    }

    /// **The owner's design.** The report goes to the frontier model while the
    /// filter stays local — the cheap-filter, strong-report combination D1
    /// exists for.
    func testAFrontierReportRouteLeavesTheFilterLocal() async throws {
        payloads.payload.analysisModelRoute = .frontier
        try await run(analysis())
        XCTAssertEqual(local.filterCalls, 3, "the filter stayed local")
        XCTAssertEqual(local.reportCalls, 0)
        XCTAssertEqual(frontier.filterCalls, 0)
        XCTAssertEqual(frontier.reportCalls, 1, "the report went frontier")
    }

    /// And the mirror image, since each stage is independent.
    func testAFrontierFilterRouteLeavesTheReportLocal() async throws {
        payloads.payload.filterModelRoute = .frontier
        try await run(analysis())
        XCTAssertEqual(frontier.filterCalls, 3)
        XCTAssertEqual(frontier.reportCalls, 0)
        XCTAssertEqual(local.filterCalls, 0)
        XCTAssertEqual(local.reportCalls, 1)
    }

    func testBothStagesCanRunOnTheFrontierModel() async throws {
        payloads.payload.filterModelRoute = .frontier
        payloads.payload.analysisModelRoute = .frontier
        try await run(analysis())
        XCTAssertEqual(frontier.filterCalls, 3)
        XCTAssertEqual(frontier.reportCalls, 1)
        XCTAssertEqual(local.filterCalls + local.reportCalls, 0)
    }

    /// **D2, the no-silent-substitution rule.** A frontier-routed report with a
    /// broken default goes unavailable *with the reason* — it must never quietly
    /// answer with the local model the owner deliberately did not choose.
    func testAnUnavailableFrontierReportNeverFallsBackToLocal() async throws {
        payloads.payload.analysisModelRoute = .frontier
        frontier.ready = false
        try await run(analysis())
        XCTAssertEqual(local.reportCalls, 0, "the local model must not stand in")
        XCTAssertEqual(frontier.reportCalls, 0)
        guard case .unavailable(let reason) = runner.reportState(for: analysis().uri) else {
            return XCTFail("expected .unavailable, got \(runner.reportState(for: analysis().uri))")
        }
        XCTAssertEqual(reason, "frontier-model is unavailable.")
    }

    /// The same rule on the filter side: the degraded listing is the honest
    /// answer, and it is never reported on (plan 55's rule, unchanged).
    func testAnUnavailableFrontierFilterDegradesRatherThanUsingTheLocalModel()
        async throws
    {
        payloads.payload.filterModelRoute = .frontier
        frontier.ready = false
        try await run(analysis())
        XCTAssertEqual(local.filterCalls, 0, "the local model must not stand in")
        let children = try await runner.children(of: analysis())
        XCTAssertEqual(children.count, 3, "the unfiltered listing is the honest answer")
        guard case .unavailable = runner.reportState(for: analysis().uri) else {
            return XCTFail("a degraded filter is never reported on")
        }
    }

    /// The caption and the Last report row name the model that actually wrote it.
    func testTheReportRecordsTheModelThatAnsweredIt() async throws {
        payloads.payload.analysisModelRoute = .frontier
        try await run(analysis())
        XCTAssertEqual(runner.lastReport(for: analysis().uri)?.modelID, "frontier-model")
    }

    /// **The plan-55 caching contract, extended.** Switching only the report's
    /// route costs zero enumerations, zero text fetches and zero filter
    /// inferences — exactly one report generation, on the other seam.
    func testSwitchingTheReportRoutePerformsNoFilterWorkAtAll() async throws {
        let analysis = analysis()
        try await run(analysis)
        let enumerations = sources.enumerations
        let textReads = members.textReads
        XCTAssertEqual(local.filterCalls, 3)
        XCTAssertEqual(local.reportCalls, 1)

        // Exactly what the Analysis page does: rewrite the route, invalidate
        // only the report, re-read the container.
        payloads.payload.analysisModelRoute = .frontier
        runner.invalidateReport(analysis.uri)
        try await run(analysis)

        XCTAssertEqual(sources.enumerations, enumerations, "the source was not re-read")
        XCTAssertEqual(members.textReads, textReads, "no text was re-fetched")
        XCTAssertEqual(local.filterCalls, 3, "nothing was re-filtered")
        XCTAssertEqual(frontier.reportCalls, 1, "the report re-ran on the new model")
    }

    /// A default-model change drops report caches so nothing claims a model that
    /// no longer answers — and leaves the filter's held listing and verdict memo
    /// alone, because it did not change which judge selected the members.
    func testADefaultModelChangeDropsReportsButNotTheFilterResult() async throws {
        let analysis = analysis()
        try await run(analysis)
        XCTAssertEqual(local.reportCalls, 1)

        let affected = runner.defaultModelChanged()
        XCTAssertTrue(affected.contains(analysis.uri))
        guard case .noTask = runner.reportState(for: analysis.uri) else {
            return XCTFail("the report state should have been cleared")
        }

        try await run(analysis)
        XCTAssertEqual(sources.enumerations, 1, "the filter did not re-run")
        XCTAssertEqual(local.filterCalls, 3, "no member was re-judged")
        XCTAssertEqual(local.reportCalls, 2, "the report regenerated")
    }
}
