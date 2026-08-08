import Foundation
import WPSKit

/// What the engine needs from the LLM stack (`42 §7`). Two questions, both
/// deliberately narrow, so the whole pass lifecycle is testable without a model,
/// a venv, or the Python helper.
protocol DetectionInferring: Sendable {
    /// Non-throwing readiness. Constructing the engine, opening a window and
    /// browsing messages with an unconfigured LLM must never start Python or
    /// raise a dialog — a selection change is not a command (`42 §7.1`).
    func isReady() async -> Bool
    func generate(prompt: String, content: String, maxOutputTokens: Int) async throws -> String
}

/// One object to run a pass against: its identity and its faithful text, already
/// bound to the provider that can produce it. The engine never sees a provider,
/// so it cannot grow provider-specific behavior.
struct DetectionSubject: Sendable {
    let uri: ObjectURI
    let source: @Sendable () async throws -> String

    init(uri: ObjectURI, source: @escaping @Sendable () async throws -> String) {
        self.uri = uri
        self.source = source
    }
}

/// What one rule answered. `failed` covers both halves of "the rule did not
/// work": inference threw, or the response was not a verdict.
enum DetectionRuleResult: Sendable, Equatable {
    case none
    case detected([DetectionEvent])
    case failed(String)
}

struct DetectionRuleOutcome: Sendable, Equatable {
    let ruleID: String
    let ruleName: String
    let symbolName: String
    let result: DetectionRuleResult

    init(rule: DetectionRule, result: DetectionRuleResult) {
        ruleID = rule.id
        ruleName = rule.name
        symbolName = rule.symbolName
        self.result = result
    }
}

/// One card in the panel. Phase one carried display fields only and no action
/// (`42` decision 6); `slots` is what amends that — a card carrying at least one
/// grows the Check availability button (`43 §9.1`).
struct DetectionCard: Sendable, Equatable {
    let ruleID: String
    let ruleName: String
    let symbolName: String
    let title: String
    let detail: String
    var slots: [DetectionSlot] = []
}

/// The result of one completed (or in-progress) pass: every rule's outcome, in
/// store order, and the cards they produced.
struct DetectionOutcome: Sendable, Equatable {
    var rules: [DetectionRuleOutcome] = []

    var cards: [DetectionCard] {
        rules.flatMap { outcome -> [DetectionCard] in
            guard case .detected(let events) = outcome.result else { return [] }
            return events.map {
                DetectionCard(
                    ruleID: outcome.ruleID, ruleName: outcome.ruleName,
                    symbolName: outcome.symbolName, title: $0.title, detail: $0.detail,
                    slots: $0.slots)
            }
        }
    }

    var hasCards: Bool { !cards.isEmpty }
}

struct DetectionProgress: Sendable, Equatable {
    /// 1-based, for "Checking 2 of 3 — <rule>…".
    var index: Int
    var count: Int
    var ruleName: String
    /// The outcomes that have already landed, so cards appear while later rules
    /// still run (`42 §7.2`).
    var outcome: DetectionOutcome
}

/// Everything the panel can be showing (`42 §8.2`). `noSelection` and
/// `unsupported` are the panel controller's own answers; the rest come from the
/// engine.
enum DetectionState: Sendable, Equatable {
    case noSelection
    case unsupported
    case noRules
    case unconfigured
    case skipped
    case failed(String)
    case checking(DetectionProgress)
    case done(DetectionOutcome)
}

/// The panel's status wording, kept beside the state it renders and pure, so it
/// is pinned by tests rather than by reading the UI (`42 §8.2`).
enum DetectionPanelText {
    static func status(for state: DetectionState) -> String {
        switch state {
        case .noSelection: return "No message selected"
        case .unsupported: return "—"
        case .noRules: return "No detection rules enabled"
        case .unconfigured: return "LLM not configured"
        case .skipped: return "Skipped — a detection was already running. Reselect to run."
        case .failed(let reason): return reason
        case .checking(let progress):
            guard progress.index > 0, !progress.ruleName.isEmpty else { return "Checking…" }
            return "Checking rule \(progress.index) of \(progress.count) — \(progress.ruleName)…"
        case .done(let outcome):
            return outcome.hasCards ? "" : "Nothing detected"
        }
    }
}

