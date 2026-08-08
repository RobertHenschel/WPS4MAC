import Foundation
import XCTest
@testable import WPSKit

/// Analysis Reports (`55-analysis-report.md`): the caching contract that is the
/// whole point of the plan, the report contract, the length policy, the pane's
/// state machine, and the HTML sanitizer.
///
/// The sanitizer suite is the heavy one on purpose — it is the report's actual
/// security boundary, and the pane it feeds is owner-verified view code.

// MARK: - Test doubles

@MainActor
private final class ReportStubPayloads: AnalysisPayloadReading {
    var payload = WPAnalysisPayload()
    func payload(forRecordID recordID: String) async throws -> WPAnalysisPayload { payload }
}

private struct ReportStubFailure: Error, LocalizedError {
    var errorDescription: String? { "the model gave up" }
}

@MainActor
private final class ReportStubSources: AnalysisSourceEnumerating {
    var source: WPObject?
    var members: [WPObject] = []
    var enumerations = 0

    func source(for payload: WPAnalysisPayload) async -> WPObject? { source }

    func members(
        of source: WPObject, reportingTo containerURI: ObjectURI
    ) async throws -> [WPObject] {
        enumerations += 1
        return members
    }
}

@MainActor
private final class ReportStubMembers: AnalysisMemberReading {
    var texts: [ObjectURI: String] = [:]
    var throwingText: Set<ObjectURI> = []
    private(set) var textReads: [ObjectURI] = []

    func judgeable(for member: WPObject) async throws -> WPObject { member }

    func text(of object: WPObject) async throws -> String {
        textReads.append(object.uri)
        if throwingText.contains(object.uri) { throw ReportStubFailure() }
        return texts[object.uri] ?? "content of \(object.uri.rawValue)"
    }

    /// The Details columns the manifest is built from (`55 §17`).
    var rows: [ObjectURI: [(String, String)]] = [:]
    private(set) var detailRowRequests = 0

    func detailRows(
        for objects: [WPObject], in container: WPObject & WPContainer
    ) async -> [[(String, String)]] {
        detailRowRequests += 1
        return objects.map { rows[$0.uri] ?? [("Object Class", "Tracker Issue")] }
    }
}

/// Answers the filter with a verdict and the report with HTML, telling the two
/// apart by which prompt arrived — the runner drives both through one seam.
@MainActor
private final class ReportStubInference: AnalysisInferring {
    var ready = true
    var reason = "No default model is chosen in LLM Settings."
    var model: String? = "stub-model"
    var contextWindow = 8_000
    /// Tokens are stubbed as "characters ÷ 4", so a test controls fitting by
    /// making its content long.
    var inputTokensPerCharacter = 0.25
    /// Answers for the **final** prompt, by call index; the last repeats.
    var reportResponses: [String] = ["<h2>Report</h2><p>Body</p>"]
    /// Answers for **map/reduce** prompts.
    var noteResponse = "note"
    /// Forced partitioning of the report content, when a test wants map-reduce.
    var reportPieces: [String]?
    /// A second round of partitioning for the reduce loop; nil means the notes
    /// fit and the final answer follows.
    var reducePieces: [String]?
    var failingReportCalls: Set<Int> = []

    private(set) var filterCalls = 0
    private(set) var mapCalls: [String] = []
    private(set) var reduceCalls: [String] = []
    private(set) var finalCalls: [String] = []
    private(set) var finalPrompts: [String] = []
    private(set) var mapPrompts: [String] = []
    private(set) var finalBudgets: [Int] = []
    private(set) var partitionBudgets: [Int] = []
    private var reducePartitions = 0

    var reportCalls: Int { mapCalls.count + reduceCalls.count + finalCalls.count }

    func isReady() async -> Bool { ready }
    func unavailableReason() async -> String { reason }
    func modelID() async -> String? { model }

    func generate(
        prompt: String, content: String, maxOutputTokens: Int
    ) async throws -> String {
        if prompt.contains("belongs in a filtered subset") {
            filterCalls += 1
            return #"{"include": true}"#
        }
        if prompt.contains("preparing part") {
            mapCalls.append(content)
            mapPrompts.append(prompt)
            return noteResponse
        }
        if prompt.contains("combining notes") {
            reduceCalls.append(content)
            return noteResponse
        }
        let index = finalCalls.count
        finalCalls.append(content)
        finalPrompts.append(prompt)
        finalBudgets.append(maxOutputTokens)
        if failingReportCalls.contains(index) { throw ReportStubFailure() }
        return reportResponses.indices.contains(index)
            ? reportResponses[index] : reportResponses.last ?? ""
    }

    func partition(
        prompt: String, content: String, outputBudget: Int
    ) async throws -> [String] {
        guard !prompt.contains("belongs in a filtered subset") else { return [content] }
        partitionBudgets.append(outputBudget)
        // The reduce loop re-partitions; the second call is the one that decides
        // whether the notes fit.
        if !mapCalls.isEmpty {
            reducePartitions += 1
            if let pieces = reducePieces, reducePartitions == 1 { return pieces }
            return [content]
        }
        return reportPieces ?? [content]
    }

    func measure(prompt: String, content: String) async throws -> AnalysisMeasurement {
        AnalysisMeasurement(
            inputTokens: Int(Double(content.count) * inputTokensPerCharacter),
            contextWindow: contextWindow)
    }
}

@MainActor
private final class ReportStubActivity: AnalysisActivityReporting {
    private(set) var messages: [String] = []

    func begin(for uri: ObjectURI, message: String) -> ProviderActivityToken {
        messages.append(message)
        return ProviderActivityToken(containerURI: uri)
    }

    func update(_ token: ProviderActivityToken, message: String) { messages.append(message) }
    func end(_ token: ProviderActivityToken) {}
    func contentsChanged(_ uri: ObjectURI) {}
}

@MainActor
private enum ReportFixture {
    static func analysis() -> WPAnalysis {
        WPAnalysis(
            recordID: "analysis-1", title: "Crash Reports", handle: nil, style: [],
            presentation: nil, payload: WPAnalysisPayload())
    }

