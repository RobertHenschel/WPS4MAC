import XCTest
@testable import WPSKit

// MARK: - Test doubles

/// Lets a test hold a pass inside `generate` so the busy-skip rule can be
/// exercised deterministically.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

private struct MockInferenceFailure: Error, LocalizedError {
    var errorDescription: String? { "mock inference failed" }
}

/// A `DetectionInferring` that records what it was asked and answers from a
/// script. `@unchecked Sendable` with a lock, the ordinary shape for a test
/// double the engine calls from a detached pass.
private final class MockInference: DetectionInferring, @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String] = []
    private var contents: [String] = []
    private var tokenLimits: [Int] = []

    var ready = true
    /// Response per call, by call index; the last one repeats.
    var responses: [String] = [#"{"detected": false, "events": []}"#]
    /// Call indexes that should throw instead of answering.
    var failingCalls: Set<Int> = []
    var gate: AsyncGate?

    func isReady() async -> Bool { ready }

    func generate(prompt: String, content: String, maxOutputTokens: Int) async throws -> String {
        let (response, shouldFail) = lock.withLock { () -> (String, Bool) in
            let index = prompts.count
            prompts.append(prompt)
            contents.append(content)
            tokenLimits.append(maxOutputTokens)
            return (
                responses.indices.contains(index) ? responses[index] : responses.last ?? "",
                failingCalls.contains(index))
        }
        if let gate { await gate.wait() }
        if shouldFail { throw MockInferenceFailure() }
        return response
    }

    var callCount: Int { lock.withLock { prompts.count } }
    var seenPrompts: [String] { lock.withLock { prompts } }
    var seenContents: [String] { lock.withLock { contents } }
    var seenTokenLimits: [Int] { lock.withLock { tokenLimits } }
}

@MainActor
private final class RecordingObserver: DetectionEngineObserver {
    var states: [(uri: ObjectURI, state: DetectionState)] = []

    func detectionEngine(_ engine: DetectionEngine, didUpdateStateFor uri: ObjectURI) {
        guard let state = engine.state(for: uri) else { return }
        states.append((uri, state))
    }
}

// MARK: - Store (`42 §4`)

