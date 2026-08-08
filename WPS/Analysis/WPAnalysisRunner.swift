import Foundation
import WPSKit

/// The batch filter run (`54 §7`, `§8`): the first shell code that puts the local
/// model across a whole container.
///
/// Every collaborator arrives as a `@MainActor` seam protocol, so this file names
/// nothing from the app — not `WorkspaceController`, not `WPSearchService`, not
/// `LocalLLMService` — and the whole run lifecycle is testable with stubs, the
/// way `DetectionEngine` is (`42 §7`). The app's conformances live in
/// `WPAnalysisAdapters.swift`.
///
/// `@MainActor` rather than an `actor` for the reason `WPSearchService` is: it
/// composes with the shell's other `@MainActor` services and hands `WPObject`s
/// around without fighting `Sendable`. Nothing slow runs *on* the main actor —
/// enumeration, `textContent` and inference are all `await`s that suspend it.

// MARK: - Seams

/// Reads an analysis's payload from its **record** rather than from a held
/// `WPAnalysis` instance (ADR-0077): an open Properties notebook may have just
/// edited it, and an open window holds its container in a `let`.
@MainActor
protocol AnalysisPayloadReading {
    func payload(forRecordID recordID: String) async throws -> WPAnalysisPayload
}

/// Resolves an analysis's source and lists its members.
@MainActor
protocol AnalysisSourceEnumerating {
    /// The configured source, or nil when it no longer resolves.
    func source(for payload: WPAnalysisPayload) async -> WPObject?
    /// The source's members, in the source's own order. `reportingTo` is the
    /// **analysis's** URI, so a Search Folder source reports its progress in the
    /// window the owner actually opened (the `WPSearchGroup` precedent).
    func members(
        of source: WPObject, reportingTo containerURI: ObjectURI
    ) async throws -> [WPObject]
}

/// Bridges a listed member to the object whose content answers for it, and reads
/// that content.
@MainActor
protocol AnalysisMemberReading {
    /// A shadow's resolved target, else the member itself. Throws when a shadow's
    /// target cannot be reached — which counts as `failed`, not `notFilterable`:
    /// the object may well have text, we simply could not get to it (`54 §7.1`).
    func judgeable(for member: WPObject) async throws -> WPObject
    /// The provider's faithful text, passed to inference **unmodified**.
    func text(of object: WPObject) async throws -> String
    /// The Details-view row for each object — the same columns the listing above
    /// the report shows, as `(column title, display value)` pairs, in listing
    /// order and one array per object (`55 §17`).
    ///
    /// Structural facts the framework already knows must not be re-derived by
    /// the model from prose; this is where they come from.
    func detailRows(
        for objects: [WPObject], in container: WPObject & WPContainer
    ) async -> [[(String, String)]]
}

/// What the run needs from the LLM stack. Readiness answers rather than throws,
/// so an unconfigured model degrades to an unfiltered listing instead of an
/// error dialog (`42 §7.1`'s stance, `54 §9`'s row).
@MainActor
protocol AnalysisInferring {
    func isReady() async -> Bool
    /// Why the model cannot be used, phrased for the activity bar.
    func unavailableReason() async -> String
    func modelID() async -> String?
    func generate(prompt: String, content: String, maxOutputTokens: Int) async throws -> String
    /// Splits `content` into pieces that fit the model's context, leaving
    /// `outputBudget` tokens for the answer. A one-element result means it
    /// already fits, which is the common case.
    func partition(
        prompt: String, content: String, outputBudget: Int
    ) async throws -> [String]
    /// What `content` costs with `prompt`, and how much context the model has —
    /// so the report can size its own budget from what is actually left
    /// (`55 §6.3`: the report's length is not framework-limited).
    func measure(prompt: String, content: String) async throws -> AnalysisMeasurement
}

/// The two numbers a caller needs to size a generation.
struct AnalysisMeasurement: Sendable, Hashable {
    let inputTokens: Int
    let contextWindow: Int

    init(inputTokens: Int, contextWindow: Int) {
        self.inputTokens = inputTokens
        self.contextWindow = contextWindow
    }
}

/// Where a run reports progress, and how it tells an open window to re-read.
@MainActor
protocol AnalysisActivityReporting {
    func begin(for uri: ObjectURI, message: String) -> ProviderActivityToken
    func update(_ token: ProviderActivityToken, message: String)
    func end(_ token: ProviderActivityToken)
    func contentsChanged(_ uri: ObjectURI)
}

// MARK: - Records

/// The Filter page's **Last run** row (`54 §5.2`). Session-held beside the memo.
struct AnalysisLastRun: Sendable, Hashable {
    var finishedAt: Date
    var seconds: TimeInterval
    var counters: AnalysisRunCounters
    var modelID: String?
    var cancelled: Bool
    /// Set when the run could not filter at all (no model, unreadable source).
    var note: String?
}

// MARK: - The runner

@MainActor
final class WPAnalysisRunner {
    /// At most one publish per second while a run streams inclusions (`54 §8.3`).
    static let publishInterval: TimeInterval = 1

    private let payloads: any AnalysisPayloadReading
    private let sources: any AnalysisSourceEnumerating
    private let members: any AnalysisMemberReading
    private let inference: any AnalysisInferring
    /// The frontier seam (`56 §7.3`). Defaults to `inference`, so every existing
    /// caller and every plan-54/55 test keeps its exact behaviour.
    private let frontierInference: any AnalysisInferring
    private let activity: any AnalysisActivityReporting
    private let now: () -> Date
    /// Injected so the publish-coalescing test is deterministic; production
    /// sleeps for real.
    private let sleep: (TimeInterval) async -> Void