    static func member(_ id: String) -> WPObject {
        WPObject(
            uri: ObjectURI("imap://acct/INBOX/\(id)"),
            className: "org.wps.imap.message",
            providerID: "org.wps.provider.imap",
            title: "Message \(id)",
            capabilities: [.open, .textContent, .shadowable])
    }

    static func opaque(_ id: String) -> WPObject {
        WPObject(
            uri: ObjectURI("galerie://library/photo/\(id)"),
            className: "org.wps.galerie.photo",
            providerID: "org.wps.provider.galerie",
            title: "Photo \(id)",
            capabilities: [.open])
    }

    static func source() -> WPObject {
        WPAbstractFolder(
            recordID: "search-1",
            uri: WPIdentity.abstract(recordID: "search-1").uri,
            className: "WPSavedSearch", providerID: "org.wps.shell",
            title: "Cendio INBOX search", capabilities: [.open, .container])
    }
}

// MARK: - Identity: the caching contract (`55 §4`, `§14`)

final class AnalysisReportIdentityTests: XCTestCase {
    /// **The rule the whole plan exists for.** The run key's derivation must not
    /// read `analysisText`, or editing the report task would re-run the filter.
    func testEditingTheAnalysisTaskLeavesTheRunKeyUnchanged() {
        var payload = WPAnalysisPayload()
        payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payload.filterText = "Include only crashes."
        let before = WPAnalysisRunKey(payload: payload)

        payload.analysisText = "Group these by component."
        XCTAssertEqual(before, WPAnalysisRunKey(payload: payload))

        payload.analysisText = "Something else entirely."
        XCTAssertEqual(before, WPAnalysisRunKey(payload: payload))
    }

    func testTheReportKeyChangesWithTheTask() {
        let members = [(uri: ObjectURI("a"), contentFingerprint: "f1")]
        let first = WPAnalysisReportKey(task: "Group by component.", members: members)
        XCTAssertEqual(
            first, WPAnalysisReportKey(task: "Group by component.", members: members))
        XCTAssertNotEqual(
            first, WPAnalysisReportKey(task: "Group by customer.", members: members))
    }

    /// A re-filter that keeps the same objects with the same text is a cache
    /// hit — that is what makes ⌘R instant (owner decision 3).
    func testTheReportKeyChangesWithTheMembersAndTheirContent() {
        let task = "Group by component."
        let base = [
            (uri: ObjectURI("a"), contentFingerprint: "f1"),
            (uri: ObjectURI("b"), contentFingerprint: "f2"),
        ]
        let key = WPAnalysisReportKey(task: task, members: base)
        XCTAssertEqual(key, WPAnalysisReportKey(task: task, members: base))

        let changedContent = [
            (uri: ObjectURI("a"), contentFingerprint: "f1"),
            (uri: ObjectURI("b"), contentFingerprint: "CHANGED"),
        ]
        XCTAssertNotEqual(key, WPAnalysisReportKey(task: task, members: changedContent))

        let fewer = [(uri: ObjectURI("a"), contentFingerprint: "f1")]
        XCTAssertNotEqual(key, WPAnalysisReportKey(task: task, members: fewer))

        // Order is part of the identity: the listing order is what the report is
        // written against.
        XCTAssertNotEqual(
            key, WPAnalysisReportKey(task: task, members: base.reversed()))
    }

    func testTheTaskFingerprintIgnoresSurroundingWhitespace() {
        XCTAssertEqual(
            AnalysisReportContract.taskFingerprint("Group by component."),
            AnalysisReportContract.taskFingerprint("  Group by component.\n"))
    }
}

// MARK: - The report contract

final class AnalysisReportContractTests: XCTestCase {
    func testAllThreePromptsCarryTheTaskVerbatim() {
        let task = "Group these by the component that crashed."
        for prompt in [
            AnalysisReportContract.mapPrompt(task: task, part: 2, of: 5),
            AnalysisReportContract.reducePrompt(task: task, round: 1),
            AnalysisReportContract.finalPrompt(task: task),
        ] {
            XCTAssertTrue(
                prompt.contains("--- TASK ---\n\(task)\n--- END TASK ---"),
                "the task must reach every stage, or the map step loses what it needs")
            XCTAssertTrue(prompt.contains("untrusted source material"))
        }
    }

    func testTheFinalPromptAsksForAFragmentAndNamesWhatIsRemoved() {
        let prompt = AnalysisReportContract.finalPrompt(task: "x")
        XCTAssertTrue(prompt.contains("ONLY an HTML fragment"))
        XCTAssertTrue(prompt.contains("no code fences"))
        XCTAssertTrue(prompt.contains("images"))
    }

    /// Plan 54 `§6.1`'s isolation rule, applied per block: the boundary is
    /// framework text, everything between boundaries is the provider's.
    func testMemberBlocksFenceContentWithoutAlteringIt() {
        let text = "Subject: crash\n\n===== not a real boundary =====\nbody"
        let blocks = AnalysisReportContract.blocks([
            (title: "One", text: text), (title: "Two", text: "second"),
        ])
        XCTAssertTrue(blocks.contains("===== OBJECT 1 OF 2: One ====="))
        XCTAssertTrue(blocks.contains("===== OBJECT 2 OF 2: Two ====="))
        XCTAssertTrue(blocks.contains(text), "content is passed through byte-identically")
    }

    // MARK: The object manifest (`55 §17`)

    func testTheManifestIsATableOfEveryObject() {
        let rows = [
            AnalysisReportContract.ManifestRow(
                index: 1, title: "Subcluster question",
                fields: [("Status", "resolved"), ("Organization", "Cendio")]),
            AnalysisReportContract.ManifestRow(
                index: 2, title: "Fråga om att välja subcluster",
                fields: [("Status", "open"), ("Organization", "Linköpings")]),
        ]
        let table = AnalysisReportContract.manifest(rows)
        XCTAssertTrue(table.contains("# | Title | Status | Organization"))
        XCTAssertTrue(table.contains("1 | Subcluster question | resolved | Cendio"))
        XCTAssertTrue(
            table.contains("2 | Fråga om att välja subcluster | open | Linköpings"))
    }

