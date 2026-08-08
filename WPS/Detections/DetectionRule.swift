import Foundation

/// One user-authored detection rule (`42 §3`). Deliberately dumb data: the
/// framework knows a rule has a name, a symbol, an enabled flag and a prompt,
/// and nothing whatsoever about what any particular rule looks for.
struct DetectionRule: Codable, Sendable, Hashable, Identifiable {
    /// Stable identity, a UUID string. Renaming a rule keeps its id, so a
    /// future persistent cache or per-rule setting can key on it.
    var id: String
    var name: String
    /// SF Symbol shown on this rule's cards. A name macOS does not know is not
    /// an error — the card falls back to a generic glyph.
    var symbolName: String
    var enabled: Bool
    /// The detection criteria. The response contract
    /// (`DetectionContract.envelope`, or this rule's own override) is appended
    /// before the model ever sees it.
    var prompt: String
    /// This rule's own response contract, replacing the framework's.
    ///
    /// nil — the overwhelmingly common case — means "use the framework's", so a
    /// later improvement to the default contract reaches every rule that has not
    /// deliberately taken it over (`42 §14.6`).
    var envelopeOverride: String?

    init(
        id: String = UUID().uuidString, name: String, symbolName: String = "sparkles",
        enabled: Bool = true, prompt: String, envelopeOverride: String? = nil
    ) {
        self.id = id
        self.name = name
        self.symbolName = symbolName
        self.enabled = enabled
        self.prompt = prompt
        self.envelopeOverride = envelopeOverride
    }

    /// Lenient by design: a file written by a future build (or hand-edited) must
    /// cost at most one field, never the whole rule list. Unknown keys are
    /// ignored by `JSONDecoder` already; these defaults cover *missing* ones.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = DetectionText.nonBlank(try container.decodeIfPresent(String.self, forKey: .id))
            ?? UUID().uuidString
        name = DetectionText.nonBlank(try container.decodeIfPresent(String.self, forKey: .name))
            ?? "Untitled rule"
        symbolName = DetectionText.nonBlank(
            try container.decodeIfPresent(String.self, forKey: .symbolName)) ?? "sparkles"
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        prompt = try container.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        envelopeOverride = try container.decodeIfPresent(
            String.self, forKey: .envelopeOverride)
    }

    /// The example rule (`42 §6`), seeded on first load. It is ordinary data —
    /// editable, disableable, removable — and the only place in the whole
    /// framework where the word "meeting" appears.
    static let seededMeetingRequest = DetectionRule(
        id: "5A0C9A4E-4E23-4F1E-9E4E-2B0D3F7C1A11",
        name: "Meeting request",
        symbolName: "calendar",
        enabled: true,
        prompt: """
            Determine whether the sender of this message is proposing, requesting, or
            confirming a meeting, call, or appointment with the recipient. Suggested
            times, dates, or scheduling questions count; past meetings merely mentioned
            do not. For each proposal found, produce one event: the title names the kind
            of meeting, the detail states who proposes it and the proposed time or
            timeframe as written in the message.
            """)

    static let seededRules = [seededMeetingRequest]
}

/// The on-disk shape of `detections.json` (`42 §4`).
struct DetectionRuleFile: Codable, Sendable {
    var schemaVersion = 1
    var rules: [DetectionRule] = []
}

/// A consistent read of the rule list and the revision it belongs to. The
/// engine mirrors one of these on the main actor so its cheap checks (any
/// enabled rules? is my cache still valid?) never have to await the store.
struct DetectionRuleSnapshot: Sendable, Equatable {
    var rules: [DetectionRule]
    var revision: Int

    static let empty = DetectionRuleSnapshot(rules: [], revision: 0)

    var enabledRules: [DetectionRule] { rules.filter(\.enabled) }
}

/// Rule persistence, deliberately the `LocalLLMRegistry` pattern (`42 §4`):
/// an actor over one JSON file in the same LLM support directory, loaded on
/// construction, rewritten whole on every change. No INI store, no provider
/// payload, so the owner's existing LLM Settings object is untouched.
actor DetectionRuleStore {
    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WPS2/LLM", isDirectory: true)
            .appendingPathComponent("detections.json")
    }

    private let fileURL: URL
    private var file: DetectionRuleFile
    /// Monotonic, bumped on every mutation. One integer implements decision 4:
    /// the engine compares revisions instead of subscribing to change kinds.
    private var currentRevision = 1
    /// Set when construction had to invent the file (missing or unparseable), so
    /// the seed reaches disk on first use — an actor's `init` cannot call an
    /// isolated method, which is also why `load` is static.
    private var needsSeedPersist: Bool

    init(fileURL: URL = DetectionRuleStore.defaultFileURL) {
        self.fileURL = fileURL
        if let loaded = Self.load(from: fileURL) {
            file = loaded
            needsSeedPersist = false
        } else {
            file = DetectionRuleFile(rules: DetectionRule.seededRules)
            needsSeedPersist = true
        }
    }

    func snapshot() -> DetectionRuleSnapshot {
        persistSeedIfNeeded()
        return DetectionRuleSnapshot(rules: file.rules, revision: currentRevision)
    }

    func rules() -> [DetectionRule] { snapshot().rules }
    func revision() -> Int { currentRevision }

    /// Appends a rule and returns the snapshot the caller should now show, so a
    /// notebook page never has to guess where the store put it.
    @discardableResult
    func add(_ rule: DetectionRule) throws -> DetectionRuleSnapshot {
        file.rules.append(rule)
        try commit()
        return snapshot()
    }

    /// Replaces the rule with the same id. A rule that is no longer there is
    /// silently ignored: the editor may have been open while it was removed.
    @discardableResult
    func update(_ rule: DetectionRule) throws -> DetectionRuleSnapshot {
        guard let index = file.rules.firstIndex(where: { $0.id == rule.id }) else {
            return snapshot()
        }
        file.rules[index] = rule
        try commit()
        return snapshot()
    }

    @discardableResult
    func remove(id: String) throws -> DetectionRuleSnapshot {
        guard file.rules.contains(where: { $0.id == id }) else { return snapshot() }
        file.rules.removeAll { $0.id == id }
        try commit()
        return snapshot()
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, id: String) throws -> DetectionRuleSnapshot {
        guard let index = file.rules.firstIndex(where: { $0.id == id }),
              file.rules[index].enabled != enabled
        else { return snapshot() }
        file.rules[index].enabled = enabled
        try commit()
        return snapshot()
    }

    /// Restores the shipped example set — the notebook page's Restore Defaults.
    @discardableResult
    func restoreSeededRules() throws -> DetectionRuleSnapshot {
        file.rules = DetectionRule.seededRules
        try commit()
        return snapshot()
    }

    private func commit() throws {
        currentRevision += 1
        needsSeedPersist = false
        try persist()
    }

    private func persistSeedIfNeeded() {
        guard needsSeedPersist else { return }
        needsSeedPersist = false
        // A read must never fail because the seed could not be written; the
        // rules are already correct in memory and the next edit retries.
        try? persist()
    }

    private static func load(from url: URL) -> DetectionRuleFile? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DetectionRuleFile.self, from: data),
              decoded.schemaVersion == 1
        else { return nil }
        return decoded
    }

    private func persist() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: fileURL, options: .atomic)
    }
}

/// Nil for an empty or whitespace-only string, so a blank field in a decoded
/// rule falls back to the default rather than rendering as nothing.
///
/// Deliberately *not* a `String` extension: the Request Tracker provider already
/// publishes a `nilIfBlank` of its own, and both are compiled into the one test
/// bundle.
enum DetectionText {
    static func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return value
    }
}