    /// One kept member, with the text the filter already fetched for it.
    ///
    /// **Retaining the text is the whole trick behind plan 55's caching
    /// requirement** (`55 §4.2`): the filter reads every member's
    /// `.textContent` to judge it and used to throw the string away, so a
    /// report over the kept set had to re-fetch everything. Keeping it — for the
    /// **kept** members only, never the excluded ones — makes an Analysis-task
    /// edit cost zero I/O and zero filter inference. A pass-through listing was
    /// never fetched, so its text is nil and the report stage fetches on demand.
    struct KeptMember {
        let object: WPObject
        var text: String?
        var contentFingerprint: String?
    }

    /// One entry per analysis that has run or is running this session.
    private struct RunState {
        let key: WPAnalysisRunKey
        var counters: AnalysisRunCounters
        /// The members the model has selected so far — the listing an attaching
        /// `children(of:)` returns.
        var included: [KeptMember] = []
        var isComplete = false
        var task: Task<Void, Never>?
        /// Set when the filter **could not run** and the listing is therefore the
        /// raw, unfiltered source (`54 §9`).
        ///
        /// Plan 55 forbade reporting on such a listing, and one seam made that
        /// self-enforcing: if the filter's model was unavailable, so was the
        /// report's. **Two routes break that coupling** — a Frontier-routed
        /// filter with nothing designated leaves a local-routed report perfectly
        /// able to run, over objects nobody filtered. The reason is recorded here
        /// so `ensureReport` can refuse whichever model the report would use.
        var degradedReason: String?

        var includedObjects: [WPObject] { included.map(\.object) }
    }

    private var runs: [ObjectURI: RunState] = [:]
    /// Session-only verdicts (`54 §7.3`), keyed by object + text + question.
    private var memo: [WPAnalysisMemoKey: AnalysisVerdict] = [:]
    private var lastRuns: [ObjectURI: AnalysisLastRun] = [:]
    /// The still-open token carrying a finished run's outcome, ended only when
    /// the same analysis runs again — the `WPSearchService.statusTokens` pattern,
    /// because a 30-minute run whose result flashes and vanishes has not reported
    /// anything (`54 §15`, ADR-0178).
    private var statusTokens: [ObjectURI: ProviderActivityToken] = [:]
    private var lastPublish: [ObjectURI: Date] = [:]
    private var pendingPublish: [ObjectURI: Task<Void, Never>] = [:]

    // MARK: Report state (`55 §4`, `§8`)

    /// One cached report per analysis, keyed by the question **and** the objects
    /// it was asked about. Session-only, beside the run state and outliving a
    /// window close exactly as the held listing does.
    private struct ReportCache {
        let key: WPAnalysisReportKey
        let html: String
        let caption: String
    }

    private var reportCache: [ObjectURI: ReportCache] = [:]
    /// What the pane draws. Kept separately from the cache because the
    /// interesting states — no task, filtering, unavailable — exist before any
    /// key does.
    private var reportStates: [ObjectURI: AnalysisReportState] = [:]
    private var reportTasks: [ObjectURI: Task<Void, Never>] = [:]
    /// The key a generation in flight is answering, so a task edit can tell a
    /// stale generation from the one it wants.
    private var reportKeysInFlight: [ObjectURI: WPAnalysisReportKey] = [:]
    private var lastReports: [ObjectURI: AnalysisLastReport] = [:]
    /// Whether each analysis currently has a report task, **read from the
    /// record** on every listing and written directly when the Analysis page
    /// edits it.
    ///
    /// This exists because an open `ContainerWindowController` holds its
    /// container in a `let`: the moment the owner writes a task, the window's
    /// own `WPAnalysis` instance — and therefore its `defaultViewMode` — is
    /// stale, so the window would keep showing plain Details until it was closed
    /// and reopened. That was a real reported bug (ADR-0181); this is the live
    /// answer `WorkspaceController.resolvedViewMode` consults instead.
    private var producesReportByURI: [ObjectURI: Bool] = [:]
    /// Panes waiting to be told the report state changed. Deliberately **not**
    /// the `containerContentsChanged` funnel: a report-only change must not
    /// re-enumerate the container (`55 §5.2`).
    private var reportObservers: [ObjectURI: [UUID: () -> Void]] = [:]
    /// The analysis object each URI was last listed through, so the report
    /// stage can ask the shell for the *same* Details columns the listing above
    /// it shows. Held for the container identity only — its payload is read
    /// from the record everywhere it matters.
    private var analysisObjects: [ObjectURI: WPAnalysis] = [:]

    init(
        payloads: any AnalysisPayloadReading,
        sources: any AnalysisSourceEnumerating,
        members: any AnalysisMemberReading,
        inference: any AnalysisInferring,
        frontierInference: (any AnalysisInferring)? = nil,
        activity: any AnalysisActivityReporting,
        now: @escaping () -> Date = { Date() },
        sleep: @escaping (TimeInterval) async -> Void = {
            try? await Task.sleep(for: .seconds($0))
        }
    ) {
        self.payloads = payloads
        self.sources = sources
        self.members = members
        self.inference = inference
        self.frontierInference = frontierInference ?? inference
        self.activity = activity
        self.now = now
        self.sleep = sleep
    }

