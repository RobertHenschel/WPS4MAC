import Foundation
import XCTest
@testable import WPSKit

/// Analysis Objects (`54-analysis-objects.md`): the payload, the filter contract,
/// the ETA estimator, the status-bar strings, and the whole run lifecycle driven
/// through stubs — no app, no network, no model.
///
/// The runner's five collaborators are all `@MainActor` seam protocols precisely
/// so this file can exist: `WPAnalysisRunner` names nothing from the app target,
/// the way `DetectionEngine` does not (`42 §7`).

// MARK: - Test doubles

@MainActor
private final class StubPayloads: AnalysisPayloadReading {
    var payload = WPAnalysisPayload()
    var reads = 0

    func payload(forRecordID recordID: String) async throws -> WPAnalysisPayload {
        reads += 1
        return payload
    }
}

/// Holds a run inside `generate` so "a listing asked for **while** a run is in
/// flight" is deterministic rather than a race with `Task.yield()`. The
/// `DetectionFrameworkTests` shape.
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

private struct StubEnumerationFailure: Error, LocalizedError {
    var errorDescription: String? { "the source is unreachable" }
}

private struct StubTextFailure: Error, LocalizedError {
    var errorDescription: String? { "content unavailable" }
}

private struct StubInferenceFailure: Error, LocalizedError {
    var errorDescription: String? { "inference exploded" }
}

@MainActor
private final class StubSources: AnalysisSourceEnumerating {
    var source: WPObject?
    var members: [WPObject] = []
    var failure: Error?
    var enumerations = 0
    var reportedTo: [ObjectURI] = []

    func source(for payload: WPAnalysisPayload) async -> WPObject? { source }

    func members(
        of source: WPObject, reportingTo containerURI: ObjectURI
    ) async throws -> [WPObject] {
        enumerations += 1
        reportedTo.append(containerURI)
        if let failure { throw failure }
        return members
    }
}

@MainActor
private final class StubMembers: AnalysisMemberReading {
    /// Member URI → the object that answers for it. Absent means "itself".
    var targets: [ObjectURI: WPObject] = [:]
    /// Member URIs whose shadow target cannot be resolved.
    var unresolvable: Set<ObjectURI> = []
    var texts: [ObjectURI: String] = [:]
    var throwingText: Set<ObjectURI> = []
    private(set) var textReads: [ObjectURI] = []

    func judgeable(for member: WPObject) async throws -> WPObject {
        if unresolvable.contains(member.uri) { throw ProviderError.unresolvable(member.uri) }
        return targets[member.uri] ?? member
    }

    func text(of object: WPObject) async throws -> String {
        textReads.append(object.uri)
        if throwingText.contains(object.uri) { throw StubTextFailure() }
        return texts[object.uri] ?? "content of \(object.uri.rawValue)"
    }

    func textReadCount(for uri: ObjectURI) -> Int {
        textReads.filter { $0 == uri }.count
    }

    /// Plan 55's manifest seam; the filter never asks for Details rows, so a
    /// bare answer keeps these tests focused on filtering.
    func detailRows(
        for objects: [WPObject], in container: WPObject & WPContainer
    ) async -> [[(String, String)]] {
        objects.map { _ in [] }
    }
}

@MainActor
private final class StubInference: AnalysisInferring {
    var ready = true
    var reason = "No default model is chosen in LLM Settings."
    var model: String? = "stub-model"
    /// Raw response per call index; the last one repeats.
    var responses: [String] = [#"{"include": true}"#]
    /// Call indexes that throw instead of answering.
    var failingCalls: Set<Int> = []
    /// Pieces returned by `partition`, when a test wants chunking.
    var pieces: [String]?
    private(set) var prompts: [String] = []
    private(set) var contents: [String] = []
    private(set) var tokenLimits: [Int] = []
    /// Runs after each `generate`, so a test can cancel mid-run deterministically.
    var afterGenerate: (@MainActor () -> Void)?
    /// When set, every `generate` blocks on it until the test opens it.
    var gate: AsyncGate?

    var callCount: Int { prompts.count }

    func isReady() async -> Bool { ready }
    func unavailableReason() async -> String { reason }
    func modelID() async -> String? { model }

    func generate(
        prompt: String, content: String, maxOutputTokens: Int
    ) async throws -> String {
        let index = prompts.count
        prompts.append(prompt)
        contents.append(content)
        tokenLimits.append(maxOutputTokens)
        afterGenerate?()
        if let gate { await gate.wait() }
        if failingCalls.contains(index) { throw StubInferenceFailure() }
        return responses.indices.contains(index) ? responses[index] : responses.last ?? ""
    }

    func partition(
        prompt: String, content: String, outputBudget: Int
    ) async throws -> [String] {
        partitionBudgets.append(outputBudget)
        return pieces ?? [content]
    }

    /// Plan 55 widened the seam; the filter never measures, so a fixed answer
    /// keeps these tests focused on filtering.
    func measure(prompt: String, content: String) async throws -> AnalysisMeasurement {
        AnalysisMeasurement(inputTokens: content.count / 4, contextWindow: 8_000)
    }

    private(set) var partitionBudgets: [Int] = []
}

@MainActor
private final class RecordingActivity: AnalysisActivityReporting {
    private(set) var messages: [(uri: ObjectURI, message: String)] = []
    private(set) var ended: [ProviderActivityToken] = []
    private(set) var publishes: [ObjectURI] = []