@MainActor
protocol DetectionEngineObserver: AnyObject {
    func detectionEngine(_ engine: DetectionEngine, didUpdateStateFor uri: ObjectURI)
}

/// Shell-owned notification names the engine listens for. Posting is funneled
/// through these `@MainActor` helpers on purpose: the engine observes with an
/// `@objc` selector on a `@MainActor` class, and `NotificationCenter` delivers on
/// the *posting* thread, which is exactly the executor-check hazard ADR-0121
/// documents.
enum DetectionNotifications {
    static let rulesDidChange = Notification.Name("org.wps.detections.rulesDidChange")
    static let llmDefaultModelDidChange = Notification.Name("org.wps.llm.defaultModelDidChange")

    @MainActor
    static func postRulesDidChange() {
        NotificationCenter.default.post(name: rulesDidChange, object: nil)
    }

    @MainActor
    static func postLLMDefaultModelDidChange() {
        NotificationCenter.default.post(name: llmDefaultModelDidChange, object: nil)
    }
}

/// The orchestrator (`42 §7`): one instance for the whole shell, because all
/// windows share the one local model.
///
/// Three rules carry the design, all owner-locked (`42 §2`):
/// **busy = skip the whole pass** (a show during a pass is dropped entirely — no
/// queue, no latest-wins, no cancel-and-restart); **only completed passes
/// cache**, so a skipped message retries on reselect; and **any rule change
/// clears the whole cache**, which is the owner's rule-testing loop, not an
/// oversight to optimize into per-rule invalidation.
@MainActor
final class DetectionEngine {
    /// Raised from 400 with plan 43: a verdict that also carries `slots` is a
    /// materially longer answer (roughly 30 extra tokens per proposal), and a
    /// truncated JSON object is an unparseable one — it would read as "rule
    /// failed" rather than as a shorter answer. This is a ceiling, not a target.
    static let maxOutputTokens = 600

    private let store: DetectionRuleStore
    private let inference: any DetectionInferring
    /// Main-actor mirror of the store, so the cheap questions ("any enabled
    /// rules?", "is my cache still valid?") never have to await — a selection
    /// change must repaint a cache hit immediately.
    private var snapshot = DetectionRuleSnapshot.empty
    /// Every state published so far, memory only, keyed by the **resolved**
    /// target URI so a message reached through a tag-group shadow shares the row
    /// with the same message in its mailbox (`42 §7.3`).
    private var states: [ObjectURI: DetectionState] = [:]
    /// Which of those states may be *reused* instead of re-run: completed passes
    /// whose rules did not change under them, and nothing else. Skipped,
    /// unconfigured and failed outcomes stay out, so reselecting retries — that
    /// is what makes the owner's edit-and-reselect loop work (`42 §7.2`).
    private var reusableURIs: Set<ObjectURI> = []
    /// The one pass in flight, engine-wide.
    private var passURI: ObjectURI?
    /// The pass's task, kept so a newer selection can cancel it — but only
    /// while it is still reading its content (`42 §14.8`, ADR-0131).
    private var passTask: Task<Void, Never>?
    /// Which stage the in-flight pass is in. A pass reading its content may
    /// be cancelled and replaced (that read can hold a provider connection
    /// hostage — an 18.6 MB IMAP body held a whole account); a pass that has
    /// reached inference keeps the original busy=skip rule, because the local
    /// model cannot abandon a generation mid-token and replacing it would
    /// queue generations (`42 §2` decision 2's actual rationale).
    private enum PassPhase { case readingContent, inferring }
    private var passPhase: PassPhase = .readingContent
    /// Bumped per pass; a superseded pass's cleanup must not clobber the
    /// state of the pass that replaced it.
    private var passGeneration = 0
    private var observers: [WeakObserver] = []