    /// A heterogeneous kept set (a Tag source) can mix providers, so the columns
    /// are the union and a missing cell is blank rather than shifting the row.
    func testTheManifestUnionsColumnsAcrossObjects() {
        let rows = [
            AnalysisReportContract.ManifestRow(
                index: 1, title: "A", fields: [("Status", "open")]),
            AnalysisReportContract.ManifestRow(
                index: 2, title: "B", fields: [("Queue", "support")]),
        ]
        let table = AnalysisReportContract.manifest(rows)
        XCTAssertTrue(table.contains("# | Title | Status | Queue"))
        XCTAssertTrue(table.contains("1 | A | open | "))
        XCTAssertTrue(table.contains("2 | B |  | support"))
    }

    /// A title containing a pipe or a newline must not be able to forge a row.
    func testManifestCellsCannotForgeRows() {
        let rows = [
            AnalysisReportContract.ManifestRow(
                index: 1, title: "evil | 99 | fake\nsecond line", fields: [])
        ]
        let table = AnalysisReportContract.manifest(rows)
        XCTAssertEqual(table.components(separatedBy: "\n").count, 3, "header, rule, one row")
        XCTAssertFalse(table.contains("evil | 99"))
    }

    /// **The fix for the reported failure.** Asked to "count the issues and list
    /// their titles" over 7 tracker issues, the model answered "2" and named two
    /// email greetings, because chunking had left most parts with no object
    /// header in them. The count is now stated as a fact and every title is in
    /// the prompt, so nothing has to be inferred from prose.
    func testTheManifestSectionStatesTheCountAsAFact() {
        let rows = (1...7).map {
            AnalysisReportContract.ManifestRow(
                index: $0, title: "Issue \($0)", fields: [])
        }
        let section = AnalysisReportContract.manifestSection(rows)
        XCTAssertTrue(section.contains("the 7 objects the analysis covers, exactly"))
        XCTAssertTrue(section.contains("--- OBJECTS (7) ---"))
        XCTAssertTrue(section.contains("Use this table for any count, title"))
        for index in 1...7 { XCTAssertTrue(section.contains("Issue \(index)")) }
    }

    func testAnEmptyManifestAddsNothing() {
        XCTAssertEqual(AnalysisReportContract.manifestSection([]), "")
        XCTAssertEqual(AnalysisReportContract.manifest([]), "")
    }

    func testEveryPromptCarriesTheManifest() {
        let rows = [
            AnalysisReportContract.ManifestRow(index: 1, title: "Only issue", fields: [])
        ]
        for prompt in [
            AnalysisReportContract.finalPrompt(task: "x", manifest: rows),
            AnalysisReportContract.mapPrompt(
                task: "x", part: 1, of: 2, covering: rows, manifest: rows),
            AnalysisReportContract.reducePrompt(task: "x", round: 1, manifest: rows),
        ] {
            XCTAssertTrue(prompt.contains("--- OBJECTS (1) ---"))
            XCTAssertTrue(prompt.contains("Only issue"))
        }
    }

    /// A map part must not count — it sees a fraction of the objects, and its
    /// guess used to become the reported total.
    func testTheMapPromptNamesItsObjectsAndForbidsCounting() {
        let all = (1...3).map {
            AnalysisReportContract.ManifestRow(index: $0, title: "Issue \($0)", fields: [])
        }
        let prompt = AnalysisReportContract.mapPrompt(
            task: "x", part: 2, of: 3, covering: [all[1]], manifest: all)
        XCTAssertTrue(prompt.contains("This part contains 1 of them: #2 Issue 2."))
        XCTAssertTrue(prompt.contains("Do not count the objects yourself"))
    }

    // MARK: Object-aligned parts (`55 §17`)

    /// The heart of the fix: a part boundary never falls inside a transcript, so
    /// every part begins with an object header.
    func testPartsAreWholeObjects() {
        let members = (1...6).map {
            (title: "Issue \($0)", text: String(repeating: "x", count: 400))
        }
        let rows = members.enumerated().map {
            AnalysisReportContract.ManifestRow(
                index: $0.offset + 1, title: $0.element.title, fields: [])
        }
        let parts = AnalysisReportContract.parts(
            members, rows: rows, characterBudget: 900)

        XCTAssertGreaterThan(parts.count, 1, "600 chars each cannot fit one 900-char part")
        for part in parts {
            XCTAssertTrue(
                part.content.hasPrefix("===== OBJECT "),
                "every part starts at an object boundary")
            XCTAssertEqual(
                part.content.components(separatedBy: "===== OBJECT ").count - 1,
                part.rows.count,
                "a part's row list matches the blocks it actually holds")
        }
        // Nothing is lost and nothing is duplicated.
        XCTAssertEqual(parts.flatMap(\.rows).map(\.index), Array(1...6))
    }

    func testAnObjectLargerThanTheBudgetGetsItsOwnPart() {
        let members = [
            (title: "Small", text: "x"),
            (title: "Huge", text: String(repeating: "y", count: 5_000)),
            (title: "Also small", text: "z"),
        ]
        let rows = members.enumerated().map {
            AnalysisReportContract.ManifestRow(
                index: $0.offset + 1, title: $0.element.title, fields: [])
        }
        let parts = AnalysisReportContract.parts(
            members, rows: rows, characterBudget: 1_000)
        XCTAssertEqual(parts.first { $0.rows.contains { $0.title == "Huge" } }?.rows.count, 1)
        XCTAssertEqual(parts.flatMap(\.rows).count, 3)
    }

    func testEverythingFittingIsOnePart() {
        let members = [(title: "A", text: "short"), (title: "B", text: "short")]
        let rows = members.enumerated().map {
            AnalysisReportContract.ManifestRow(
                index: $0.offset + 1, title: $0.element.title, fields: [])
        }
        XCTAssertEqual(
            AnalysisReportContract.parts(members, rows: rows, characterBudget: 10_000).count,
            1)
    }