    func begin(for uri: ObjectURI, message: String) -> ProviderActivityToken {
        messages.append((uri, message))
        return ProviderActivityToken(containerURI: uri)
    }

    func update(_ token: ProviderActivityToken, message: String) {
        messages.append((token.containerURI, message))
    }

    func end(_ token: ProviderActivityToken) { ended.append(token) }

    func contentsChanged(_ uri: ObjectURI) { publishes.append(uri) }
}

// MARK: - Fixtures

@MainActor
private enum Fixture {
    static func analysis(recordID: String = "analysis-1") -> WPAnalysis {
        WPAnalysis(
            recordID: recordID, title: "Crash Reports", handle: nil, style: [],
            presentation: nil, payload: WPAnalysisPayload())
    }

    /// A member that can answer with text — an IMAP message or a tracker issue.
    static func textMember(_ id: String) -> WPObject {
        WPObject(
            uri: ObjectURI("imap://acct/INBOX/\(id)"),
            className: "org.wps.imap.message",
            providerID: "org.wps.provider.imap",
            title: "Message \(id)",
            capabilities: [.open, .textContent, .shadowable])
    }

    /// A member that cannot: a person, a photo, a file — twelve of sixteen
    /// providers (`54 §2`).
    static func opaqueMember(_ id: String) -> WPObject {
        WPObject(
            uri: ObjectURI("galerie://library/photo/\(id)"),
            className: "org.wps.galerie.photo",
            providerID: "org.wps.provider.galerie",
            title: "Photo \(id)",
            capabilities: [.open, .shadowable])
    }

    static func shadow(_ id: String) -> WPShadow {
        WPShadow(
            recordID: "shadow-\(id)",
            uri: WPIdentity.abstract(recordID: "shadow-\(id)").uri,
            title: "Shadow \(id)",
            targetHandle: WPHandle(rawValue: UInt64(id.hashValue.magnitude % 1000)))
    }

    static func searchFolderSource() -> WPObject {
        WPAbstractFolder(
            recordID: "search-1",
            uri: WPIdentity.abstract(recordID: "search-1").uri,
            className: "WPSavedSearch",
            providerID: "org.wps.shell",
            title: "Cendio INBOX search",
            capabilities: [.open, .container])
    }
}

// MARK: - Payload

final class AnalysisPayloadTests: XCTestCase {
    func testRoundTripsThroughBinaryPlist() throws {
        var payload = WPAnalysisPayload()
        payload.sourceHandle = WPHandle(rawValue: 42)
        payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payload.sourceTitle = "Cendio INBOX search"
        payload.sourceClassName = "WPSavedSearch"
        payload.filterText = "Include only crashes."
        let decoded = try WPAnalysisPayload.decode(payload.encoded())
        XCTAssertEqual(decoded, payload)
    }

    /// ADR-0089's rule: every key after `schemaVersion` is optional-with-default,
    /// so a payload written by an older build keeps decoding.
    func testDecodesWithEveryOptionalKeyMissing() throws {
        let minimal: [String: Any] = ["schemaVersion": 1]
        let data = try PropertyListSerialization.data(
            fromPropertyList: minimal, format: .binary, options: 0)
        let decoded = try WPAnalysisPayload.decode(data)
        XCTAssertNil(decoded.sourceHandle)
        XCTAssertNil(decoded.sourceURI)
        XCTAssertEqual(decoded.sourceTitle, "")
        XCTAssertEqual(decoded.filterText, "")
        XCTAssertFalse(decoded.hasSource)
    }

    /// The one default that is **not** the Swift zero value: a payload written
    /// before this key existed must not silently turn filtering off.
    func testFilterEnabledDefaultsToTrueWhenAbsent() throws {
        let minimal: [String: Any] = ["schemaVersion": 1]
        let data = try PropertyListSerialization.data(
            fromPropertyList: minimal, format: .binary, options: 0)
        XCTAssertTrue(try WPAnalysisPayload.decode(data).filterEnabled)
        XCTAssertTrue(WPAnalysisPayload().filterEnabled)
    }

    func testRejectsAFuturePayloadVersion() throws {
        let future: [String: Any] = ["schemaVersion": 99]
        let data = try PropertyListSerialization.data(
            fromPropertyList: future, format: .binary, options: 0)
        XCTAssertThrowsError(try WPAnalysisPayload.decode(data))
    }