    /// Which seam answers for a stage (`56 §7.3`). The **only** place a route
    /// turns into a model: the filter asks with `payload.filterModelRoute`, the
    /// report with `payload.analysisModelRoute`, and neither stage knows or
    /// cares what the other chose.
    private func seam(for route: AnalysisModelRoute) -> any AnalysisInferring {
        route == .frontier ? frontierInference : inference
    }

    // MARK: - Listing

    /// The analysis's children (`54 §8.3`). Never blocks on a filtering run:
    ///
    /// - a **held** result for the same question is returned as it stands, so
    ///   closing and reopening the window costs nothing (owner decision);
    /// - an **active** run is *attached* to, returning the included-so-far subset
    ///   — this is what keeps incremental publishing from restarting the run;
    /// - otherwise a run starts and this returns immediately, empty, so the
    ///   window opens now and fills as the model selects.
    ///
    /// A **pass-through** listing (filter off, or a blank task) is awaited
    /// instead: there is no inference to wait for, so returning empty and
    /// publishing a moment later would only make the window flicker.
    func children(of analysis: WPAnalysis) async throws -> [WPObject] {
        let payload = (try? await payloads.payload(forRecordID: analysis.recordID))
            ?? analysis.payload
        // The record is the truth about whether this analysis wants a report;
        // the window's held instance may be older than the last edit.
        producesReportByURI[analysis.uri] = payload.producesReport
        analysisObjects[analysis.uri] = analysis
        let key = WPAnalysisRunKey(payload: payload)

        if let state = runs[analysis.uri], state.key == key {
            // A completed run also drives the report forward — this is the path
            // a close/reopen and an Analysis-task edit both take, and it must
            // start a report without re-running any part of the filter.
            if state.isComplete {
                ensureReport(uri: analysis.uri, payload: payload, members: state.included)
            }
            return state.includedObjects
        }
        // A stale entry for a *different* question: its run, if any, is answering
        // something nobody is asking any more.
        invalidate(analysis.uri)

        guard payload.hasSource else {
            report(analysis.uri, status: AnalysisRunMessages.noSource)
            runs[analysis.uri] = RunState(
                key: key, counters: AnalysisRunCounters(), isComplete: true)
            setReportState(analysis.uri, payload.producesReport ? .empty : .noTask)
            return []
        }

        if !payload.performsFiltering {
            return await runPassThrough(analysis: analysis, payload: payload, key: key)
        }

        runs[analysis.uri] = RunState(key: key, counters: AnalysisRunCounters())
        if payload.producesReport { setReportState(analysis.uri, .filtering) }
        let uri = analysis.uri
        let recordID = analysis.recordID
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.performRun(uri: uri, recordID: recordID, payload: payload, key: key)
        }
        runs[analysis.uri]?.task = task
        return []
    }

    // MARK: - Report surface

    /// What the Report pane should show right now (`55 §5.2`).
    func reportState(for uri: ObjectURI) -> AnalysisReportState {
        reportStates[uri] ?? .noTask
    }

    /// The Analysis page's Last report row.
    func lastReport(for uri: ObjectURI) -> AnalysisLastReport? { lastReports[uri] }

    func isGeneratingReport(_ uri: ObjectURI) -> Bool {
        if case .generating = reportState(for: uri) { return true }
        return false
    }

    /// Whether this analysis currently wants a report, per the **record**. nil
    /// when no listing has been asked for yet, in which case the caller falls
    /// back to the object's own (necessarily fresh) payload.
    func producesReport(for uri: ObjectURI) -> Bool? { producesReportByURI[uri] }

    /// Records a task edit immediately, so an **open** window can flip to (or
    /// away from) the split view without waiting for the next enumeration
    /// (ADR-0181).
    func setProducesReport(_ value: Bool, for uri: ObjectURI) {
        producesReportByURI[uri] = value
    }

    /// Registers a pane. Returns the token it must hand back on teardown — the
    /// callback is held strongly, so a pane that never deregisters keeps itself
    /// alive.
    func addReportObserver(
        for uri: ObjectURI, _ handler: @escaping () -> Void
    ) -> UUID {
        let token = UUID()
        reportObservers[uri, default: [:]][token] = handler
        return token
    }

    func removeReportObserver(for uri: ObjectURI, token: UUID) {
        reportObservers[uri]?[token] = nil
        if reportObservers[uri]?.isEmpty == true { reportObservers[uri] = nil }
    }

    /// Drops the cached report and cancels a generation in flight, leaving the
    /// **filter** entirely alone (`55 §4`). This is what an Analysis-task edit
    /// calls — and the reason it is a separate entry point from `invalidate`.
    ///
    /// Wiring the Analysis page to `invalidate` instead of this is the one-line
    /// mistake that would destroy the plan's entire point, which is why a test
    /// pins that a task edit performs zero filter work.
    func invalidateReport(_ uri: ObjectURI) {
        reportTasks[uri]?.cancel()
        reportTasks[uri] = nil
        reportKeysInFlight[uri] = nil
        reportCache[uri] = nil
        reportStates[uri] = nil
        notifyReportObservers(uri)
    }

    /// A **default model changed** in LLM Settings, on either group (`56 §7.6`).
    ///
    /// Every session report cache and state goes, and the affected URIs come
    /// back so the caller can ask their open windows to re-read — a re-read of a
    /// completed run is a held listing plus one `ensureReport`, so the report
    /// regenerates and **no part of the filter runs again**.
    ///
    /// Deliberately whole-cache rather than per-route, the stance
    /// `DetectionEngine` takes for the same situation (`42 §2`: any rule change
    /// clears everything): a report is the work of a specific model, the runner
    /// does not index its caches by route, and a model change is a rare,
    /// explicit gesture. Filter verdict memos and held listings are untouched —
    /// they are the *filter's* work, and this did not change which judge it uses.
    @discardableResult
    func defaultModelChanged() -> [ObjectURI] {
        let affected = Set(reportCache.keys).union(reportStates.keys)
        for uri in affected {
            reportTasks[uri]?.cancel()
            reportTasks[uri] = nil
            reportKeysInFlight[uri] = nil
            reportCache[uri] = nil
            reportStates[uri] = nil
            notifyReportObservers(uri)
        }
        return Array(affected)
    }

    private func setReportState(_ uri: ObjectURI, _ state: AnalysisReportState) {
        guard reportStates[uri] != state else { return }
        reportStates[uri] = state
        notifyReportObservers(uri)
    }

    private func notifyReportObservers(_ uri: ObjectURI) {
        guard let handlers = reportObservers[uri] else { return }
        for handler in handlers.values { handler() }
    }

    /// The Filter page's Last run row.
    func lastRun(for uri: ObjectURI) -> AnalysisLastRun? { lastRuns[uri] }

    /// True while this analysis is filtering, for the Filter page's live state.
    func isRunning(_ uri: ObjectURI) -> Bool {
        guard let state = runs[uri] else { return false }
        return !state.isComplete
    }

    // MARK: - Invalidation

    /// Drops any held listing and cancels an active run: ⌘R, and every Source or
    /// Filter edit. Deliberately **keeps the memo** — that is what makes a
    /// refresh mean "pick up what changed" rather than "spend the hour again"
    /// (`54 §8.4`).
    func invalidate(_ uri: ObjectURI) {
        if let task = runs[uri]?.task { task.cancel() }
        runs[uri] = nil
        pendingPublish[uri]?.cancel()
        pendingPublish[uri] = nil
        lastPublish[uri] = nil
    }

    /// The analysis's last window closed. An **active** run is cancelled (owner
    /// decision — no invisible background inference); a **completed** one keeps
    /// its held listing, so reopening shows the same objects instantly
    /// (`54 §8.3`, `§8.4`).
    ///
    /// A report generation in flight is cancelled on the same terms, and a
    /// **finished** report is kept for the same reason the listing is: reopening
    /// must cost nothing (`55 §14`).
    func windowClosed(_ uri: ObjectURI) {
        if reportTasks[uri] != nil, !isReportSettled(uri) {
            reportTasks[uri]?.cancel()
            reportTasks[uri] = nil
            reportKeysInFlight[uri] = nil
            reportStates[uri] = nil
            notifyReportObservers(uri)
        }
        guard let state = runs[uri], !state.isComplete else { return }
        invalidate(uri)
    }

    private func isReportSettled(_ uri: ObjectURI) -> Bool {
        switch reportState(for: uri) {
        case .ready, .failed, .empty, .noTask, .unavailable: return true
        case .filtering, .generating: return false
        }
    }

    /// The whole session's memory of this analysis, for a Source change that
    /// makes even the memo meaningless. (The memo is keyed by object URI, so
    /// stale entries are harmless — this exists for the Filter page's
    /// *Clear results* affordance and for tests.)
    func forget(_ uri: ObjectURI) {
        invalidate(uri)
        invalidateReport(uri)
        lastRuns[uri] = nil
        lastReports[uri] = nil
        if let token = statusTokens.removeValue(forKey: uri) { activity.end(token) }
    }

    // MARK: - Pass-through

    private func runPassThrough(
        analysis: WPAnalysis, payload: WPAnalysisPayload, key: WPAnalysisRunKey
    ) async -> [WPObject] {
        let started = now()
        let token = activity.begin(
            for: analysis.uri,
            message: AnalysisRunMessages.loading(sourceTitle: payload.sourceTitle))
        defer { activity.end(token) }

        guard let source = await sources.source(for: payload) else {
            report(analysis.uri, status: AnalysisRunMessages.sourceMissing)
            runs[analysis.uri] = RunState(
                key: key, counters: AnalysisRunCounters(), isComplete: true)
            setReportState(analysis.uri, payload.producesReport ? .empty : .noTask)
            return []
        }
        let listed: [WPObject]
        do {
            listed = try await sources.members(of: source, reportingTo: analysis.uri)
        } catch {
            report(
                analysis.uri,
                status: AnalysisRunMessages.enumerationFailed(error.localizedDescription))
            runs[analysis.uri] = RunState(
                key: key, counters: AnalysisRunCounters(), isComplete: true)
            setReportState(analysis.uri, payload.producesReport ? .empty : .noTask)
            return []
        }

        var counters = AnalysisRunCounters(total: listed.count)
        counters.processed = listed.count
        counters.included = listed.count
        // A pass-through listing was never fetched, so it retains no text: the
        // report stage reads these members on demand (`55 §4.2`).
        runs[analysis.uri] = RunState(
            key: key, counters: counters,
            included: listed.map { KeptMember(object: $0) }, isComplete: true)
        lastRuns[analysis.uri] = AnalysisLastRun(
            finishedAt: now(), seconds: now().timeIntervalSince(started),
            counters: counters, modelID: nil, cancelled: false,
            note: payload.filterEnabled ? "Filter task is empty" : "Filter is off")
        report(
            analysis.uri,
            status: payload.filterEnabled
                ? AnalysisRunMessages.emptyTask(count: listed.count)
                : AnalysisRunMessages.filterDisabled(count: listed.count))
        ensureReport(
            uri: analysis.uri, payload: payload,
            members: runs[analysis.uri]?.included ?? [])
        return listed
    }

    // MARK: - The filtering run

    private func performRun(
        uri: ObjectURI, recordID: String, payload: WPAnalysisPayload, key: WPAnalysisRunKey
    ) async {
        let started = now()
        let progress = activity.begin(
            for: uri, message: AnalysisRunMessages.loading(sourceTitle: payload.sourceTitle))
        defer { activity.end(progress) }
        // A new run supersedes the previous run's outcome line.
        if let stale = statusTokens.removeValue(forKey: uri) { activity.end(stale) }

        guard let source = await sources.source(for: payload) else {
            finish(uri: uri, key: key, counters: AnalysisRunCounters(), started: started,
                   cancelled: false, note: AnalysisRunMessages.sourceMissing,
                   status: AnalysisRunMessages.sourceMissing)
            return
        }
        let listed: [WPObject]
        do {
            listed = try await sources.members(of: source, reportingTo: uri)
        } catch {
            let message = AnalysisRunMessages.enumerationFailed(error.localizedDescription)
            finish(uri: uri, key: key, counters: AnalysisRunCounters(), started: started,
                   cancelled: false, note: message, status: message)
            return
        }
        guard !Task.isCancelled else { return }

        // The filter runs on the group its own page names (`56 §7`). A stage
        // routed to Frontier with nothing designated degrades exactly as an
        // unconfigured local model does — it never quietly falls back to the
        // other group, because the owner chose which model should answer.
        let judge = seam(for: payload.filterModelRoute)

        // An unconfigured or unusable model degrades to the honest thing — the
        // whole listing, unfiltered, with the reason on the bar — rather than a
        // half-filtered result nobody can interpret (`54 §9`).
        guard await judge.isReady() else {
            let reason = await judge.unavailableReason()
            var counters = AnalysisRunCounters(total: listed.count)
            counters.processed = listed.count
            counters.included = listed.count
            runs[uri] = RunState(
                key: key, counters: counters,
                included: listed.map { KeptMember(object: $0) }, isComplete: true,
                degradedReason: reason)
            lastRuns[uri] = AnalysisLastRun(
                finishedAt: now(), seconds: now().timeIntervalSince(started),
                counters: counters, modelID: nil, cancelled: false, note: reason)
            report(
                uri,
                status: AnalysisRunMessages.modelUnavailable(
                    reason: reason, count: listed.count))
            // No report either, and deliberately **not** over this listing: it
            // is the unfiltered source, and a report over objects nobody
            // filtered would claim more than anyone asked (`55 §9`).
            if payload.producesReport { setReportState(uri, .unavailable(reason)) }
            publish(uri, immediately: true)
            return
        }

        let prompt = AnalysisFilterContract.prompt(filterText: payload.filterText)
        var counters = AnalysisRunCounters(total: listed.count)
        var estimator = AnalysisETAEstimator(total: listed.count)
        runs[uri]?.counters = counters

        for (index, member) in listed.enumerated() {
            // Cancellation is checked between members, so a close or a ⌘R never
            // waits longer than the one inference already in flight (`54 §8.4`).
            guard !Task.isCancelled else {
                finishCancelled(uri: uri, counters: counters, started: started)
                return
            }
            counters.processed = index + 1
            runs[uri]?.counters = counters
            activity.update(
                progress,
                message: AnalysisRunMessages.progress(
                    counters: counters, currentTitle: member.title,
                    eta: estimator.estimate(remaining: listed.count - index)))

            let judgeable: WPObject
            do {
                judgeable = try await members.judgeable(for: member)
            } catch {
                counters.failed += 1
                runs[uri]?.counters = counters
                continue
            }
            guard judgeable.capabilities.contains(.textContent) else {
                counters.notFilterable += 1
                runs[uri]?.counters = counters
                continue
            }
            let text: String
            do {
                text = try await members.text(of: judgeable)
            } catch {
                counters.failed += 1
                runs[uri]?.counters = counters
                continue
            }

            let memoKey = WPAnalysisMemoKey(
                uri: member.uri,
                contentFingerprint: AnalysisFilterContract.contentFingerprint(text),
                filterFingerprint: key.filterFingerprint)
            let verdict: AnalysisVerdict
            if let cached = memo[memoKey] {
                verdict = cached
                counters.memoHits += 1
            } else {
                let inferenceStarted = now()
                let outcome = await infer(prompt: prompt, text: text, using: judge)
                verdict = outcome.verdict
                if outcome.pieces > 1 { counters.chunked += 1 }
                counters.inferences += 1
                estimator.record(seconds: now().timeIntervalSince(inferenceStarted))
                memo[memoKey] = verdict
            }

            switch verdict {
            case .include:
                counters.included += 1
                runs[uri]?.counters = counters
                // The text rides along: the report stage must not re-fetch what
                // the filter just read (`55 §4.2`).
                runs[uri]?.included.append(
                    KeptMember(
                        object: member, text: text,
                        contentFingerprint: memoKey.contentFingerprint))
                publish(uri, immediately: false)
            case .exclude:
                counters.excluded += 1
                runs[uri]?.counters = counters
            case .failed:
                counters.failed += 1
                runs[uri]?.counters = counters
            }
        }

        guard !Task.isCancelled else {
            finishCancelled(uri: uri, counters: counters, started: started)
            return
        }
        let model = await judge.modelID()
        finish(
            uri: uri, key: key, counters: counters, started: started, cancelled: false,
            note: nil,
            status: AnalysisRunMessages.complete(
                counters: counters, seconds: now().timeIntervalSince(started)),
            modelID: model)
        ensureReport(uri: uri, payload: payload, members: runs[uri]?.included ?? [])
    }

    /// One member's question. Chunking is **existential**: a long transcript is
    /// included if *any* piece answers include, which is the right reading for
    /// "is this object about X" (`54 §6.3`). A piece that failed to parse cannot
    /// include, but it does make the whole answer `failed` rather than a silent
    /// exclude — otherwise a model that broke on one chunk would look like a
    /// confident "no".
    private func infer(
        prompt: String, text: String, using judge: any AnalysisInferring
    ) async -> (verdict: AnalysisVerdict, pieces: Int) {
        do {
            let pieces = try await judge.partition(
                prompt: prompt, content: text,
                outputBudget: AnalysisFilterContract.maxOutputTokens)
            guard !pieces.isEmpty else {
                return (.failed("The object's content is empty."), 0)
            }
            var failure: String?
            for piece in pieces {
                let raw = try await judge.generate(
                    prompt: prompt, content: piece,
                    maxOutputTokens: AnalysisFilterContract.maxOutputTokens)
                switch AnalysisFilterContract.parseVerdict(raw) {
                case .include: return (.include, pieces.count)
                case .exclude: continue
                case .failed(let reason): failure = reason
                }
            }
            return (failure.map { AnalysisVerdict.failed($0) } ?? .exclude, pieces.count)
        } catch {
            return (.failed(error.localizedDescription), 0)
        }
    }

    // MARK: - The report stage (`55 §8`)

    /// Decides whether a report is needed and starts one. Idempotent: called
    /// after every filter run, after every pass-through listing, and from every
    /// `children(of:)` that answers from a completed run — so it must cost
    /// nothing when the answer is already there.
    private func ensureReport(
        uri: ObjectURI, payload: WPAnalysisPayload, members: [KeptMember]
    ) {
        guard payload.producesReport else {
            reportTasks[uri]?.cancel()
            reportTasks[uri] = nil
            setReportState(uri, .noTask)
            return
        }
        // **The degraded listing is never reported on**, whichever model the
        // report would use (`55 §9`, widened for `56 §7`). Checked here rather
        // than only in the degraded branch because every later `children(of:)`
        // on a completed run comes back through this function.
        if let reason = runs[uri]?.degradedReason {
            reportTasks[uri]?.cancel()
            reportTasks[uri] = nil
            reportKeysInFlight[uri] = nil
            setReportState(uri, .unavailable(reason))
            return
        }
        guard !members.isEmpty else {
            setReportState(uri, .empty)
            return
        }

        let key = WPAnalysisReportKey(
            task: payload.analysisText,
            members: members.map {
                (
                    uri: $0.object.uri,
                    contentFingerprint: $0.contentFingerprint
                        ?? AnalysisFilterContract.contentFingerprint($0.text ?? "")
                )
            },
            route: payload.analysisModelRoute)

        // A cache hit answers with zero inference — the ⌘R and close/reopen
        // cases (owner decision 3, `55 §14`).
        if let cached = reportCache[uri], cached.key == key {
            setReportState(uri, .ready(html: cached.html, caption: cached.caption))
            return
        }
        // A generation already answering this exact question keeps going.
        if reportKeysInFlight[uri] == key, reportTasks[uri] != nil { return }

        // Anything else in flight is answering a question nobody is asking.
        reportTasks[uri]?.cancel()
        reportKeysInFlight[uri] = key
        setReportState(
            uri, .generating(AnalysisReportMessages.analysing(count: members.count)))
        let route = payload.analysisModelRoute
        reportTasks[uri] = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.generateReport(
                uri: uri, key: key, task: payload.analysisText, members: members,
                route: route)
        }
    }

    private func generateReport(
        uri: ObjectURI, key: WPAnalysisReportKey, task: String, members: [KeptMember],
        route: AnalysisModelRoute
    ) async {
        let started = now()
        // The report runs on the group **its own** page names, which may differ
        // from the filter's (`56 §7`). Resolved once, here, and passed down.
        let reporter = seam(for: route)
        defer {
            if reportKeysInFlight[uri] == key {
                reportTasks[uri] = nil
                reportKeysInFlight[uri] = nil
            }
        }

        guard await reporter.isReady() else {
            let reason = await reporter.unavailableReason()
            setReportState(uri, .unavailable(reason))
            return
        }

        // Retained text first; only a pass-through member is read here.
        var blocks: [(title: String, text: String)] = []
        /// The objects behind `blocks`, index for index, so the manifest rows
        /// line up with the content blocks.
        var analysable: [WPObject] = []
        var notAnalysable = 0
        for member in members {
            guard !Task.isCancelled else { return }
            if let text = member.text {
                blocks.append((member.object.title, text))
                analysable.append(member.object)
                continue
            }
            guard member.object.capabilities.contains(.textContent) else {
                notAnalysable += 1
                continue
            }
            do {
                blocks.append((member.object.title, try await self.members.text(of: member.object)))
                analysable.append(member.object)
            } catch {
                notAnalysable += 1
            }
        }
        guard !blocks.isEmpty else {
            failReport(
                uri: uri, started: started, count: members.count,
                notAnalysable: notAnalysable,
                reason: AnalysisReportMessages.noContent(count: members.count))
            return
        }

        // The manifest: what the framework knows exactly about these objects,
        // so nothing has to count them or guess their titles (`55 §17`).
        var detailRows: [[(String, String)]] = []
        if let container = analysisObjects[uri] {
            detailRows = await self.members.detailRows(for: analysable, in: container)
        }
        let manifest = blocks.enumerated().map { offset, block in
            AnalysisReportContract.ManifestRow(
                index: offset + 1, title: block.title,
                fields: detailRows.indices.contains(offset) ? detailRows[offset] : [])
        }
        let finalPrompt = AnalysisReportContract.finalPrompt(
            task: task, manifest: manifest)
        let content = AnalysisReportContract.blocks(blocks)
        do {
            let (answer, parts) = try await produceReport(
                uri: uri, task: task, finalPrompt: finalPrompt, content: content,
                blocks: blocks, manifest: manifest, objectCount: blocks.count,
                reporter: reporter)
            guard !Task.isCancelled else { return }
            guard let fragment = AnalysisReportContract.extractHTML(from: answer) else {
                failReport(
                    uri: uri, started: started, count: blocks.count,
                    notAnalysable: notAnalysable,
                    reason: "the model returned nothing usable.")
                return
            }
            let html = AnalysisHTMLSanitizer.documentSkeleton(
                fragment: AnalysisHTMLSanitizer.sanitize(fragment))
            let record = AnalysisLastReport(
                finishedAt: now(), seconds: now().timeIntervalSince(started),
                objectCount: blocks.count, notAnalysable: notAnalysable, parts: parts,
                modelID: await reporter.modelID(), failure: nil)
            let caption = AnalysisReportMessages.caption(record)
            lastReports[uri] = record
            reportCache[uri] = ReportCache(key: key, html: html, caption: caption)
            setReportState(uri, .ready(html: html, caption: caption))
            report(
                uri,
                status: AnalysisReportMessages.ready(
                    count: blocks.count, seconds: record.seconds))
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            failReport(
                uri: uri, started: started, count: blocks.count,
                notAnalysable: notAnalysable, reason: error.localizedDescription)
        }
    }

    /// One pass when the content fits, map-reduce when it does not (`55 §8.2`).
    /// Returns the model's raw answer and how many map pieces it took — 1 means
    /// the whole kept set was answered directly, the best-quality path.
    private func produceReport(
        uri: ObjectURI, task: String, finalPrompt: String, content: String,
        blocks: [(title: String, text: String)],
        manifest: [AnalysisReportContract.ManifestRow], objectCount: Int,
        reporter: any AnalysisInferring
    ) async throws -> (answer: String, parts: Int) {
        let measurement = try await reporter.measure(prompt: finalPrompt, content: content)
        let reserve = AnalysisReportContract.packingReserve(
            contextWindow: measurement.contextWindow)
        try Task.checkCancellation()

        if measurement.inputTokens + reserve + AnalysisReportContract.headroomTokens
            <= measurement.contextWindow
        {
            return (
                try await generateFinal(
                    uri: uri, prompt: finalPrompt, content: content, reporter: reporter),
                1
            )
        }

        // Whole objects per part, never a cut through a transcript (`55 §17`).
        let budget = AnalysisReportContract.characterBudget(
            contentCharacters: content.count, inputTokens: measurement.inputTokens,
            contextWindow: measurement.contextWindow, reserve: reserve)
        let pieces = AnalysisReportContract.parts(
            blocks, rows: manifest, characterBudget: budget)
        guard pieces.count > 1 else {
            // One object, too big for the window on its own: the token-aware
            // partitioner is the only thing that can split it safely.
            let split = try await reporter.partition(
                prompt: finalPrompt, content: content, outputBudget: reserve)
            guard split.count > 1 else {
                return (
                    try await generateFinal(
                        uri: uri, prompt: finalPrompt, content: content, reporter: reporter),
                    1)
            }
            return try await mapReduce(
                uri: uri, task: task, finalPrompt: finalPrompt,
                pieces: split.map { AnalysisReportContract.Part(rows: manifest, content: $0) },
                manifest: manifest, objectCount: objectCount, reserve: reserve,
                reporter: reporter)
        }
        return try await mapReduce(
            uri: uri, task: task, finalPrompt: finalPrompt, pieces: pieces,
            manifest: manifest, objectCount: objectCount, reserve: reserve,
            reporter: reporter)
    }

    private func mapReduce(
        uri: ObjectURI, task: String, finalPrompt: String,
        pieces: [AnalysisReportContract.Part],
        manifest: [AnalysisReportContract.ManifestRow], objectCount: Int, reserve: Int,
        reporter: any AnalysisInferring
    ) async throws -> (answer: String, parts: Int) {
        var notes: [String] = []
        for (index, piece) in pieces.enumerated() {
            try Task.checkCancellation()
            setReportState(
                uri,
                .generating(
                    AnalysisReportMessages.analysingPart(
                        count: objectCount, part: index + 1, of: pieces.count)))
            report(
                uri,
                status: AnalysisReportMessages.analysingPart(
                    count: objectCount, part: index + 1, of: pieces.count))
            // Each part is told which objects it holds *and* sees the whole
            // manifest, so a note can be attributed and nothing has to guess how
            // many objects exist.
            let prompt = AnalysisReportContract.mapPrompt(
                task: task, part: index + 1, of: pieces.count, covering: piece.rows,
                manifest: manifest)
            notes.append(
                try await reporter.generate(
                    prompt: prompt, content: piece.content, maxOutputTokens: reserve))
        }

        // Reduce until the notes fit the final prompt.
        var round = 1
        while true {
            try Task.checkCancellation()
            let joined = notes.joined(separator: "\n\n")
            let measure = try await reporter.measure(prompt: finalPrompt, content: joined)
            let roundReserve = AnalysisReportContract.packingReserve(
                contextWindow: measure.contextWindow)
            let groups = try await reporter.partition(
                prompt: finalPrompt, content: joined, outputBudget: roundReserve)
            if groups.count <= 1 {
                return (
                    try await generateFinal(
                        uri: uri, prompt: finalPrompt, content: joined,
                        reporter: reporter),
                    pieces.count)
            }
            guard groups.count < notes.count else {
                throw ProviderError.operationFailed(
                    "the selected model cannot condense this many objects within its context.")
            }
            setReportState(uri, .generating(AnalysisReportMessages.combining(round: round)))
            report(uri, status: AnalysisReportMessages.combining(round: round))
            let prompt = AnalysisReportContract.reducePrompt(
                task: task, round: round, manifest: manifest)
            var reduced: [String] = []
            for group in groups {
                try Task.checkCancellation()
                reduced.append(
                    try await reporter.generate(
                        prompt: prompt, content: group, maxOutputTokens: roundReserve))
            }
            notes = reduced
            round += 1
        }
    }

    /// The final generation asks for **everything the context has left** — the
    /// report's length is not framework-limited (owner decision 4, `55 §6.3`);
    /// the owner steers it with wording in the task.
    private func generateFinal(
        uri: ObjectURI, prompt: String, content: String, reporter: any AnalysisInferring
    ) async throws -> String {
        let measurement = try await reporter.measure(prompt: prompt, content: content)
        let budget = AnalysisReportContract.outputBudget(
            inputTokens: measurement.inputTokens,
            contextWindow: measurement.contextWindow)
        setReportState(uri, .generating(AnalysisReportMessages.writing))
        report(uri, status: AnalysisReportMessages.writing)
        return try await reporter.generate(
            prompt: prompt, content: content, maxOutputTokens: budget)
    }

    private func failReport(
        uri: ObjectURI, started: Date, count: Int, notAnalysable: Int, reason: String
    ) {
        let record = AnalysisLastReport(
            finishedAt: now(), seconds: now().timeIntervalSince(started),
            objectCount: count, notAnalysable: notAnalysable, parts: 1,
            modelID: nil, failure: reason)
        lastReports[uri] = record
        setReportState(uri, .failed(reason))
        report(uri, status: AnalysisReportMessages.failed(reason))
    }

    // MARK: - Completion

    private func finish(
        uri: ObjectURI, key: WPAnalysisRunKey, counters: AnalysisRunCounters,
        started: Date, cancelled: Bool, note: String?, status: String,
        modelID: String? = nil
    ) {
        let existing = runs[uri]
        runs[uri] = RunState(
            key: key, counters: counters, included: existing?.included ?? [],
            isComplete: true)
        lastRuns[uri] = AnalysisLastRun(
            finishedAt: now(), seconds: now().timeIntervalSince(started),
            counters: counters, modelID: modelID, cancelled: cancelled, note: note)
        report(uri, status: status)
        publish(uri, immediately: true)
    }

    /// A cancelled run keeps nothing: reopening re-enumerates and, thanks to the
    /// memo, re-infers only what the cancel cut short (`54 §8.4`). The Last run
    /// row still records what it managed, so the cancel is not invisible.
    private func finishCancelled(
        uri: ObjectURI, counters: AnalysisRunCounters, started: Date
    ) {
        let seconds = now().timeIntervalSince(started)
        lastRuns[uri] = AnalysisLastRun(
            finishedAt: now(), seconds: seconds, counters: counters, modelID: nil,
            cancelled: true, note: nil)
        runs[uri] = nil
        report(
            uri,
            status: AnalysisRunMessages.cancelled(counters: counters, seconds: seconds))
    }

    /// The outcome line, on a token that stays open until this analysis runs
    /// again — otherwise the result of a long run vanishes the instant it lands.
    private func report(_ uri: ObjectURI, status: String) {
        if let existing = statusTokens[uri] {
            activity.update(existing, message: status)
        } else {
            statusTokens[uri] = activity.begin(for: uri, message: status)
        }
    }

    // MARK: - Publishing

    /// Tells the open window to re-read, at most once a second while a run
    /// streams (`54 §8.3`). The refill's `children(of:)` attaches to the run and
    /// returns the partial set, which is what keeps this from being a loop.
    private func publish(_ uri: ObjectURI, immediately: Bool) {
        if immediately {
            pendingPublish[uri]?.cancel()
            pendingPublish[uri] = nil
            lastPublish[uri] = now()
            activity.contentsChanged(uri)
            return
        }
        guard pendingPublish[uri] == nil else { return }
        let elapsed = lastPublish[uri].map { now().timeIntervalSince($0) }
        if let elapsed, elapsed < Self.publishInterval {
            let wait = Self.publishInterval - elapsed
            pendingPublish[uri] = Task { [weak self] in
                guard let self else { return }
                await self.sleep(wait)
                guard !Task.isCancelled else { return }
                self.pendingPublish[uri] = nil
                self.lastPublish[uri] = self.now()
                self.activity.contentsChanged(uri)
            }
            return
        }
        lastPublish[uri] = now()
        activity.contentsChanged(uri)
    }
}