    private struct WeakObserver {
        weak var value: (any DetectionEngineObserver)?
    }

    init(store: DetectionRuleStore, inference: any DetectionInferring) {
        self.store = store
        self.inference = inference
        NotificationCenter.default.addObserver(
            self, selector: #selector(rulesDidChangeNotification(_:)),
            name: DetectionNotifications.rulesDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(defaultModelDidChangeNotification(_:)),
            name: DetectionNotifications.llmDefaultModelDidChange, object: nil)
    }

    /// Pulls the first rule snapshot. Called once at startup; safe to call again.
    func loadRules() async {
        applySnapshot(await store.snapshot())
    }

    func addObserver(_ observer: any DetectionEngineObserver) {
        observers.removeAll { $0.value == nil }
        guard !observers.contains(where: { $0.value === observer }) else { return }
        observers.append(WeakObserver(value: observer))
    }

    /// What the panel should be showing for this object, or nil if nothing has
    /// been requested for it yet (in which case the panel keeps what it has).
    func state(for uri: ObjectURI) -> DetectionState? { states[uri] }

    var hasEnabledRules: Bool { !snapshot.enabledRules.isEmpty }

    /// True while a pass is running. The shell reads this to keep a detection's
    /// own `textContent` read from **presenting** the Operations window: a
    /// selection change is not a command, so it may not raise a window any more
    /// than it may raise a dialog (`42 §14.5`).
    var isPassInFlight: Bool { passURI != nil }

    /// The single entry point, called from `updatePaneShow` for the resolved
    /// object on display. Fire-and-forget: it never blocks or delays the reading
    /// pane's own `show(_:)`.
    func detect(_ subject: DetectionSubject) {
        if reusableURIs.contains(subject.uri), let cached = states[subject.uri] {
            publish(cached, for: subject.uri)
            return
        }
        // The same object being re-requested (a reload republishes the shown
        // object) must not report itself skipped.
        if passURI == subject.uri { return }
        if let inFlight = passURI {
            guard passPhase == .readingContent else {
                publish(.skipped, for: subject.uri)
                return
            }
            // Cancel-and-replace, narrowed to the content-read stage
            // (`42 §14.8`, ADR-0131 — the owner's amendment after an 18.6 MB
            // body fetch held their whole IMAP account behind a superseded
            // pass). Cancelling here propagates into the provider's fetch,
            // which aborts the transfer; the superseded object reads Skipped
            // and, being uncached, retries on reselect exactly like every
            // other skip.
            passTask?.cancel()
            passTask = nil
            passURI = nil
            publish(.skipped, for: inFlight)
        }
        guard hasEnabledRules else {
            publish(.noRules, for: subject.uri)
            return
        }
        passURI = subject.uri
        passPhase = .readingContent
        passGeneration += 1
        let generation = passGeneration
        publish(
            .checking(DetectionProgress(
                index: 0, count: snapshot.enabledRules.count, ruleName: "",
                outcome: DetectionOutcome())),
            for: subject.uri)
        passTask = Task { [weak self] in await self?.runPass(subject, generation: generation) }
    }

    /// Reloads the rules and drops every cached outcome. Both the rule-edit path
    /// and a default-model change land here (`42 §7.3`).
    func rulesDidChange() {
        Task { [weak self] in
            guard let self else { return }
            applySnapshot(await store.snapshot(), forceInvalidation: true)
        }
    }

    func invalidateCache() {
        states.removeAll()
        reusableURIs.removeAll()
    }

    @objc private func rulesDidChangeNotification(_ notification: Notification) {
        rulesDidChange()
    }

    @objc private func defaultModelDidChangeNotification(_ notification: Notification) {
        invalidateCache()
    }

    private func applySnapshot(_ new: DetectionRuleSnapshot, forceInvalidation: Bool = false) {
        let changed = new.revision != snapshot.revision
        snapshot = new
        if changed || forceInvalidation { invalidateCache() }
    }