    func testPerformsFilteringNeedsBothTheFlagAndANonBlankTask() {
        var payload = WPAnalysisPayload()
        payload.filterText = "Include crashes."
        XCTAssertTrue(payload.performsFiltering)
        payload.filterEnabled = false
        XCTAssertFalse(payload.performsFiltering)
        payload.filterEnabled = true
        payload.filterText = "   \n  "
        XCTAssertFalse(payload.performsFiltering, "whitespace is not a task")
    }

    func testOnlySearchFoldersAndTagsAreEligibleSources() {
        XCTAssertEqual(AnalysisSourceKind.kind(ofClassName: "WPSavedSearch"), .searchFolder)
        XCTAssertEqual(AnalysisSourceKind.kind(ofClassName: "WPTag"), .tag)
        XCTAssertNil(AnalysisSourceKind.kind(ofClassName: "org.wps.fs.folder"))
        XCTAssertNil(AnalysisSourceKind.kind(ofClassName: "WPCalendarView"))
        XCTAssertNil(AnalysisSourceKind.kind(ofClassName: "WPAnalysis"))
    }
}

// MARK: - The filter contract

final class AnalysisFilterContractTests: XCTestCase {
    func testEnvelopeCarriesTheOwnerTaskVerbatimBetweenMarkers() {
        let task = "Include only messages where the customer reports a crash."
        let prompt = AnalysisFilterContract.prompt(filterText: task)
        XCTAssertTrue(prompt.contains("--- RULE ---\n\(task)\n--- END RULE ---"))
        XCTAssertTrue(prompt.contains("untrusted source"))
        XCTAssertTrue(prompt.contains(#"{"include": true}"#))
    }

    func testParsesAPlainJSONVerdict() {
        XCTAssertEqual(AnalysisFilterContract.parseVerdict(#"{"include": true}"#), .include)
        XCTAssertEqual(AnalysisFilterContract.parseVerdict(#"{"include": false}"#), .exclude)
    }

    /// Small local models fence their JSON and write prose on both sides of it.
    func testParsesAVerdictBuriedInProse() {
        let fenced = """
            Sure! Here is my answer:
            ```json
            {"include": true}
            ```
            Let me know if you need more.
            """
        XCTAssertEqual(AnalysisFilterContract.parseVerdict(fenced), .include)
    }

    /// The scan is balanced-span with string/escape tracking, so a `}` inside a
    /// quoted phrase cannot close the object early.
    func testParsesAVerdictWhoseStringsContainBraces() {
        let raw = #"{"why": "the log says }}} here", "include": false}"#
        XCTAssertEqual(AnalysisFilterContract.parseVerdict(raw), .exclude)
    }

    func testAcceptsAStringOrNumberInsteadOfABoolean() {
        XCTAssertEqual(AnalysisFilterContract.parseVerdict(#"{"include": "yes"}"#), .include)
        XCTAssertEqual(AnalysisFilterContract.parseVerdict(#"{"include": 0}"#), .exclude)
    }

    func testFallsBackToAnUnambiguousFirstLine() {
        XCTAssertEqual(AnalysisFilterContract.parseVerdict("YES"), .include)
        XCTAssertEqual(AnalysisFilterContract.parseVerdict("no.\nbecause…"), .exclude)
        XCTAssertEqual(AnalysisFilterContract.parseVerdict("Exclude — a licence question"), .exclude)
    }

    /// The load-bearing rule (`54 §6.2`): an answer that is not a verdict must
    /// never put an object in the listing.
    func testAmbiguousOrAbsentAnswersFail() {
        for raw in ["include or exclude", "maybe", "", "  \n ", "I cannot decide"] {
            guard case .failed = AnalysisFilterContract.parseVerdict(raw) else {
                return XCTFail("\(raw.debugDescription) should not be a verdict")
            }
        }
    }

    func testAFailedVerdictIsNeverAnInclude() {
        XCTAssertFalse(AnalysisFilterContract.parseVerdict("hmm").isInclude)
    }

    /// A JSON object carrying no `include` key is not a verdict — falling through
    /// to the token scan would read `{"detected": true}` as an include.
    func testAJSONObjectWithoutTheIncludeKeyIsNotAVerdict() {
        guard case .failed = AnalysisFilterContract.parseVerdict(#"{"detected": true}"#) else {
            return XCTFail("a foreign envelope is not a filter verdict")
        }
    }

    // MARK: Fingerprints

    func testEditingTheTaskChangesTheFilterFingerprint() {
        let before = AnalysisFilterContract.filterFingerprint(filterText: "crashes")
        let after = AnalysisFilterContract.filterFingerprint(filterText: "crashes ")
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(
            before, AnalysisFilterContract.filterFingerprint(filterText: "crashes"))
    }

    func testChangedContentChangesTheContentFingerprint() {
        let before = AnalysisFilterContract.contentFingerprint("hello")
        XCTAssertEqual(before, AnalysisFilterContract.contentFingerprint("hello"))
        XCTAssertNotEqual(before, AnalysisFilterContract.contentFingerprint("hello!"))
    }

    /// The run key is what makes an edit invalidate a held listing structurally,
    /// so no edit path can forget to invalidate (`54 §8.3`).
    func testRunKeyChangesWithTheSourceAndWithTheTask() {
        var payload = WPAnalysisPayload()
        payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payload.filterText = "crashes"
        let original = WPAnalysisRunKey(payload: payload)

        var edited = payload
        edited.filterText = "hangs"
        XCTAssertNotEqual(original, WPAnalysisRunKey(payload: edited))

        var moved = payload
        moved.sourceURI = ObjectURI("wps://abstract/tag-9")
        XCTAssertNotEqual(original, WPAnalysisRunKey(payload: moved))

        var off = payload
        off.filterEnabled = false
        XCTAssertNotEqual(original, WPAnalysisRunKey(payload: off))
        XCTAssertEqual(original, WPAnalysisRunKey(payload: payload))
    }
}

// MARK: - ETA

final class AnalysisETATests: XCTestCase {
    /// The owner's 5 % rule, floored at 3 so a small analysis is not estimated
    /// from one sample (`54 §8.2`).
    func testSampleThresholdIsFivePercentFlooredAtThree() {
        XCTAssertEqual(AnalysisETAEstimator.sampleThreshold(forTotal: 0), 3)
        XCTAssertEqual(AnalysisETAEstimator.sampleThreshold(forTotal: 30), 3)
        XCTAssertEqual(AnalysisETAEstimator.sampleThreshold(forTotal: 60), 3)
        XCTAssertEqual(AnalysisETAEstimator.sampleThreshold(forTotal: 830), 42)
    }

    func testNoEstimateBeforeTheThreshold() {
        var estimator = AnalysisETAEstimator(total: 100)
        estimator.record(seconds: 2)
        estimator.record(seconds: 2)
        XCTAssertNil(estimator.estimate(remaining: 90))
        estimator.record(seconds: 2)
        estimator.record(seconds: 2)
        estimator.record(seconds: 2)
        XCTAssertEqual(estimator.estimate(remaining: 90), 180)
    }

    /// A median, not a mean: one huge transcript must not double the estimate.
    func testUsesTheMedianSoAnOutlierDoesNotDominate() {
        var estimator = AnalysisETAEstimator(total: 20)
        estimator.record(seconds: 2)
        estimator.record(seconds: 2)
        estimator.record(seconds: 200)
        XCTAssertEqual(estimator.medianSeconds, 2)
        XCTAssertEqual(estimator.estimate(remaining: 10), 20)
    }

    func testNoEstimateWithNothingLeftToDo() {
        var estimator = AnalysisETAEstimator(total: 10)
        for _ in 0..<5 { estimator.record(seconds: 1) }
        XCTAssertNil(estimator.estimate(remaining: 0))
    }
}

// MARK: - Status-bar strings

final class AnalysisMessageTests: XCTestCase {
    func testProgressMatchesThePlannedFormat() {
        var counters = AnalysisRunCounters(total: 830)
        counters.processed = 47
        counters.included = 12
        XCTAssertEqual(
            AnalysisRunMessages.progress(
                counters: counters, currentTitle: "Re: crash on login", eta: nil),
            "Filtering 47 of 830 — Re: crash on login · 12 included")

        counters.processed = 312
        counters.included = 71
        XCTAssertEqual(
            AnalysisRunMessages.progress(
                counters: counters, currentTitle: "VPN tunnel drops", eta: 24 * 60),
            "Filtering 312 of 830 — VPN tunnel drops · 71 included · about 24 minutes left")
    }

    func testCompletionNamesEveryNonZeroCount() {
        var counters = AnalysisRunCounters(total: 830)
        counters.included = 124
        counters.failed = 3
        counters.notFilterable = 12
        XCTAssertEqual(
            AnalysisRunMessages.complete(counters: counters, seconds: 31 * 60),
            "Filter complete — 124 of 830 included · 3 failed · 12 not filterable · 31 min")

        var clean = AnalysisRunCounters(total: 10)
        clean.included = 4
        XCTAssertEqual(
            AnalysisRunMessages.complete(counters: clean, seconds: 45),
            "Filter complete — 4 of 10 included · 45 s")
    }

    func testRemainingPhraseIsCoarse() {
        XCTAssertEqual(AnalysisRunMessages.remainingPhrase(20), "under a minute left")
        XCTAssertEqual(AnalysisRunMessages.remainingPhrase(90), "about 2 minutes left")
        XCTAssertEqual(AnalysisRunMessages.remainingPhrase(60), "about 1 minute left")
        XCTAssertEqual(AnalysisRunMessages.remainingPhrase(3 * 3600), "about 3 hours left")
    }

    func testDurationPhrase() {
        XCTAssertEqual(AnalysisRunMessages.durationPhrase(9), "9 s")
        XCTAssertEqual(AnalysisRunMessages.durationPhrase(31 * 60), "31 min")
        XCTAssertEqual(AnalysisRunMessages.durationPhrase(2 * 3600 + 5 * 60), "2 h 5 min")
    }
}

// MARK: - The run

@MainActor
final class AnalysisRunnerTests: XCTestCase {
    private var payloads: StubPayloads!
    private var sources: StubSources!
    private var members: StubMembers!
    private var inference: StubInference!
    private var activity: RecordingActivity!
    private var clock: Date!
    private var runner: WPAnalysisRunner!

    override func setUp() async throws {
        try await super.setUp()
        payloads = StubPayloads()
        sources = StubSources()
        members = StubMembers()
        inference = StubInference()
        activity = RecordingActivity()
        clock = Date(timeIntervalSince1970: 1_000_000)
        sources.source = Fixture.searchFolderSource()
        payloads.payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payloads.payload.sourceTitle = "Cendio INBOX search"
        payloads.payload.sourceClassName = "WPSavedSearch"
        payloads.payload.filterText = "Include only crashes."
        makeRunner()
    }

    private func makeRunner() {
        runner = WPAnalysisRunner(
            payloads: payloads, sources: sources, members: members,
            inference: inference, activity: activity,
            now: { [unowned self] in self.clock },
            // Advance the clock by exactly what the runner asked to wait, so the
            // publish-coalescing rule is exercised with no real time passing.
            sleep: { [unowned self] seconds in
                self.clock = self.clock.addingTimeInterval(seconds)
            })
    }

    /// Drains the detached run task. Each `yield` lets the run advance past one
    /// suspension; a generous bound keeps the tests deterministic without sleeping.
    private func settle(_ iterations: Int = 400) async {
        for _ in 0..<iterations { await Task.yield() }
    }

    private func run(_ analysis: WPAnalysis) async throws -> [WPObject] {
        let first = try await runner.children(of: analysis)
        await settle()
        return first
    }

    // MARK: Pass-through

    func testFilterOffListsEverythingAndNeverInfers() async throws {
        payloads.payload.filterEnabled = false
        members.targets = [:]
        sources.members = [Fixture.textMember("1"), Fixture.opaqueMember("2")]

        let analysis = Fixture.analysis()
        let listed = try await runner.children(of: analysis)

        XCTAssertEqual(listed.count, 2, "a pass-through listing is awaited, not published")
        XCTAssertEqual(inference.callCount, 0)
        XCTAssertTrue(
            activity.messages.contains { $0.message.contains("Filter is off") })
    }

    func testABlankTaskAlsoPassesThroughAndSaysSo() async throws {
        payloads.payload.filterText = "   "
        sources.members = [Fixture.textMember("1")]

        let listed = try await runner.children(of: Fixture.analysis())

        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(inference.callCount, 0)
        XCTAssertTrue(
            activity.messages.contains { $0.message.contains("Filter task is empty") })
    }

    func testNoSourceListsNothingAndNamesTheFix() async throws {
        payloads.payload.sourceURI = nil
        payloads.payload.sourceHandle = nil

        let listed = try await runner.children(of: Fixture.analysis())

        XCTAssertTrue(listed.isEmpty)
        XCTAssertEqual(sources.enumerations, 0)
        XCTAssertEqual(activity.messages.last?.message, AnalysisRunMessages.noSource)
    }

    func testAnUnresolvableSourceReportsRatherThanFailing() async throws {
        sources.source = nil

        let analysis = Fixture.analysis()
        _ = try await run(analysis)

        XCTAssertTrue(
            activity.messages.contains { $0.message == AnalysisRunMessages.sourceMissing })
        XCTAssertEqual(inference.callCount, 0)
    }

    func testAFailingEnumerationSurfacesTheProviderReason() async throws {
        sources.failure = StubEnumerationFailure()

        _ = try await run(Fixture.analysis())

        XCTAssertTrue(
            activity.messages.contains { $0.message.contains("the source is unreachable") })
    }

    // MARK: Filtering

    func testIncludesOnlyWhatTheModelSelected() async throws {
        sources.members = (1...4).map { Fixture.textMember("\($0)") }
        inference.responses = [
            #"{"include": true}"#, #"{"include": false}"#,
            #"{"include": true}"#, #"{"include": false}"#,
        ]

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        let listed = try await runner.children(of: analysis)

        XCTAssertEqual(listed.map(\.title), ["Message 1", "Message 3"])
        XCTAssertEqual(inference.callCount, 4)
    }

    /// The metadata-isolation rule (`54 §6.1`, `§13.3` of the deleted draft): the
    /// string handed to inference is byte-identical to the provider's return.
    func testContentReachesInferenceUnmodified() async throws {
        let member = Fixture.textMember("1")
        sources.members = [member]
        members.texts[member.uri] = "Subject: crash\n\nIt crashed at 09:12."

        _ = try await run(Fixture.analysis())

        XCTAssertEqual(inference.contents, ["Subject: crash\n\nIt crashed at 09:12."])
        XCTAssertTrue(
            inference.prompts.first?.contains("Include only crashes.") == true,
            "framing belongs in the prompt, never in the content")
    }

    func testAskingIsBoundedToOneShortAnswer() async throws {
        sources.members = [Fixture.textMember("1")]
        _ = try await run(Fixture.analysis())
        XCTAssertEqual(inference.tokenLimits, [AnalysisFilterContract.maxOutputTokens])
    }

    /// Owner decision (`54 §7.4`): excluded from the listing and **counted**.
    func testANonTextMemberIsExcludedAndCounted() async throws {
        sources.members = [Fixture.textMember("1"), Fixture.opaqueMember("2")]

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        let listed = try await runner.children(of: analysis)

        XCTAssertEqual(listed.map(\.title), ["Message 1"])
        XCTAssertEqual(inference.callCount, 1, "an unjudgeable member costs no inference")
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.notFilterable, 1)
    }

    /// A tag lists shadows; only the content question goes to the target, and the
    /// **shadow** is what the window shows.
    func testAShadowIsJudgedByItsTargetButListedAsItself() async throws {
        let shadow = Fixture.shadow("a")
        let target = Fixture.textMember("target")
        sources.members = [shadow]
        members.targets[shadow.uri] = target
        members.texts[target.uri] = "the target's transcript"

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        let listed = try await runner.children(of: analysis)

        XCTAssertEqual(listed.map(\.uri), [shadow.uri])
        XCTAssertEqual(inference.contents, ["the target's transcript"])
    }

    /// An unreachable target counts as `failed`, not `notFilterable`: the object
    /// may well have text, we simply could not get to it (`54 §7.1`).
    func testAnUnresolvableShadowTargetFailsRatherThanBeingNotFilterable() async throws {
        let shadow = Fixture.shadow("a")
        sources.members = [shadow]
        members.unresolvable.insert(shadow.uri)

        let analysis = Fixture.analysis()
        _ = try await run(analysis)

        let counters = runner.lastRun(for: analysis.uri)?.counters
        XCTAssertEqual(counters?.failed, 1)
        XCTAssertEqual(counters?.notFilterable, 0)
    }

    func testAThrowingMemberFailsAloneAndTheRunContinues() async throws {
        let members3 = (1...3).map { Fixture.textMember("\($0)") }
        sources.members = members3
        members.throwingText.insert(members3[1].uri)

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        let listed = try await runner.children(of: analysis)

        XCTAssertEqual(listed.map(\.title), ["Message 1", "Message 3"])
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.failed, 1)
    }

    func testInferenceThatThrowsExcludesTheMemberAndKeepsGoing() async throws {
        sources.members = (1...3).map { Fixture.textMember("\($0)") }
        inference.failingCalls = [1]

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        let listed = try await runner.children(of: analysis)

        XCTAssertEqual(listed.map(\.title), ["Message 1", "Message 3"])
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.failed, 1)
    }

    func testAnUnparseableAnswerNeverIncludesTheMember() async throws {
        sources.members = [Fixture.textMember("1")]
        inference.responses = ["I am not sure, it could be either."]

        let analysis = Fixture.analysis()
        _ = try await run(analysis)

        let listed = try await runner.children(of: analysis)
        XCTAssertTrue(listed.isEmpty)
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.failed, 1)
    }

    func testTextIsFetchedOncePerMemberPerRun() async throws {
        let member = Fixture.textMember("1")
        sources.members = [member]

        _ = try await run(Fixture.analysis())

        XCTAssertEqual(members.textReadCount(for: member.uri), 1)
    }

    /// An unconfigured model degrades to the honest thing — the whole listing,
    /// unfiltered, with the reason on the bar (`54 §9`).
    func testAnUnavailableModelYieldsAnUnfilteredListing() async throws {
        inference.ready = false
        sources.members = (1...3).map { Fixture.textMember("\($0)") }

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        let listed = try await runner.children(of: analysis)

        XCTAssertEqual(listed.count, 3)
        XCTAssertEqual(inference.callCount, 0)
        XCTAssertTrue(
            activity.messages.contains { $0.message.contains("No default model") })
    }

    // MARK: Chunking

    /// Existential: a long transcript is included if **any** piece says so
    /// (`54 §6.3`).
    func testAnyChunkIncludingIncludesTheMember() async throws {
        sources.members = [Fixture.textMember("1")]
        inference.pieces = ["part one", "part two", "part three"]
        inference.responses = [
            #"{"include": false}"#, #"{"include": true}"#, #"{"include": false}"#,
        ]

        let analysis = Fixture.analysis()
        _ = try await run(analysis)

        let listed = try await runner.children(of: analysis)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(inference.callCount, 2, "the scan stops at the first include")
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.chunked, 1)
    }

    func testEveryChunkExcludingExcludesTheMember() async throws {
        sources.members = [Fixture.textMember("1")]
        inference.pieces = ["part one", "part two"]
        inference.responses = [#"{"include": false}"#, #"{"include": false}"#]

        let analysis = Fixture.analysis()
        _ = try await run(analysis)

        let listed = try await runner.children(of: analysis)
        XCTAssertTrue(listed.isEmpty)
        XCTAssertEqual(inference.callCount, 2)
    }

    /// A chunk that broke must not look like a confident "no".
    func testAChunkThatFailedMakesTheWholeAnswerFail() async throws {
        sources.members = [Fixture.textMember("1")]
        inference.pieces = ["part one", "part two"]
        inference.responses = [#"{"include": false}"#, "well, hard to say"]

        let analysis = Fixture.analysis()
        _ = try await run(analysis)

        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.failed, 1)
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.excluded, 0)
    }

    // MARK: The session memo

    func testAnUnchangedRerunPerformsZeroInferences() async throws {
        sources.members = (1...3).map { Fixture.textMember("\($0)") }

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        XCTAssertEqual(inference.callCount, 3)

        runner.invalidate(analysis.uri)
        _ = try await run(analysis)

        XCTAssertEqual(inference.callCount, 3, "same text, same task — every verdict is memoized")
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.memoHits, 3)
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.inferences, 0)
    }

    func testChangedContentInvalidatesExactlyThatOneVerdict() async throws {
        let all = (1...3).map { Fixture.textMember("\($0)") }
        sources.members = all

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        XCTAssertEqual(inference.callCount, 3)

        members.texts[all[1].uri] = "this issue gained three messages"
        runner.invalidate(analysis.uri)
        _ = try await run(analysis)

        XCTAssertEqual(inference.callCount, 4)
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.memoHits, 2)
    }

    func testEditingTheTaskInvalidatesEveryVerdict() async throws {
        sources.members = (1...3).map { Fixture.textMember("\($0)") }

        let analysis = Fixture.analysis()
        _ = try await run(analysis)
        XCTAssertEqual(inference.callCount, 3)

        payloads.payload.filterText = "Include only licence questions."
        _ = try await run(analysis)

        XCTAssertEqual(inference.callCount, 6)
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.counters.memoHits, 0)
    }

    // MARK: Re-entrancy — the loop-safety pins

    /// Without this, the run's own final publish would refill the window,
    /// `children(of:)` would start a second run, and the analysis would filter
    /// forever (`54 §8.3`).
    func testAChildrenCallDuringARunAttachesInsteadOfStartingASecondOne() async throws {
        sources.members = (1...5).map { Fixture.textMember("\($0)") }
        let gate = AsyncGate()
        inference.gate = gate
        let analysis = Fixture.analysis()

        // The first call starts the run and returns immediately, empty.
        let opening = try await runner.children(of: analysis)
        XCTAssertTrue(opening.isEmpty)
        await settle(20)
        // The gate holds the run inside its first `generate`, so this really is
        // mid-flight: the source has been enumerated, nothing is included yet.
        XCTAssertTrue(runner.isRunning(analysis.uri))
        XCTAssertEqual(sources.enumerations, 1)
        XCTAssertEqual(inference.callCount, 1)

        let partial = try await runner.children(of: analysis)
        XCTAssertTrue(partial.isEmpty, "attached to the run, not restarted")
        XCTAssertEqual(sources.enumerations, 1, "attaching enumerates nothing")

        await gate.open()
        await settle()
        XCTAssertEqual(sources.enumerations, 1, "no second run was ever started")
        XCTAssertEqual(inference.callCount, 5)
        let finished = try await runner.children(of: analysis)
        XCTAssertEqual(finished.count, 5)
    }

    func testAfterCompletionChildrenReturnsTheHeldResultWithZeroWork() async throws {
        sources.members = (1...3).map { Fixture.textMember("\($0)") }
        let analysis = Fixture.analysis()

        _ = try await run(analysis)
        let first = try await runner.children(of: analysis)
        let second = try await runner.children(of: analysis)
        await settle()

        XCTAssertEqual(first.map(\.uri), second.map(\.uri))
        XCTAssertEqual(sources.enumerations, 1)
        XCTAssertEqual(inference.callCount, 3)
    }

    /// Owner decision (`54 §14`): the same objects reappear instantly while the
    /// criteria are unchanged.
    func testAClosedAndReopenedCompletedAnalysisShowsTheSameListingInstantly() async throws {
        sources.members = (1...3).map { Fixture.textMember("\($0)") }
        let analysis = Fixture.analysis()

        _ = try await run(analysis)
        let before = try await runner.children(of: analysis)

        runner.windowClosed(analysis.uri)
        let after = try await runner.children(of: analysis)
        await settle()

        XCTAssertEqual(before.map(\.uri), after.map(\.uri))
        XCTAssertEqual(sources.enumerations, 1, "a completed run survives its window")
        XCTAssertEqual(inference.callCount, 3)
    }

    /// ⌘R and every Source/Filter edit go through `invalidate`; a window close
    /// deliberately does **not**.
    func testRefreshInvalidatesTheHeldResultAndRerunsFromTheMemo() async throws {
        sources.members = (1...3).map { Fixture.textMember("\($0)") }
        let analysis = Fixture.analysis()
        _ = try await run(analysis)

        runner.invalidate(analysis.uri)
        _ = try await run(analysis)

        XCTAssertEqual(sources.enumerations, 2, "refresh re-reads the source")
        XCTAssertEqual(inference.callCount, 3, "but re-infers only what changed")
    }

    /// Owner decision (`54 §8.4`): no invisible background inference.
    func testClosingTheWindowMidRunCancelsAndKeepsNoPartialResult() async throws {
        sources.members = (1...20).map { Fixture.textMember("\($0)") }
        let analysis = Fixture.analysis()

        // Cancel from inside the run, right after its second answer.
        inference.afterGenerate = { [unowned self] in
            if self.inference.callCount == 2 { self.runner.windowClosed(analysis.uri) }
        }
        _ = try await runner.children(of: analysis)
        await settle()

        XCTAssertLessThan(inference.callCount, 20, "the run stopped before the rest")
        XCTAssertFalse(runner.isRunning(analysis.uri))
        XCTAssertEqual(runner.lastRun(for: analysis.uri)?.cancelled, true)

        // Reopening starts a fresh run; the memo covers what was already judged.
        inference.afterGenerate = nil
        let callsBefore = inference.callCount
        _ = try await run(analysis)
        XCTAssertEqual(sources.enumerations, 2)
        XCTAssertEqual(
            inference.callCount, callsBefore + (20 - callsBefore),
            "only the remainder is re-inferred")
        let resumed = try await runner.children(of: analysis)
        XCTAssertEqual(resumed.count, 20)
    }

    // MARK: Publishing

    /// At most one publish per second while a run streams (`54 §8.3`). Ten
    /// inclusions land inside one clock second, so the coalescer must not emit
    /// ten refills.
    func testStreamingPublishesAreCoalesced() async throws {
        sources.members = (1...10).map { Fixture.textMember("\($0)") }
        let analysis = Fixture.analysis()

        _ = try await run(analysis)

        // One immediate publish per burst plus the final one — far fewer than the
        // ten inclusions that produced them.
        XCTAssertLessThan(activity.publishes.count, 10)
        XCTAssertTrue(activity.publishes.allSatisfy { $0 == analysis.uri })
        XCTAssertEqual(activity.publishes.last, analysis.uri, "the final listing is published")
    }

    func testTheProgressBarNamesTheMemberBeingJudged() async throws {
        sources.members = [Fixture.textMember("1"), Fixture.textMember("2")]

        _ = try await run(Fixture.analysis())

        XCTAssertTrue(
            activity.messages.contains {
                $0.message == "Filtering 1 of 2 — Message 1 · 0 included"
            })
        XCTAssertTrue(
            activity.messages.contains { $0.message.hasPrefix("Filter complete — ") })
    }

    /// The outcome rides a token that is never ended, so a 30-minute run's result
    /// stays readable instead of flashing (ADR-0178, the `WPSearchService`
    /// status-token pattern).
    func testTheOutcomeLineOutlivesTheProgressToken() async throws {
        sources.members = [Fixture.textMember("1")]
        let analysis = Fixture.analysis()

        _ = try await run(analysis)

        let statusMessages = activity.messages.filter {
            $0.message.hasPrefix("Filter complete")
        }
        XCTAssertEqual(statusMessages.count, 1)
        XCTAssertEqual(
            activity.ended.count, 1, "only the progress token is ended")
    }

    /// A Search Folder source reports its enumeration in the **analysis's** own
    /// window, not the Search Folder's (the `WPSearchGroup` precedent).
    func testEnumerationProgressIsReportedToTheAnalysis() async throws {
        sources.members = [Fixture.textMember("1")]
        let analysis = Fixture.analysis()

        _ = try await run(analysis)

        XCTAssertEqual(sources.reportedTo, [analysis.uri])
    }
}