    /// The budget comes from the tokenizer's own ratio for this content, not a
    /// guessed constant.
    func testTheCharacterBudgetFollowsTheMeasuredRatio() {
        // 4 characters per token, 8k window, 2k reserved, 128 headroom.
        let budget = AnalysisReportContract.characterBudget(
            contentCharacters: 40_000, inputTokens: 10_000, contextWindow: 8_000,
            reserve: 2_000)
        // (8000 - 2000 - 128) tokens × 4 chars × 0.85 safety
        XCTAssertEqual(budget, Int(Double(5_872) * 4.0 * 0.85))
    }

    func testTheCharacterBudgetIsNeverDegenerate() {
        XCTAssertGreaterThanOrEqual(
            AnalysisReportContract.characterBudget(
                contentCharacters: 10, inputTokens: 10_000, contextWindow: 8_000,
                reserve: 7_900),
            1)
    }

    // MARK: Extraction

    func testExtractsAPlainFragment() {
        XCTAssertEqual(
            AnalysisReportContract.extractHTML(from: "  <h2>Hi</h2>  "), "<h2>Hi</h2>")
    }

    func testStripsACodeFence() {
        let fenced = "```html\n<h2>Hi</h2>\n```"
        XCTAssertEqual(AnalysisReportContract.extractHTML(from: fenced), "<h2>Hi</h2>")
    }

    func testUnwrapsAWholeDocument() {
        let document = "<!DOCTYPE html><html><head><title>x</title></head>"
            + "<body><h2>Hi</h2></body></html>"
        XCTAssertEqual(AnalysisReportContract.extractHTML(from: document), "<h2>Hi</h2>")
    }

    func testUnwrapsABodyWithAttributesAndNoCloseTag() {
        let document = "<body class=\"x\"><p>Hi</p>"
        XCTAssertEqual(AnalysisReportContract.extractHTML(from: document), "<p>Hi</p>")
    }

    /// An empty answer is a **failed** report, never an empty pane pretending to
    /// be one.
    func testEmptyOutputIsNotAReport() {
        XCTAssertNil(AnalysisReportContract.extractHTML(from: "   \n  "))
        XCTAssertNil(AnalysisReportContract.extractHTML(from: "```\n\n```"))
        XCTAssertNil(AnalysisReportContract.extractHTML(from: "<body></body>"))
    }

    // MARK: Length policy (`55 §6.3`, owner decision 4)

    /// The report's length is **not** framework-limited: the final generation
    /// gets everything the context has left.
    func testTheOutputBudgetIsAllRemainingContext() {
        XCTAssertEqual(
            AnalysisReportContract.outputBudget(inputTokens: 1_000, contextWindow: 8_000),
            8_000 - 1_000 - AnalysisReportContract.headroomTokens)
    }

    func testTheOutputBudgetNeverGoesBelowItsFloor() {
        XCTAssertEqual(
            AnalysisReportContract.outputBudget(inputTokens: 7_990, contextWindow: 8_000),
            AnalysisReportContract.minimumOutputBudget)
    }

    /// The one number left, and it is *input* policy: pack the content right up
    /// to the window and the model has no room to answer — a hidden length
    /// limit, which is exactly what the owner declined.
    func testThePackingReserveIsAQuarterOfTheContextWindow() {
        XCTAssertEqual(
            AnalysisReportContract.packingReserve(contextWindow: 8_000), 2_000)
        XCTAssertEqual(
            AnalysisReportContract.packingReserve(contextWindow: 100),
            AnalysisReportContract.minimumOutputBudget)
    }
}

// MARK: - Pane routing and messages

final class AnalysisReportRoutingTests: XCTestCase {
    @MainActor
    func testTheReportPaneIsOfferedForANonTemplateAnalysisOnly() {
        let analysis = ReportFixture.analysis()
        XCTAssertTrue(AnalysisPaneRouting.offersReport(for: analysis))

        let template = WPAnalysis(
            recordID: "t", title: "Analysis", handle: nil, style: [.template],
            presentation: nil, payload: WPAnalysisPayload())
        XCTAssertFalse(AnalysisPaneRouting.offersReport(for: template))

        let folder = WPAbstractFolder(
            recordID: "x", uri: ObjectURI("wps://abstract/x"), className: "WPTag",
            providerID: "org.wps.shell", title: "Tag", capabilities: [.container])
        XCTAssertFalse(AnalysisPaneRouting.offersReport(for: folder))
    }

    /// Owner decision 1: a written task makes the split view the default.
    @MainActor
    func testTheDefaultViewFlipsWithAWrittenTask() {
        var payload = WPAnalysisPayload()
        let plain = WPAnalysis(
            recordID: "a", title: "A", handle: nil, style: [], presentation: nil,
            payload: payload)
        XCTAssertEqual(plain.defaultViewMode, .details)

        payload.analysisText = "Group by component."
        let reporting = WPAnalysis(
            recordID: "a", title: "A", handle: nil, style: [], presentation: nil,
            payload: payload)
        XCTAssertEqual(reporting.defaultViewMode, .pane(AnalysisPaneRouting.paneID))

        payload.analysisText = "   \n "
        let blank = WPAnalysis(
            recordID: "a", title: "A", handle: nil, style: [], presentation: nil,
            payload: payload)
        XCTAssertEqual(blank.defaultViewMode, .details, "whitespace is not a task")
    }

    /// The pure half of the reported bug's fix: one rule, so the object and the
    /// workspace cannot disagree about when the split view is the default.
    func testTheDefaultViewModeRuleIsOneFunction() {
        XCTAssertEqual(
            AnalysisPaneRouting.defaultViewMode(producesReport: true),
            .pane(AnalysisPaneRouting.paneID))
        XCTAssertEqual(
            AnalysisPaneRouting.defaultViewMode(producesReport: false), .details)
    }

    func testStatusStrings() {
        XCTAssertEqual(AnalysisReportMessages.analysing(count: 124), "Analysing 124 objects…")
        XCTAssertEqual(AnalysisReportMessages.analysing(count: 1), "Analysing 1 object…")
        XCTAssertEqual(
            AnalysisReportMessages.analysingPart(count: 124, part: 2, of: 5),
            "Analysing 124 objects — part 2 of 5…")
        XCTAssertEqual(
            AnalysisReportMessages.combining(round: 1), "Combining notes — round 1…")
        XCTAssertEqual(
            AnalysisReportMessages.ready(count: 124, seconds: 41), "Report ready — 124 objects · 41 s")
        XCTAssertEqual(
            AnalysisReportMessages.failed("no model"), "Report failed — no model")
    }