    private func runPass(_ subject: DetectionSubject, generation: Int) async {
        // A superseded pass must not clear the state its replacement owns.
        defer {
            if passGeneration == generation {
                passURI = nil
                passTask = nil
            }
        }
        // Re-read the store: the notebook page's notification and this pass can
        // race, and the store is the authority on both rules and revision.
        let current = await store.snapshot()
        applySnapshot(current)
        // Cancelled while awaiting the store or readiness: those awaits do
        // not throw, so check explicitly — a superseded pass publishing
        // `.noRules`/`.unconfigured` here would overwrite its own Skipped.
        guard !Task.isCancelled else { return }
        let rules = current.enabledRules
        guard !rules.isEmpty else {
            publish(.noRules, for: subject.uri)
            return
        }
        guard await inference.isReady() else {
            publish(.unconfigured, for: subject.uri)
            return
        }
        let content: String
        do {
            content = DetectionContract.reduceContent(try await subject.source())
        } catch is CancellationError {
            // Superseded by a newer selection; `detect` already published
            // Skipped for this URI (`42 §14.8`).
            return
        } catch {
            guard !Task.isCancelled else { return }
            publish(.failed("Could not read this object: \(error.localizedDescription)"),
                    for: subject.uri)
            return
        }
        // A source that answered from a cache may return normally despite the
        // cancellation — the superseded pass must still go no further.
        guard !Task.isCancelled, passGeneration == generation else { return }
        passPhase = .inferring
        // The engine is the only participant holding both the reduced content and
        // the rules, so it is where the sent date is extracted and handed to the
        // parser (`43 §5.3`). Slots then ride `DetectionOutcome` untouched, so the
        // cache, busy-skip and abandon-on-cancel semantics all apply for free.
        let messageDate = DetectionContract.messageDate(from: content)
        var outcome = DetectionOutcome()
        for (index, rule) in rules.enumerated() {
            publish(
                .checking(DetectionProgress(
                    index: index + 1, count: rules.count, ruleName: rule.name,
                    outcome: outcome)),
                for: subject.uri)
            outcome.rules.append(
                DetectionRuleOutcome(
                    rule: rule,
                    result: await run(rule, on: content, messageDate: messageDate)))
            // Incremental publication: this rule's cards land now, while the
            // rest still run (`42 §7.2`).
            publish(
                .checking(DetectionProgress(
                    index: index + 1, count: rules.count, ruleName: rule.name,
                    outcome: outcome)),
                for: subject.uri)
        }
        // A completed pass is always published — the owner sees what it found
        // even if the rules moved under it — but only a pass whose rules never
        // changed may be *reused*, or the edit-and-reselect loop would serve a
        // verdict from the old prompt.
        publish(.done(outcome), for: subject.uri)
        if await store.revision() == current.revision {
            reusableURIs.insert(subject.uri)
        }
    }

    /// One rule, one call. A failure here is that rule's outcome and never the
    /// pass's: the remaining rules still run (`42 §7.2`).
    private func run(
        _ rule: DetectionRule, on content: String, messageDate: Date?
    ) async -> DetectionRuleResult {
        do {
            let response = try await inference.generate(
                prompt: DetectionContract.effectivePrompt(rule: rule),
                content: content,
                maxOutputTokens: Self.maxOutputTokens)
            guard let verdict = DetectionContract.parseVerdict(
                response, messageDate: messageDate) else {
                return .failed("The model did not answer with a JSON verdict.")
            }
            let events = DetectionContract.events(for: verdict, ruleName: rule.name)
            return events.isEmpty ? .none : .detected(events)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func publish(_ state: DetectionState, for uri: ObjectURI) {
        states[uri] = state
        observers.removeAll { $0.value == nil }
        for observer in observers {
            observer.value?.detectionEngine(self, didUpdateStateFor: uri)
        }
    }
}