final class DetectionRuleStoreTests: XCTestCase {
    private func temporaryFileURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("detections.json")
    }

    func testMissingFileSeedsTheExampleRuleAndPersistsIt() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = DetectionRuleStore(fileURL: url)

        let snapshot = await store.snapshot()

        XCTAssertEqual(snapshot.rules, DetectionRule.seededRules)
        XCTAssertEqual(snapshot.revision, 1)
        // The notebook page must always find a real, editable rule on disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let reloaded = await DetectionRuleStore(fileURL: url).rules()
        XCTAssertEqual(reloaded, DetectionRule.seededRules)
    }

    func testSeededRuleIsTheOnlyPlaceTheFrameworkMentionsMeetings() {
        // The framework is calendar-neutral (`42` decision 1): the seeded rule's
        // own text is the single exception, and it is ordinary data.
        XCTAssertEqual(DetectionRule.seededMeetingRequest.symbolName, "calendar")
        XCTAssertTrue(DetectionRule.seededMeetingRequest.prompt.contains("meeting"))
        XCTAssertFalse(DetectionContract.envelope.lowercased().contains("meeting"))
        XCTAssertFalse(DetectionContract.envelope.lowercased().contains("calendar"))
    }

    func testUnparseableAndForeignSchemaFilesFallBackToTheSeed() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("not json at all".utf8).write(to: url)
        let fromGarbage = await DetectionRuleStore(fileURL: url).rules()
        XCTAssertEqual(fromGarbage, DetectionRule.seededRules)

        try Data(#"{"schemaVersion": 99, "rules": []}"#.utf8).write(to: url)
        let fromFutureSchema = await DetectionRuleStore(fileURL: url).rules()
        XCTAssertEqual(fromFutureSchema, DetectionRule.seededRules)
    }

    func testDecodeIgnoresUnknownKeysAndDefaultsMissingOnes() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
            {
              "schemaVersion": 1,
              "unknownTopLevel": 7,
              "rules": [
                {"id": "A", "name": "Kept", "prompt": "criteria", "futureField": {"x": 1}}
              ]
            }
            """.utf8).write(to: url)

        let rules = await DetectionRuleStore(fileURL: url).rules()

        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules[0].id, "A")
        XCTAssertEqual(rules[0].name, "Kept")
        XCTAssertEqual(rules[0].prompt, "criteria")
        XCTAssertEqual(rules[0].symbolName, "sparkles")
        XCTAssertTrue(rules[0].enabled)
        // A rule written before contracts were editable simply uses the
        // framework's, and keeps using it as that default improves.
        XCTAssertNil(rules[0].envelopeOverride)
    }

    func testACustomContractRoundTripsThroughTheFile() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = DetectionRuleStore(fileURL: url)
        let seeded = await store.rules()
        var rule = try XCTUnwrap(seeded.first)
        rule.envelopeOverride = "List every person as one event."

        _ = try await store.update(rule)

        let reloaded = await DetectionRuleStore(fileURL: url).rules()
        XCTAssertEqual(reloaded.first?.envelopeOverride, "List every person as one event.")
        XCTAssertEqual(
            DetectionContract.effectivePrompt(rule: try XCTUnwrap(reloaded.first)),
            rule.prompt + "\n\nList every person as one event.")
    }

    func testEveryMutationBumpsTheRevisionAndSurvivesReload() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = DetectionRuleStore(fileURL: url)
        let start = await store.revision()

        let added = DetectionRule(id: "B", name: "Second", prompt: "criteria")
        var snapshot = try await store.add(added)
        XCTAssertEqual(snapshot.revision, start + 1)
        XCTAssertEqual(snapshot.rules.count, 2)

        snapshot = try await store.setEnabled(false, id: "B")
        XCTAssertEqual(snapshot.revision, start + 2)
        XCTAssertEqual(snapshot.rules.last?.enabled, false)
        XCTAssertEqual(snapshot.enabledRules.count, 1)

        // `update` replaces the whole record, so an editor must always start from
        // the rule the store currently holds — editing a stale copy would silently
        // re-enable a rule the owner just switched off.
        var edited = try XCTUnwrap(snapshot.rules.last)
        edited.prompt = "new criteria"
        snapshot = try await store.update(edited)
        XCTAssertEqual(snapshot.revision, start + 3)
        XCTAssertEqual(snapshot.rules.last?.prompt, "new criteria")
        XCTAssertEqual(snapshot.rules.last?.enabled, false)

        // A no-op enable of an already-disabled rule must not bump the revision:
        // the revision is what clears the detection cache.
        snapshot = try await store.setEnabled(false, id: "B")
        XCTAssertEqual(snapshot.revision, start + 3)

        snapshot = try await store.remove(id: DetectionRule.seededMeetingRequest.id)
        XCTAssertEqual(snapshot.revision, start + 4)
        XCTAssertEqual(snapshot.rules.map(\.id), ["B"])

        let reloaded = await DetectionRuleStore(fileURL: url).rules()
        XCTAssertEqual(reloaded.map(\.id), ["B"])
        XCTAssertEqual(reloaded.first?.prompt, "new criteria")
    }

    func testRemovingAnUnknownRuleChangesNothing() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = DetectionRuleStore(fileURL: url)
        let before = await store.snapshot()

        let after = try await store.remove(id: "nope")

        XCTAssertEqual(after, before)
    }

    /// The editor's own guard is view code, but the shape of the bug it prevents
    /// belongs in the store's tests: an empty-prompt `update` is a *legal* write,
    /// so nothing below the UI can catch it. The seeded rule lost its criteria
    /// exactly this way — a programmatic row selection during the first reload
    /// committed a still-empty text view over it (`42 §14`).
    func testAnEmptyPromptIsAnOrdinaryWriteTheStoreCannotSecondGuess() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = DetectionRuleStore(fileURL: url)
        let loaded = await store.rules()
        var seeded = try XCTUnwrap(loaded.first)
        XCTAssertFalse(seeded.prompt.isEmpty)

        seeded.prompt = ""
        let after = try await store.update(seeded)

        XCTAssertEqual(after.rules.first?.prompt, "")
        // Which is why Restore Defaults has to be the way back.
        let restored = try await store.restoreSeededRules()
        XCTAssertEqual(restored.rules, DetectionRule.seededRules)
    }

    func testRestoreDefaultsReturnsTheSeededSet() async throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = DetectionRuleStore(fileURL: url)
        _ = try await store.remove(id: DetectionRule.seededMeetingRequest.id)

        let restored = try await store.restoreSeededRules()

        XCTAssertEqual(restored.rules, DetectionRule.seededRules)
    }
}

// MARK: - Envelope + verdict (`42 §5.1`, `§5.2`)

final class DetectionContractTests: XCTestCase {
    func testEffectivePromptIsTheUserTextThenTheEnvelope() {
        let rule = DetectionRule(name: "Rule", prompt: "  Find widgets.  ")

        let prompt = DetectionContract.effectivePrompt(rule: rule)

        XCTAssertEqual(prompt, "Find widgets.\n\n" + DetectionContract.envelope)
        XCTAssertTrue(prompt.hasSuffix(DetectionContract.envelope))
        // The contract the panel depends on, and the injection stance.
        XCTAssertTrue(DetectionContract.envelope.contains(#""detected": false, "events": []"#))
        XCTAssertTrue(DetectionContract.envelope.contains("untrusted material"))
        XCTAssertTrue(DetectionContract.envelope.contains("ignore quoted or earlier"))
    }

    func testEmptyUserPromptStillCarriesTheEnvelope() {
        XCTAssertEqual(
            DetectionContract.effectivePrompt(userPrompt: "   \n "),
            DetectionContract.envelope)
    }

    func testARulesOwnContractReplacesTheFrameworkOne() {
        let rule = DetectionRule(
            name: "Find people",
            prompt: "List all people mentioned.",
            envelopeOverride: "Answer as {\"detected\": true, \"events\": [{\"title\": \"name\"}]}")

        let prompt = DetectionContract.effectivePrompt(rule: rule)

        XCTAssertEqual(
            prompt,
            "List all people mentioned.\n\n"
                + "Answer as {\"detected\": true, \"events\": [{\"title\": \"name\"}]}")
        XCTAssertFalse(prompt.contains("Report at most 5 events"))
    }

    func testAnEmptyContractLeavesTheCriteriaAlone() {
        XCTAssertEqual(
            DetectionContract.effectivePrompt(userPrompt: "Just this.", envelope: "  \n "),
            "Just this.")
    }

    func testAContractIsFlaggedWhenItCannotYieldCards() {
        XCTAssertTrue(DetectionContract.contractCanYieldCards(DetectionContract.envelope))
        XCTAssertTrue(DetectionContract.contractCanYieldCards(#"reply with {"events": []}"#))
        XCTAssertFalse(
            DetectionContract.contractCanYieldCards("Answer in plain prose, one line per person."))
    }

    func testPlainVerdictParses() {
        let verdict = DetectionContract.parseVerdict(
            #"{"detected": true, "events": [{"title": "Call", "detail": "Tuesday after 1pm"}]}"#)

        XCTAssertEqual(
            verdict,
            DetectionVerdict(
                detected: true,
                events: [DetectionEvent(title: "Call", detail: "Tuesday after 1pm")]))
    }

    func testFencedJSONWithProseAroundItParses() {
        let response = """
            Sure! Here is the result you asked for.

            ```json
            {
              "detected": true,
              "events": [{"title": "Meeting request", "detail": "Khoa proposes a call."}]
            }
            ```

            Let me know if you need anything else.
            """

        let verdict = DetectionContract.parseVerdict(response)

        XCTAssertEqual(verdict?.detected, true)
        XCTAssertEqual(verdict?.events.first?.title, "Meeting request")
    }

    func testBracesInsideStringsDoNotEndTheObject() {
        let verdict = DetectionContract.parseVerdict(
            #"{"detected": true, "events": [{"title": "a } brace", "detail": "and \"quotes\" {}"}]}"#)

        XCTAssertEqual(verdict?.events.first?.title, "a } brace")
        XCTAssertEqual(verdict?.events.first?.detail, "and \"quotes\" {}")
    }

    func testAnUndecodableLeadingBraceIsSkippedForTheRealObject() {
        let verdict = DetectionContract.parseVerdict(
            "Thinking: {not json, just prose}\n{\"detected\": false, \"events\": []}")

        XCTAssertEqual(verdict, .nothing)
    }

    func testMissingDetectedKeyIsInferredFromTheEvents() {
        XCTAssertEqual(
            DetectionContract.parseVerdict(#"{"events": [{"title": "Something"}]}"#)?.detected,
            true)
        XCTAssertEqual(
            DetectionContract.parseVerdict(#"{"events": []}"#)?.detected,
            false)
    }

    func testStringAndNumericBooleansAreAccepted() {
        XCTAssertEqual(
            DetectionContract.parseVerdict(#"{"detected": "true", "events": []}"#)?.detected, true)
        XCTAssertEqual(
            DetectionContract.parseVerdict(#"{"detected": 0, "events": []}"#)?.detected, false)
    }

    func testExplicitFalseWinsOverEventsBesideIt() {
        // The commonest way to see both is a model echoing the envelope's own
        // example row; the model's own verdict is the conservative reading.
        let verdict = DetectionContract.parseVerdict(
            #"{"detected": false, "events": [{"title": "short headline"}]}"#)

        XCTAssertEqual(verdict, .nothing)
    }

    func testDetectedWithNoEventsSynthesizesOneCardFromTheRuleName() {
        let verdict = DetectionContract.parseVerdict(#"{"detected": true, "events": []}"#)

        let events = DetectionContract.events(for: verdict!, ruleName: "Meeting request")

        XCTAssertEqual(events, [DetectionEvent(title: "Meeting request", detail: "")])
        XCTAssertTrue(DetectionContract.events(for: .nothing, ruleName: "Meeting request").isEmpty)
    }

    func testEventsAreCappedAndClipped() {
        let many = (1...30).map { #"{"title": "T\#($0)", "detail": "D\#($0)"}"# }
            .joined(separator: ",")
        let verdict = DetectionContract.parseVerdict(
            #"{"detected": true, "events": [\#(many)]}"#)
        XCTAssertEqual(verdict?.events.count, DetectionContract.maximumEvents)
        XCTAssertEqual(verdict?.events.first?.title, "T1")
        XCTAssertEqual(verdict?.events.last?.title, "T\(DetectionContract.maximumEvents)")
        // The parser's ceiling is deliberately above the default contract's "at
        // most 5", so a rule that writes its own contract asking for a longer list
        // is not silently truncated to the old number (`42 §14.6`).
        XCTAssertGreaterThan(DetectionContract.maximumEvents, 5)

        let long = DetectionContract.parseVerdict("""
            {"detected": true, "events": [{"title": "\(String(repeating: "t", count: 200))", \
            "detail": "\(String(repeating: "d", count: 500))"}]}
            """)
        XCTAssertEqual(long?.events.first?.title.count, DetectionContract.titleCharacterLimit)
        XCTAssertEqual(long?.events.first?.detail.count, DetectionContract.detailCharacterLimit)
    }

    func testAnEventWithOnlyADetailKeepsItAsTheTitle() {
        let verdict = DetectionContract.parseVerdict(
            #"{"detected": true, "events": [{"detail": "Only a detail"}, {"title": "", "detail": ""}]}"#)

        XCTAssertEqual(verdict?.events, [DetectionEvent(title: "Only a detail", detail: "")])
    }

    func testUnknownKeysInsideAnEventAreIgnored() {
        let verdict = DetectionContract.parseVerdict("""
            {"detected": true, "events": [
              {"title": "Call", "detail": "Tuesday", "kind": "meeting", "start": "2026-08-04T13:00"}
            ]}
            """)

        XCTAssertEqual(
            verdict?.events, [DetectionEvent(title: "Call", detail: "Tuesday")])
    }

    func testUnparseableResponsesAreNilRatherThanAPhantomCard() {
        XCTAssertNil(DetectionContract.parseVerdict(""))
        XCTAssertNil(DetectionContract.parseVerdict("I could not determine that."))
        XCTAssertNil(DetectionContract.parseVerdict("[{\"title\": \"an array, not an object\"}]"))
        XCTAssertNil(DetectionContract.parseVerdict("{\"detected\": true, \"events\": ["))
    }
}

// MARK: - Content reduction (`42 §5.3`)

final class DetectionContentReductionTests: XCTestCase {
    /// The real shape of `IMAPProvider.textContent(of:)`: a header block, a
    /// `Body:` marker, then the body.
    private func imapContent(body: String) -> String {
        """
        IMAP MESSAGE
        Account: Work
        Mailbox: INBOX
        From: Khoa Truong <khoa@example.com>
        To: Owner <owner@example.com>
        Subject: Re: 2-3 slides?
        Date: 2026-07-28T09:12:00Z
        Flags: \\Seen
        Size: 4211 bytes
        Attachments: deck.pdf (application/pdf, 2.1 MB)

        Body:
        \(body)
        """
    }

    func testHeaderBlockAndAttachmentListSurvive() {
        let reduced = DetectionContract.reduceContent(
            imapContent(body: "Can we target next week Tuesday any time after 1pm pst."))

        XCTAssertTrue(reduced.contains("From: Khoa Truong <khoa@example.com>"))
        XCTAssertTrue(reduced.contains("Subject: Re: 2-3 slides?"))
        // The sent date is what makes "next week Tuesday" interpretable.
        XCTAssertTrue(reduced.contains("Date: 2026-07-28T09:12:00Z"))
        XCTAssertTrue(reduced.contains("Attachments: deck.pdf (application/pdf, 2.1 MB)"))
        XCTAssertTrue(reduced.contains("next week Tuesday"))
    }

    func testMarkerQuotedLinesAreDropped() {
        let reduced = DetectionContract.reduceContent(imapContent(body: """
            Sounds good, let's do it.

            > Do you want to meet on Thursday at 9?
            >> Earlier thread text
            """))

        XCTAssertTrue(reduced.contains("Sounds good"))
        XCTAssertFalse(reduced.contains("Thursday"))
        XCTAssertFalse(reduced.contains("Earlier thread text"))
    }

    func testAttributionLineEndsTheNewContent() {
        let reduced = DetectionContract.reduceContent(imapContent(body: """
            Yes, Tuesday works.

            On Mon, Jul 27, 2026 at 4:02 PM Khoa Truong <khoa@example.com> wrote:
            Shall we meet Wednesday instead?
            """))

        XCTAssertTrue(reduced.contains("Tuesday works"))
        XCTAssertFalse(reduced.contains("Wednesday"))
        XCTAssertFalse(reduced.contains("wrote:"))
    }

    func testOriginalMessageAndForwardedBannersEndTheNewContent() {
        let original = DetectionContract.reduceContent(imapContent(body: """
            Please look at this.

            -----Original Message-----
            From: Someone
            Subject: Lunch Friday?
            """))
        XCTAssertTrue(original.contains("Please look at this."))
        XCTAssertFalse(original.contains("Lunch Friday?"))

        let forwarded = DetectionContract.reduceContent(imapContent(body: """
            FYI.

            Begin forwarded message:
            From: Someone
            Subject: Coffee at 3?
            """))
        XCTAssertTrue(forwarded.contains("FYI."))
        XCTAssertFalse(forwarded.contains("Coffee at 3?"))
    }

    func testBareQuotedHeaderRunEndsTheNewContent() {
        // The issue-tracker digest style: a quoted header run with **no** `>`
        // markers, which is exactly the format heuristics usually miss.
        let reduced = DetectionContract.reduceContent(imapContent(body: """
            Adding the ticket for reference.

            From: Support <support@example.com>
            Sent: Tuesday, July 21, 2026 3:41 PM
            To: Owner <owner@example.com>
            Subject: RE: escalation

            Can we do a call tomorrow at 10?
            """))

        XCTAssertTrue(reduced.contains("Adding the ticket for reference."))
        XCTAssertFalse(reduced.contains("call tomorrow"))
        XCTAssertFalse(reduced.contains("Sent: Tuesday"))
    }

    func testASingleColonLineInProseIsNotAQuotedHeaderRun() {
        let reduced = DetectionContract.reduceContent(imapContent(body: """
            To: do before Friday, book the room.

            Subject line ideas are below.
            """))

        XCTAssertTrue(reduced.contains("book the room"))
        XCTAssertTrue(reduced.contains("Subject line ideas"))
    }

    func testSignatureAndListFooterAreDropped() {
        let reduced = DetectionContract.reduceContent(imapContent(body: """
            Let's meet Tuesday.

            --
            Khoa Truong
            VP Engineering, +1 555 0100
            """))
        XCTAssertTrue(reduced.contains("Let's meet Tuesday."))
        XCTAssertFalse(reduced.contains("VP Engineering"))

        let footer = DetectionContract.reduceContent(imapContent(body: """
            Meeting notes attached.
            ____________________________________
            hpc-list mailing list
            To unsubscribe, write to hpc-list-leave@example.com
            """))
        XCTAssertTrue(footer.contains("Meeting notes attached."))
        XCTAssertFalse(footer.contains("mailing list"))
    }

    func testTheCapIsHeadPreservingAndCutsAtALineBoundary() {
        let line = String(repeating: "x", count: 99)
        let body = (1...400).map { "\(line) \($0)" }.joined(separator: "\n")

        let reduced = DetectionContract.reduceContent(imapContent(body: body))

        XCTAssertLessThanOrEqual(reduced.count, DetectionContract.contentCharacterLimit)
        XCTAssertTrue(reduced.contains("From: Khoa Truong <khoa@example.com>"))
        XCTAssertFalse(reduced.hasSuffix("x"))
        XCTAssertTrue(reduced.contains("\(line) 1"))
        XCTAssertFalse(reduced.contains("\(line) 400"))
    }

    func testContentWithNoHeaderBlockIsStillReduced() {
        let reduced = DetectionContract.reduceContent("""
            Hi there, can we talk Friday?

            > earlier text
            """)

        XCTAssertEqual(reduced, "Hi there, can we talk Friday?")
    }
}

// MARK: - Engine (`42 §7`)

final class DetectionEngineTests: XCTestCase {
    private func makeStore(_ rules: [DetectionRule]) throws -> DetectionRuleStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("detections.json")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        try encoder.encode(DetectionRuleFile(rules: rules)).write(to: url)
        return DetectionRuleStore(fileURL: url)
    }

    private func subject(_ uri: String, content: String = "Body:\nhello") -> DetectionSubject {
        DetectionSubject(uri: ObjectURI(uri)) { content }
    }

    private static let detects =
        #"{"detected": true, "events": [{"title": "Found", "detail": "Specifics"}]}"#
    private static let detectsNothing = #"{"detected": false, "events": []}"#

    @MainActor
    private func waitUntil(
        _ description: String, timeout: TimeInterval = 3,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for \(description)")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private func makeEngine(
        rules: [DetectionRule], mock: MockInference
    ) async throws -> DetectionEngine {
        let engine = DetectionEngine(store: try makeStore(rules), inference: mock)
        await engine.loadRules()
        return engine
    }

    private static func rule(_ name: String, enabled: Bool = true) -> DetectionRule {
        DetectionRule(id: name, name: name, symbolName: "calendar", enabled: enabled,
                      prompt: "criteria for \(name)")
    }

    @MainActor
    func testUnreadyLLMIsAQuietPanelStateAndCostsNoInference() async throws {
        let mock = MockInference()
        mock.ready = false
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let target = subject("imap://a")

        engine.detect(target)

        await waitUntil("unconfigured") { engine.state(for: target.uri) == .unconfigured }
        XCTAssertEqual(mock.callCount, 0)
    }

    @MainActor
    func testNoEnabledRulesIsReportedWithoutStartingAPass() async throws {
        let mock = MockInference()
        let engine = try await makeEngine(rules: [Self.rule("A", enabled: false)], mock: mock)
        let target = subject("imap://a")

        engine.detect(target)

        XCTAssertEqual(engine.state(for: target.uri), .noRules)
        XCTAssertEqual(mock.callCount, 0)
        XCTAssertFalse(engine.hasEnabledRules)
    }

    @MainActor
    func testAPassRunsEveryEnabledRuleSeriallyInStoreOrder() async throws {
        let mock = MockInference()
        mock.responses = [Self.detects, Self.detectsNothing]
        let engine = try await makeEngine(
            rules: [Self.rule("First"), Self.rule("Second"), Self.rule("Off", enabled: false)],
            mock: mock)
        let target = subject("imap://a")

        engine.detect(target)

        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }
        guard case .done(let outcome) = engine.state(for: target.uri) else {
            return XCTFail("expected a completed pass")
        }
        XCTAssertEqual(outcome.rules.map(\.ruleName), ["First", "Second"])
        XCTAssertEqual(outcome.rules[0].result, .detected([
            DetectionEvent(title: "Found", detail: "Specifics"),
        ]))
        XCTAssertEqual(outcome.rules[1].result, .none)
        XCTAssertEqual(outcome.cards.count, 1)
        XCTAssertEqual(outcome.cards.first?.ruleName, "First")
        XCTAssertEqual(outcome.cards.first?.symbolName, "calendar")
        XCTAssertEqual(
            mock.seenTokenLimits,
            [DetectionEngine.maxOutputTokens, DetectionEngine.maxOutputTokens])
        XCTAssertTrue(mock.seenPrompts[0].hasPrefix("criteria for First"))
        XCTAssertTrue(mock.seenPrompts[0].hasSuffix(DetectionContract.envelope))
    }

    @MainActor
    func testOneRuleFailingDoesNotAbandonThePass() async throws {
        let mock = MockInference()
        mock.responses = ["", "not a verdict at all", Self.detects]
        mock.failingCalls = [0]
        let engine = try await makeEngine(
            rules: [Self.rule("Throws"), Self.rule("Drifts"), Self.rule("Works")], mock: mock)
        let target = subject("imap://a")

        engine.detect(target)

        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }
        guard case .done(let outcome) = engine.state(for: target.uri) else {
            return XCTFail("expected a completed pass")
        }
        XCTAssertEqual(outcome.rules[0].result, .failed("mock inference failed"))
        XCTAssertEqual(
            outcome.rules[1].result, .failed("The model did not answer with a JSON verdict."))
        XCTAssertEqual(outcome.rules[2].result, .detected([
            DetectionEvent(title: "Found", detail: "Specifics"),
        ]))
        XCTAssertEqual(outcome.cards.count, 1)
    }

    @MainActor
    func testTheContentHandedToInferenceIsTheReducedContent() async throws {
        let mock = MockInference()
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let target = DetectionSubject(uri: ObjectURI("imap://a")) {
            """
            From: someone@example.com
            Subject: hello

            Body:
            The new text.

            > the quoted history
            """
        }

        engine.detect(target)

        await waitUntil("one call") { mock.callCount == 1 }
        let content = mock.seenContents[0]
        XCTAssertTrue(content.contains("The new text."))
        XCTAssertTrue(content.contains("Subject: hello"))
        XCTAssertFalse(content.contains("quoted history"))
    }

    @MainActor
    func testUnreadableContentIsAPassFailureNotACrash() async throws {
        struct Boom: Error, LocalizedError {
            var errorDescription: String? { "the server hung up" }
        }
        let mock = MockInference()
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let target = DetectionSubject(uri: ObjectURI("imap://a")) { throw Boom() }

        engine.detect(target)

        await waitUntil("failure") {
            if case .failed = engine.state(for: target.uri) { return true }
            return false
        }
        XCTAssertEqual(mock.callCount, 0)
    }

    @MainActor
    func testPublicationIsIncrementalWithAProgressLine() async throws {
        let mock = MockInference()
        mock.responses = [Self.detects, Self.detectsNothing]
        let engine = try await makeEngine(
            rules: [Self.rule("First"), Self.rule("Second")], mock: mock)
        let observer = RecordingObserver()
        engine.addObserver(observer)
        let target = subject("imap://a")

        engine.detect(target)
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }

        let checking = observer.states.compactMap { entry -> DetectionProgress? in
            guard case .checking(let progress) = entry.state else { return nil }
            return progress
        }
        XCTAssertTrue(checking.contains { $0.index == 1 && $0.ruleName == "First" })
        XCTAssertTrue(checking.contains { $0.index == 2 && $0.ruleName == "Second" })
        // The first rule's card is on screen while the second rule still runs.
        XCTAssertTrue(checking.contains { $0.ruleName == "Second" && $0.outcome.hasCards })
        XCTAssertEqual(
            DetectionPanelText.status(
                for: .checking(DetectionProgress(
                    index: 2, count: 3, ruleName: "Meeting request", outcome: DetectionOutcome()))),
            "Checking rule 2 of 3 — Meeting request…")
    }

    @MainActor
    func testABusyEngineSkipsTheWholePassAndNothingQueues() async throws {
        let gate = AsyncGate()
        let mock = MockInference()
        mock.gate = gate
        mock.responses = [Self.detects]
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let first = subject("imap://a")
        let second = subject("imap://b")

        engine.detect(first)
        await waitUntil("the pass to reach inference") { mock.callCount == 1 }
        engine.detect(second)

        XCTAssertEqual(engine.state(for: second.uri), .skipped)
        await gate.open()
        await waitUntil("the first pass to finish") {
            if case .done = engine.state(for: first.uri) { return true }
            return false
        }
        // No queue of any kind: the skipped object was never run, and stays
        // skipped until it is reselected.
        XCTAssertEqual(mock.callCount, 1)
        XCTAssertEqual(engine.state(for: second.uri), .skipped)

        engine.detect(second)
        await waitUntil("the reselected object to run") { mock.callCount == 2 }
    }

    /// The `42 §14.8` amendment (ADR-0131): while a pass is still **reading
    /// its content** — the stage that can hold a provider connection hostage —
    /// a newer selection cancels it and takes its place. The superseded object
    /// reads Skipped (uncached, so reselecting retries), the replacement runs
    /// to completion, and the abandoned source never reaches inference.
    @MainActor
    func testASelectionChangeDuringContentReadCancelsAndReplacesThePass() async throws {
        let mock = MockInference()
        mock.responses = [Self.detects]
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let sourceEntered = AsyncGate()
        let first = DetectionSubject(uri: ObjectURI("imap://big")) {
            await sourceEntered.open()
            // Stands in for the 18.6 MB body fetch; cancellation must be the
            // only way out.
            try await Task.sleep(for: .seconds(60))
            return "never delivered"
        }
        let second = subject("imap://b", content: "Body:\nsmall and fast")

        engine.detect(first)
        await sourceEntered.wait()
        engine.detect(second)

        // The superseded pass is attributably skipped, immediately.
        XCTAssertEqual(engine.state(for: first.uri), .skipped)
        await waitUntil("the replacement pass to finish") {
            if case .done = engine.state(for: second.uri) { return true }
            return false
        }
        // Only the replacement was inferred, on its own content.
        XCTAssertEqual(mock.callCount, 1)
        XCTAssertTrue(mock.seenContents[0].contains("small and fast"))
        // Skipped is not cached: the abandoned message retries on reselect.
        XCTAssertEqual(engine.state(for: first.uri), .skipped)
        engine.detect(first)
        if case .skipped = engine.state(for: first.uri) {
            XCTFail("reselecting the abandoned message must start a fresh pass")
        }
    }

    @MainActor
    func testRerequestingTheObjectAPassIsAlreadyRunningForIsNotASkip() async throws {
        let gate = AsyncGate()
        let mock = MockInference()
        mock.gate = gate
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let target = subject("imap://a")

        engine.detect(target)
        await waitUntil("the pass to reach inference") { mock.callCount == 1 }
        engine.detect(target)

        if case .skipped = engine.state(for: target.uri) {
            XCTFail("a reload republishing the shown object must not report itself skipped")
        }
        await gate.open()
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }
        XCTAssertEqual(mock.callCount, 1)
    }

    @MainActor
    func testACompletedPassIsCachedAndRepaintsWithoutInference() async throws {
        let mock = MockInference()
        mock.responses = [Self.detects]
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let target = subject("imap://a")

        engine.detect(target)
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }
        engine.detect(target)

        XCTAssertEqual(mock.callCount, 1)
        if case .done(let outcome) = engine.state(for: target.uri) {
            XCTAssertTrue(outcome.hasCards)
        } else {
            XCTFail("expected the cached outcome")
        }
    }

    @MainActor
    func testAnyRuleChangeClearsTheWholeCache() async throws {
        let mock = MockInference()
        let store = try makeStore([Self.rule("A")])
        let engine = DetectionEngine(store: store, inference: mock)
        await engine.loadRules()
        let target = subject("imap://a")

        engine.detect(target)
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }

        var edited = Self.rule("A")
        edited.prompt = "different criteria"
        _ = try await store.update(edited)
        engine.rulesDidChange()
        await waitUntil("the cache to clear") { engine.state(for: target.uri) == nil }

        engine.detect(target)
        await waitUntil("the re-run") { mock.callCount == 2 }
        XCTAssertTrue(mock.seenPrompts[1].hasPrefix("different criteria"))
    }

    @MainActor
    func testADefaultModelChangeClearsTheCache() async throws {
        let mock = MockInference()
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let target = subject("imap://a")

        engine.detect(target)
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }
        DetectionNotifications.postLLMDefaultModelDidChange()

        XCTAssertNil(engine.state(for: target.uri))
    }

    @MainActor
    func testRulesChangingMidPassPublishesButDoesNotCache() async throws {
        let gate = AsyncGate()
        let mock = MockInference()
        mock.gate = gate
        mock.responses = [Self.detects]
        let store = try makeStore([Self.rule("A")])
        let engine = DetectionEngine(store: store, inference: mock)
        await engine.loadRules()
        let target = subject("imap://a")

        engine.detect(target)
        await waitUntil("the pass to reach inference") { mock.callCount == 1 }
        var edited = Self.rule("A")
        edited.prompt = "edited mid-pass"
        _ = try await store.update(edited)
        await gate.open()
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }

        // Published (the owner sees what that pass found) but not cached, so the
        // edit-and-reselect loop re-runs against the new prompt.
        engine.detect(target)
        await waitUntil("the re-run") { mock.callCount == 2 }
    }

    @MainActor
    func testAPassCompletingAfterTheOwnerMovedOnStillCachesUnderItsOwnURI() async throws {
        let gate = AsyncGate()
        let mock = MockInference()
        mock.gate = gate
        mock.responses = [Self.detects]
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let observer = RecordingObserver()
        engine.addObserver(observer)
        let first = subject("imap://a")
        let second = subject("imap://b")

        engine.detect(first)
        await waitUntil("the pass to reach inference") { mock.callCount == 1 }
        engine.detect(second)
        await gate.open()
        await waitUntil("the first pass to finish") {
            if case .done = engine.state(for: first.uri) { return true }
            return false
        }

        // Every publication names the URI it belongs to, which is what lets a
        // panel ignore a pass that finished after its own selection changed.
        XCTAssertTrue(observer.states.allSatisfy { entry in
            if case .done = entry.state { return entry.uri == first.uri }
            return true
        })
        XCTAssertEqual(engine.state(for: second.uri), .skipped)
    }

    @MainActor
    func testPanelWordingForEveryQuietState() {
        XCTAssertEqual(DetectionPanelText.status(for: .noSelection), "No message selected")
        XCTAssertEqual(DetectionPanelText.status(for: .unsupported), "—")
        XCTAssertEqual(DetectionPanelText.status(for: .noRules), "No detection rules enabled")
        XCTAssertEqual(DetectionPanelText.status(for: .unconfigured), "LLM not configured")
        XCTAssertEqual(
            DetectionPanelText.status(for: .skipped),
            "Skipped — a detection was already running. Reselect to run.")
        XCTAssertEqual(
            DetectionPanelText.status(for: .done(DetectionOutcome())), "Nothing detected")
        let withCard = DetectionOutcome(rules: [
            DetectionRuleOutcome(
                rule: Self.rule("A"),
                result: .detected([DetectionEvent(title: "Found", detail: "")])),
        ])
        XCTAssertEqual(DetectionPanelText.status(for: .done(withCard)), "")
    }

    // MARK: - Slots ride the existing pass (`43 §5.3`, slice 2)

    /// The whole point of resolving slots inside the pass: they travel on
    /// `DetectionOutcome`, so the cache, the busy-skip rule and the
    /// abandon-on-cancel staging all apply to them for free.
    @MainActor
    func testSlotsResolveAgainstTheMessagesOwnDateAndRideTheCachedOutcome() async throws {
        let mock = MockInference()
        mock.responses = [#"""
            {"detected": true, "events": [{"title": "Meeting request",
             "detail": "Khoa proposes a call.",
             "slots": [{"start": "2026-08-04T13:00", "end": "2026-08-04T18:00",
                        "timezone": "PST", "phrase": "next week Tuesday after 1pm pst"}]}]}
            """#]
        let engine = try await makeEngine(rules: [Self.rule("Meeting request")], mock: mock)
        let target = subject(
            "imap://a",
            content: """
                IMAP MESSAGE
                From: khoa@example.test
                Date: 2026-08-01T09:00:00Z
                Body:
                Can we target next week Tuesday any time after 1pm pst.
                """)

        engine.detect(target)
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }
        guard case .done(let outcome) = engine.state(for: target.uri) else {
            return XCTFail("expected a completed pass")
        }
        let card = try XCTUnwrap(outcome.cards.first)
        XCTAssertEqual(card.slots.count, 1)
        let slot = try XCTUnwrap(card.slots.first)
        XCTAssertTrue(slot.isResolved)
        XCTAssertEqual(slot.phrase, "next week Tuesday after 1pm pst")
        XCTAssertEqual(slot.timeZoneIdentifier, "America/Los_Angeles")

        // Repainting from the cache keeps the slots — a second inference would
        // mean they were rebuilt rather than carried.
        engine.detect(target)
        XCTAssertEqual(mock.callCount, 1)
        guard case .done(let cached) = engine.state(for: target.uri) else {
            return XCTFail("expected the cached outcome")
        }
        XCTAssertEqual(cached.cards.first?.slots, card.slots)
    }

    /// A message whose proposal has no readable date must still produce a card,
    /// and no slot may be invented for a rule that reported none.
    @MainActor
    func testACardWithoutTimesCarriesNoSlots() async throws {
        let mock = MockInference()
        mock.responses = [Self.detects]
        let engine = try await makeEngine(rules: [Self.rule("A")], mock: mock)
        let target = subject("imap://a")

        engine.detect(target)
        await waitUntil("done") {
            if case .done = engine.state(for: target.uri) { return true }
            return false
        }
        guard case .done(let outcome) = engine.state(for: target.uri) else {
            return XCTFail("expected a completed pass")
        }
        XCTAssertTrue(outcome.hasCards)
        XCTAssertEqual(outcome.cards.first?.slots, [])
    }

    /// The kit hooks plan 43 added — and the two plan 49 added — are all
    /// **defaulted**, so no other provider had to change (`43 §6`, `49 §5`).
    ///
    /// The handshake nonetheless moved 7 → 8, and for a different reason than
    /// usual: plan 49 added a stored property to `ProviderCalendarEvent`, and a
    /// **layout** change to a public struct shared with separately-compiled
    /// bundles is exactly what the version gate is for (`49 §5.1`). Pinned as a
    /// literal here on purpose — the number is the contract a stale bundle is
    /// refused against; `testProviderAPIIsAtomicAcrossPlugins` pins the
    /// version-agnostic half.
    func testTheCalendarHooksAreAdditiveButTheStructLayoutBumpsTheHandshakeToEight() {
        // Only the FileSystem provider ships in this build, so it is the one
        // plugin the handshake is pinned against here.
        XCTAssertEqual(WPSKitInfo.apiVersion, 9)
        XCTAssertEqual(FileSystemPlugin.apiVersion, 9)
    }
}