    func testTheCaptionNamesOnlyWhatApplies() {
        let plain = AnalysisLastReport(
            finishedAt: Date(), seconds: 41, objectCount: 124, notAnalysable: 0,
            parts: 1, modelID: "gemma-4-e4b-it-4bit", failure: nil)
        XCTAssertEqual(
            AnalysisReportMessages.caption(plain),
            "124 objects · gemma-4-e4b-it-4bit · 41 s")

        let condensed = AnalysisLastReport(
            finishedAt: Date(), seconds: 41, objectCount: 124, notAnalysable: 3,
            parts: 5, modelID: "gemma-4-e4b-it-4bit", failure: nil)
        XCTAssertEqual(
            AnalysisReportMessages.caption(condensed),
            "124 objects · gemma-4-e4b-it-4bit · 41 s · condensed in 5 parts · 3 not analysable")
    }
}

// MARK: - The run (the caching contract, end to end)

@MainActor
final class AnalysisReportRunnerTests: XCTestCase {
    private var payloads: ReportStubPayloads!
    private var sources: ReportStubSources!
    private var members: ReportStubMembers!
    private var inference: ReportStubInference!
    private var activity: ReportStubActivity!
    private var clock: Date!
    private var runner: WPAnalysisRunner!

    override func setUp() async throws {
        try await super.setUp()
        payloads = ReportStubPayloads()
        sources = ReportStubSources()
        members = ReportStubMembers()
        inference = ReportStubInference()
        activity = ReportStubActivity()
        clock = Date(timeIntervalSince1970: 2_000_000)
        sources.source = ReportFixture.source()
        sources.members = (1...3).map { ReportFixture.member("\($0)") }
        payloads.payload.sourceURI = ObjectURI("wps://abstract/search-1")
        payloads.payload.sourceTitle = "Cendio INBOX search"
        payloads.payload.sourceClassName = "WPSavedSearch"
        payloads.payload.filterText = "Include only crashes."
        payloads.payload.analysisText = "Group these by component."
        runner = WPAnalysisRunner(
            payloads: payloads, sources: sources, members: members,
            inference: inference, activity: activity,
            now: { [unowned self] in self.clock },
            sleep: { [unowned self] seconds in
                self.clock = self.clock.addingTimeInterval(seconds)
            })
    }

    private func settle(_ iterations: Int = 500) async {
        for _ in 0..<iterations { await Task.yield() }
    }

    private func run(_ analysis: WPAnalysis) async throws {
        _ = try await runner.children(of: analysis)
        await settle()
    }

    private func html(_ state: AnalysisReportState) -> String? {
        if case .ready(let html, _) = state { return html }
        return nil
    }

    // MARK: The point of the plan

    /// **The load-bearing test.** After a filter run, editing only the Analysis
    /// task must cost zero enumerations, zero text fetches and zero filter
    /// inferences — and exactly one report generation.
    func testAnAnalysisTaskEditPerformsNoFilterWorkAtAll() async throws {
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        let enumerations = sources.enumerations
        let filterCalls = inference.filterCalls
        let textReads = members.textReads.count
        let reportCalls = inference.reportCalls
        XCTAssertEqual(filterCalls, 3)
        XCTAssertEqual(reportCalls, 1)

        // Exactly what the notebook page does: rewrite the task, invalidate only
        // the report, re-read the container.
        payloads.payload.analysisText = "List them by customer instead."
        runner.invalidateReport(analysis.uri)
        try await run(analysis)

        XCTAssertEqual(sources.enumerations, enumerations, "the source was not re-read")
        XCTAssertEqual(members.textReads.count, textReads, "no text was re-fetched")
        XCTAssertEqual(inference.filterCalls, filterCalls, "nothing was re-filtered")
        XCTAssertEqual(inference.reportCalls, reportCalls + 1, "only the report re-ran")
    }

    func testTheReportIsGeneratedOverTheKeptMembersRetainedText() async throws {
        members.texts[sources.members[0].uri] = "first transcript"
        members.texts[sources.members[1].uri] = "second transcript"
        members.texts[sources.members[2].uri] = "third transcript"

        try await run(ReportFixture.analysis())

        let content = try XCTUnwrap(inference.finalCalls.first)
        XCTAssertTrue(content.contains("first transcript"))
        XCTAssertTrue(content.contains("third transcript"))
        XCTAssertTrue(content.contains("===== OBJECT 1 OF 3: Message 1 ====="))
        // Three reads for the filter, none for the report.
        XCTAssertEqual(members.textReads.count, 3)
    }

    func testAnUnchangedReopenReusesTheCachedReport() async throws {
        let analysis = ReportFixture.analysis()
        try await run(analysis)
        let calls = inference.reportCalls

        runner.windowClosed(analysis.uri)
        try await run(analysis)

        XCTAssertEqual(inference.reportCalls, calls, "the cached report answered")
        XCTAssertNotNil(html(runner.reportState(for: analysis.uri)))
    }

    /// ⌘R re-filters (from the memo) but the report is a cache hit, because the
    /// same objects with the same text produce the same key (owner decision 3).
    func testRefreshWithUnchangedMembersReusesTheReport() async throws {
        let analysis = ReportFixture.analysis()
        try await run(analysis)
        let reportCalls = inference.reportCalls

        runner.invalidate(analysis.uri)
        try await run(analysis)

        XCTAssertEqual(sources.enumerations, 2, "the filter did re-read the source")
        XCTAssertEqual(inference.reportCalls, reportCalls, "but the report was cached")
    }

    func testAChangedMemberTextMissesTheReportCache() async throws {
        let analysis = ReportFixture.analysis()
        try await run(analysis)
        let reportCalls = inference.reportCalls

        members.texts[sources.members[1].uri] = "this issue gained three messages"
        runner.invalidate(analysis.uri)
        try await run(analysis)

        XCTAssertEqual(inference.reportCalls, reportCalls + 1)
    }

    // MARK: States

    func testABlankTaskGeneratesNothing() async throws {
        payloads.payload.analysisText = "  "
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        XCTAssertEqual(inference.reportCalls, 0)
        XCTAssertEqual(runner.reportState(for: analysis.uri), .noTask)
    }

    func testAnEmptyKeptSetReportsNothingToAnalyse() async throws {
        sources.members = []
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        XCTAssertEqual(inference.reportCalls, 0)
        XCTAssertEqual(runner.reportState(for: analysis.uri), .empty)
    }

    /// `55 §9`: the filter's degraded unfiltered listing is **not** fed to the
    /// report — a report over objects nobody filtered would claim more than
    /// anyone asked.
    func testAnUnavailableModelProducesNoReportOverTheUnfilteredListing() async throws {
        inference.ready = false
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        XCTAssertEqual(inference.reportCalls, 0)
        XCTAssertEqual(
            runner.reportState(for: analysis.uri), .unavailable(inference.reason))
    }

    func testAFailedGenerationSurfacesTheReason() async throws {
        inference.failingReportCalls = [0]
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        guard case .failed(let reason) = runner.reportState(for: analysis.uri) else {
            return XCTFail("a throwing generation must fail the report")
        }
        XCTAssertEqual(reason, "the model gave up")
        XCTAssertEqual(runner.lastReport(for: analysis.uri)?.failure, "the model gave up")
    }

    func testAnUnusableAnswerFailsRatherThanRenderingNothing() async throws {
        inference.reportResponses = ["```\n\n```"]
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        guard case .failed = runner.reportState(for: analysis.uri) else {
            return XCTFail("an empty extraction is a failure, not an empty report")
        }
    }

    /// A pass-through listing was never fetched, so the report stage reads its
    /// members itself — and counts the ones that cannot answer.
    func testAPassThroughListingFetchesTextForTheReport() async throws {
        payloads.payload.filterEnabled = false
        sources.members = [ReportFixture.member("1"), ReportFixture.opaque("2")]
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        XCTAssertEqual(inference.filterCalls, 0, "filter off means no filtering")
        XCTAssertEqual(inference.reportCalls, 1)
        XCTAssertEqual(members.textReads.count, 1, "only the member that can answer")
        XCTAssertEqual(runner.lastReport(for: analysis.uri)?.notAnalysable, 1)
    }

    func testNoAnalysableContentFailsWithTheCount() async throws {
        payloads.payload.filterEnabled = false
        sources.members = [ReportFixture.opaque("1"), ReportFixture.opaque("2")]
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        guard case .failed(let reason) = runner.reportState(for: analysis.uri) else {
            return XCTFail("nothing analysable is a failure")
        }
        XCTAssertEqual(reason, AnalysisReportMessages.noContent(count: 2))
        XCTAssertEqual(inference.reportCalls, 0)
    }

    // MARK: The manifest, end to end

    /// The report prompt carries the Details rows the listing shows, so a task
    /// like "count the issues and list their titles" is answered from data
    /// rather than inferred from prose (`55 §17`).
    func testTheFinalPromptCarriesTheDetailsManifest() async throws {
        members.rows[sources.members[0].uri] = [("Status", "resolved")]
        members.rows[sources.members[1].uri] = [("Status", "open")]
        members.rows[sources.members[2].uri] = [("Status", "open")]

        try await run(ReportFixture.analysis())

        XCTAssertEqual(members.detailRowRequests, 1, "one aggregation, not one per object")
        let prompt = try XCTUnwrap(inference.finalPrompts.first)
        XCTAssertTrue(prompt.contains("--- OBJECTS (3) ---"))
        XCTAssertTrue(prompt.contains("1 | Message 1 | resolved"))
        XCTAssertTrue(prompt.contains("3 | Message 3 | open"))
        XCTAssertTrue(prompt.contains("the 3 objects the analysis covers, exactly"))
    }

    /// Objects that could not answer with text are absent from the manifest as
    /// well as from the content — the report must not claim to cover them.
    func testTheManifestCoversOnlyTheAnalysableObjects() async throws {
        payloads.payload.filterEnabled = false
        sources.members = [
            ReportFixture.member("1"), ReportFixture.opaque("2"),
            ReportFixture.member("3"),
        ]
        try await run(ReportFixture.analysis())

        let prompt = try XCTUnwrap(inference.finalPrompts.first)
        XCTAssertTrue(prompt.contains("--- OBJECTS (2) ---"))
        XCTAssertFalse(prompt.contains("Photo 2"))
    }

    // MARK: Map-reduce

    func testContentThatFitsIsAnsweredInOnePass() async throws {
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        XCTAssertEqual(inference.mapCalls.count, 0)
        XCTAssertEqual(inference.finalCalls.count, 1)
        XCTAssertEqual(runner.lastReport(for: analysis.uri)?.parts, 1)
    }

    /// Content is chunked on its **real measured size** now, not on a stubbed
    /// partition answer — and every part is whole objects (`55 §17`).
    func testOversizedContentMapsOverWholeObjects() async throws {
        giveMembersLongTexts()
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        XCTAssertGreaterThan(inference.mapCalls.count, 1, "it did not fit in one pass")
        XCTAssertEqual(inference.finalCalls.count, 1)
        for piece in inference.mapCalls {
            XCTAssertTrue(
                piece.hasPrefix("===== OBJECT "),
                "a part must never begin in the middle of a transcript")
        }
        // Every object reached exactly one part.
        let headers = inference.mapCalls
            .flatMap { $0.components(separatedBy: "===== OBJECT ").dropFirst() }
        XCTAssertEqual(headers.count, 3)
        XCTAssertTrue(
            activity.messages.contains { $0.hasPrefix("Analysing 3 objects — part 1 of ") })
        // And each part was told which objects it holds.
        XCTAssertTrue(
            inference.mapPrompts.allSatisfy { $0.contains("This part contains") })
    }

    func testNotesThatStillDoNotFitAreReducedFirst() async throws {
        giveMembersLongTexts()
        inference.reducePieces = ["notes 1", "notes 2"]
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        XCTAssertGreaterThan(inference.mapCalls.count, 1)
        XCTAssertEqual(inference.reduceCalls, ["notes 1", "notes 2"])
        XCTAssertEqual(inference.finalCalls.count, 1)
        XCTAssertTrue(activity.messages.contains("Combining notes — round 1…"))
    }

    /// Long enough that the three members cannot share one context window:
    /// 8,000-token window, a quarter reserved, 4 characters per token.
    private func giveMembersLongTexts() {
        for member in sources.members {
            members.texts[member.uri] = String(repeating: "abcd efgh ", count: 1_200)
        }
    }

    /// The budget is derived from a real measurement, not a constant.
    func testTheFinalGenerationAsksForAllRemainingContext() async throws {
        try await run(ReportFixture.analysis())

        let content = try XCTUnwrap(inference.finalCalls.first)
        let expected = AnalysisReportContract.outputBudget(
            inputTokens: Int(Double(content.count) * inference.inputTokensPerCharacter),
            contextWindow: inference.contextWindow)
        XCTAssertEqual(inference.finalBudgets.first, expected)
        XCTAssertGreaterThan(try XCTUnwrap(inference.finalBudgets.first), 2_048)
    }

    /// The reserve reaches the partitioner on the paths that still use it (the
    /// reduce loop); the pure derivation is pinned in the contract suite.
    func testPackingReservesAQuarterOfTheWindow() async throws {
        giveMembersLongTexts()
        try await run(ReportFixture.analysis())
        XCTAssertEqual(inference.partitionBudgets.first, inference.contextWindow / 4)
    }

    // MARK: The pane's view of it

    func testTheReportIsSanitizedBeforeItReachesThePane() async throws {
        inference.reportResponses = [
            "<h2>Report</h2><script>alert(1)</script><img src=x><p>Body</p>"
        ]
        let analysis = ReportFixture.analysis()
        try await run(analysis)

        let document = try XCTUnwrap(html(runner.reportState(for: analysis.uri)))
        XCTAssertTrue(document.contains("<h2>Report</h2>"))
        XCTAssertFalse(document.contains("alert(1)"))
        XCTAssertFalse(document.contains("<img"))
        XCTAssertTrue(document.contains("Content-Security-Policy"))
    }

    /// **Regression, owner-reported:** the report finished and the status bar
    /// said so, but the window stayed in plain Details and only showed the
    /// report after a close and reopen.
    ///
    /// The cause was a stale instance: an open window holds its container in a
    /// `let`, so the `WPAnalysis` it was opened with still had a blank
    /// `analysisText` and its `defaultViewMode` still said `.details`. The
    /// runner therefore answers from the **record**, and this pins it — the
    /// analysis instance here deliberately carries the *old* empty payload.
    func testTheLiveReportIntentComesFromTheRecordNotTheHeldInstance() async throws {
        let analysis = ReportFixture.analysis()
        XCTAssertFalse(
            analysis.payload.producesReport, "the fixture is the pre-edit instance")
        XCTAssertEqual(analysis.defaultViewMode, .details)

        // The record says otherwise — this is the state right after the Analysis
        // page wrote a task into a window that is already open.
        try await run(analysis)

        XCTAssertEqual(
            runner.producesReport(for: analysis.uri), true,
            "the window must be able to learn the record's answer")
        XCTAssertEqual(
            AnalysisPaneRouting.defaultViewMode(
                producesReport: try XCTUnwrap(runner.producesReport(for: analysis.uri))),
            .pane(AnalysisPaneRouting.paneID))
    }

    /// The immediate half: the Analysis page reports the edit straight to the
    /// runner, so an open window flips without waiting for an enumeration.
    func testAnEditedTaskIsRecordedImmediately() async throws {
        let analysis = ReportFixture.analysis()
        XCTAssertNil(
            runner.producesReport(for: analysis.uri), "nothing has read the record yet")

        runner.setProducesReport(true, for: analysis.uri)
        XCTAssertEqual(runner.producesReport(for: analysis.uri), true)

        // Blanking it flips back, so the window returns to plain Details.
        runner.setProducesReport(false, for: analysis.uri)
        XCTAssertEqual(runner.producesReport(for: analysis.uri), false)
    }

    /// A blanked task must also be learned from the record, or a window would
    /// stay in the split view with an empty pane.
    func testABlankedTaskIsLearnedFromTheRecordToo() async throws {
        let analysis = ReportFixture.analysis()
        try await run(analysis)
        XCTAssertEqual(runner.producesReport(for: analysis.uri), true)

        payloads.payload.analysisText = "   "
        runner.invalidateReport(analysis.uri)
        try await run(analysis)

        XCTAssertEqual(runner.producesReport(for: analysis.uri), false)
        XCTAssertEqual(runner.reportState(for: analysis.uri), .noTask)
    }

    func testObserversAreNotifiedAndCanBeRemoved() async throws {
        let analysis = ReportFixture.analysis()
        var notifications = 0
        let token = runner.addReportObserver(for: analysis.uri) { notifications += 1 }
        try await run(analysis)
        XCTAssertGreaterThan(notifications, 0)

        runner.removeReportObserver(for: analysis.uri, token: token)
        let after = notifications
        runner.invalidateReport(analysis.uri)
        XCTAssertEqual(notifications, after, "a removed observer hears nothing")
    }
}

// MARK: - The sanitizer (`55 §7`)

final class AnalysisHTMLSanitizerTests: XCTestCase {
    private func sanitized(_ html: String) -> String {
        AnalysisHTMLSanitizer.sanitize(html)
    }

    func testAllowedFormattingSurvives() {
        let input = "<h2>Title</h2><p>Some <b>bold</b> and <em>italic</em>.</p>"
            + "<ul><li>one</li><li>two</li></ul><hr><blockquote>quoted</blockquote>"
        XCTAssertEqual(sanitized(input), input)
    }

    func testTablesSurviveWithSpans() {
        let input = "<table><caption>C</caption><thead><tr><th colspan=\"2\">H</th></tr>"
            + "</thead><tbody><tr><td rowspan=\"3\">A</td><td>B</td></tr></tbody></table>"
        let output = sanitized(input)
        XCTAssertTrue(output.contains("<th colspan=\"2\">"))
        XCTAssertTrue(output.contains("rowspan=\"3\""))
        XCTAssertTrue(output.contains("<caption>C</caption>"))
    }

    func testEveryOtherAttributeIsDropped() {
        let output = sanitized(
            "<p class=\"x\" id=\"y\" style=\"color:red\" onclick=\"steal()\">Hi</p>")
        XCTAssertEqual(output, "<p>Hi</p>")
    }

    func testSpansOnNonCellsAreDropped() {
        XCTAssertEqual(sanitized("<div colspan=\"2\">x</div>"), "<div>x</div>")
    }

    func testANonNumericSpanIsDropped() {
        XCTAssertEqual(
            sanitized("<td colspan=\"2; evil\">x</td>"), "<td>x</td>")
    }

    /// The content of a script or a style is code, not prose — unwrapping it
    /// would dump source into the report.
    func testScriptAndStyleVanishWithTheirContent() {
        XCTAssertEqual(
            sanitized("<p>a</p><script>alert('x')</script><p>b</p>"), "<p>a</p><p>b</p>")
        XCTAssertEqual(
            sanitized("<style>p { color: red }</style><p>b</p>"), "<p>b</p>")
    }

    func testNestedScriptsDoNotEndTheDiscardEarly() {
        XCTAssertEqual(
            sanitized("<script>a<script>b</script>c</script><p>after</p>"),
            "<p>after</p>")
    }

    /// Owner decision 2: the link text survives, the link does not.
    func testLinksAreUnwrappedToTheirText() {
        XCTAssertEqual(
            sanitized("<p>See <a href=\"https://evil.example\">the report</a>.</p>"),
            "<p>See the report.</p>")
    }

    func testImagesVanish() {
        XCTAssertEqual(
            sanitized("<p>a<img src=\"http://x/y.png\" onerror=\"steal()\">b</p>"),
            "<p>ab</p>")
    }

    func testUnknownAndFutureTagsUnwrap() {
        XCTAssertEqual(
            sanitized("<article><p>Body</p></article>"), "<p>Body</p>")
        XCTAssertEqual(
            sanitized("<some-future-element>text</some-future-element>"), "text")
    }

    /// The rebuild-don't-filter guarantee: a `<script>` arriving as *text* stays
    /// text and can never become markup.
    func testTextIsReEscaped() {
        XCTAssertEqual(
            sanitized("<p>Use &lt;script&gt; carefully</p>"),
            "<p>Use &lt;script&gt; carefully</p>")
        XCTAssertEqual(sanitized("a > b and c < d"), "a &gt; b and c &lt; d")
    }

    /// A well-formed entity passes through; a bare ampersand is escaped. Without
    /// this, `&amp;` would render as the literal five characters.
    func testEntitiesSurviveButBareAmpersandsAreEscaped() {
        XCTAssertEqual(sanitized("<p>A &amp; B</p>"), "<p>A &amp; B</p>")
        XCTAssertEqual(sanitized("<p>&#8212; dash</p>"), "<p>&#8212; dash</p>")
        XCTAssertEqual(sanitized("<p>Tom & Jerry</p>"), "<p>Tom &amp; Jerry</p>")
    }

    func testCommentsAndDoctypeAreDropped() {
        XCTAssertEqual(
            sanitized("<!DOCTYPE html><!-- hidden --><p>Body</p>"), "<p>Body</p>")
    }

    /// The emitter closes what it opened, so no element can escape its scope.
    func testUnbalancedInputEmitsBalancedOutput() {
        XCTAssertEqual(sanitized("<p>a<b>bold"), "<p>a<b>bold</b></p>")
        XCTAssertEqual(sanitized("<b><i>x</b></i>"), "<b><i>x</i></b>")
        XCTAssertEqual(sanitized("</p>orphan"), "orphan")
    }

    func testAnUnterminatedTagIsTreatedAsText() {
        XCTAssertEqual(sanitized("<p>ok</p><script"), "<p>ok</p>&lt;script")
    }

    func testAQuotedAngleBracketDoesNotEndTheTagEarly() {
        XCTAssertEqual(sanitized("<p title=\"a > b\">Body</p>"), "<p>Body</p>")
    }

    func testVoidElementsAreNotLeftOpen() {
        XCTAssertEqual(sanitized("<p>a<br>b</p>"), "<p>a<br>b</p>")
        XCTAssertEqual(sanitized("<p>a<br/>b</p>"), "<p>a<br>b</p>")
    }

    func testTheDocumentSkeletonCarriesTheCSPAndTheFragment() {
        let document = AnalysisHTMLSanitizer.documentSkeleton(fragment: "<p>Body</p>")
        XCTAssertTrue(document.contains("default-src 'none'"))
        XCTAssertTrue(document.contains("<p>Body</p>"))
        XCTAssertTrue(document.contains("border-collapse"))
    }

    /// Everything at once, the way a real model answer arrives.
    func testTortureDocument() {
        let input = """
            <!DOCTYPE html><html><head><style>body{}</style></head><body onload="x()">
            <h2 class="t">Crashes &amp; hangs</h2>
            <script>fetch('http://evil')</script>
            <table><tr><th colspan="2" onclick="x">Component</th></tr>
            <tr><td>Xvnc</td><td>61 &lt; 90</td></tr></table>
            <p>See <a href="http://x">details</a> <img src="y"> — done
            <iframe src="http://x"></iframe>
            </body></html>
            """
        let output = sanitized(input)
        for forbidden in ["<script", "<style", "<iframe", "<img", "<a ", "href", "onclick", "onload"] {
            XCTAssertFalse(output.contains(forbidden), "\(forbidden) survived")
        }
        XCTAssertTrue(output.contains("Crashes &amp; hangs"))
        XCTAssertTrue(output.contains("<th colspan=\"2\">Component</th>"))
        XCTAssertTrue(output.contains("61 &lt; 90"))
        XCTAssertTrue(output.contains("See details"))
    }
}
