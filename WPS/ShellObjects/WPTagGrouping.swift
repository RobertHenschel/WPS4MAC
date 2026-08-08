import Foundation
import WPSKit

/// The pure, dependency-free half of tags and tag grouping
/// (`30-tag-grouping.md`): the stored payload, the group identity grammar, the
/// bucketing rule, and English pluralization.
///
/// Kept free of AppKit and of every shell service on purpose, so the test
/// bundle — which links the kit and the providers, not the app — can compile
/// this one file and cover the parts most likely to break.

/// One tag as a row wants to *display* it: its name and its icon colour
/// (`31-tag-colors.md §8`). The colour rides along from the same envelope
/// decode the name comes from, so a coloured pill costs no extra I/O.
struct WPSTagLabel: Sendable, Hashable {
    let name: String
    let color: WPSColor?

    init(name: String, color: WPSColor? = nil) {
        self.name = name
        self.color = color
    }
}

/// One tag as a *menu* wants to offer it: its record ID (the identity every
/// apply/remove path takes), its display label, and nothing else
/// (`27-tags.md §16`). Produced by the same tag walk that builds the Tags
/// column, so the right-click Tag submenu costs no extra I/O.
struct WPTagMenuEntry: Sendable, Hashable {
    let recordID: String
    let label: WPSTagLabel
}

/// The one recently-used ordering rule for tags: most recently *used* first,
/// then never-used tags alphabetically below them (`27` decision 5).
///
/// Pure and shared so the Tags notebook checklist and the right-click Tag
/// submenu can never present tags in two different orders — the ordering is the
/// whole point of the submenu, which must stay usable with dozens of tags.
enum WPTagRecencyOrder {
    static func precedes(
        lastUsedAt lhsUsed: Date?, title lhsTitle: String,
        before rhsUsed: Date?, title rhsTitle: String
    ) -> Bool {
        switch (lhsUsed, rhsUsed) {
        case let (lhs?, rhs?):
            return lhs == rhs
                ? lhsTitle.localizedCaseInsensitiveCompare(rhsTitle) == .orderedAscending
                : lhs > rhs
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil):
            return lhsTitle.localizedCaseInsensitiveCompare(rhsTitle) == .orderedAscending
        }
    }
}

struct WPTagPayload: Codable, Sendable, Hashable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int
    var lastUsedAt: Date?
    /// Whether opening this tag shows virtual by-type subfolders
    /// (`30 §3`). Default on, including for the tag rows that already exist
    /// without the key — see `init(from:)`.
    var groupByType: Bool
    /// The tag's icon colour (`31 §3`). Optional, additive, no schema bump:
    /// nil is the untouched orange artwork, which is what Default means.
    var color: WPSColor?
    /// Suggestion rules (`32 §3`), OR-ed across the tag. Empty means this tag
    /// never suggests itself — the case that costs the evaluation pass nothing.
    var suggestionRules: [WPTagSuggestionRule]
    /// Objects this tag must never be suggested for again, by durable handle.
    /// Permanent, surviving rule edits; they die with the tag (`32 §1.6`).
    var dismissedTargets: [WPHandle]

    init(
        schemaVersion: Int = currentSchemaVersion,
        lastUsedAt: Date? = nil,
        groupByType: Bool = true,
        color: WPSColor? = nil,
        suggestionRules: [WPTagSuggestionRule] = [],
        dismissedTargets: [WPHandle] = []
    ) {
        self.schemaVersion = schemaVersion
        self.lastUsedAt = lastUsedAt
        self.groupByType = groupByType
        self.color = color
        self.suggestionRules = suggestionRules
        self.dismissedTargets = dismissedTargets
    }

    /// Hand-written because a synthesized `Codable` fails outright on a missing
    /// key for a non-optional property: every tag created before this slice
    /// must keep decoding, defaulting to grouped. The schema version stays 1 —
    /// old builds ignore the extra key, new builds default it.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        lastUsedAt = try values.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        groupByType = try values.decodeIfPresent(Bool.self, forKey: .groupByType) ?? true
        color = try values.decodeIfPresent(WPSColor.self, forKey: .color)
        suggestionRules = try values.decodeIfPresent(
            [WPTagSuggestionRule].self, forKey: .suggestionRules) ?? []
        dismissedTargets = try values.decodeIfPresent(
            [WPHandle].self, forKey: .dismissedTargets) ?? []
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> Self {
        let payload = try PropertyListDecoder().decode(Self.self, from: data)
        guard payload.schemaVersion > 0, payload.schemaVersion <= currentSchemaVersion else {
            throw WPSRuntimeError.unsupportedAbstractStateVersion(payload.schemaVersion)
        }
        return payload
    }
}

/// Pure builder/parser for the `wpstag://` group identity.
///
/// Both segments are percent-encoded: a decoded abstract record ID may
/// legitimately contain `/` (the `isSafeRecordID` lesson from the Galerie and
/// Request Tracker parsers). `class` is a fixed literal segment, so the
/// `unresolved` form cannot collide with a real class actually named
/// "unresolved".
enum WPTagGroupURI {
    static let scheme = "wpstag"

    private static let allowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func uri(tagRecordID: String, memberClassName: String?) -> ObjectURI {
        let tail = memberClassName.map { "class/\(encode($0))" } ?? "unresolved"
        return ObjectURI("\(scheme)://group/\(encode(tagRecordID))/\(tail)")
    }

    /// nil when `uri` is not a group identity. A successful parse with
    /// `memberClassName == nil` is the Unresolved group.
    static func parse(_ uri: ObjectURI) -> (tagRecordID: String, memberClassName: String?)? {
        let prefix = "\(scheme)://group/"
        guard uri.rawValue.hasPrefix(prefix) else { return nil }
        let segments = uri.rawValue.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let encodedRecordID = segments.first,
              let recordID = encodedRecordID.removingPercentEncoding,
              !recordID.isEmpty
        else { return nil }
        switch segments.count {
        case 2 where segments[1] == "unresolved":
            return (recordID, nil)
        case 3 where segments[1] == "class":
            guard let className = segments[2].removingPercentEncoding, !className.isEmpty
            else { return nil }
            return (recordID, className)
        default:
            return nil
        }
    }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// Bucketing of already-classified tag members, separated from the enumeration
/// and snapshot lookups that produce the classification so the ordering rule is
/// directly testable. `className == nil` is the Unresolved bucket, always last.
enum WPTagGrouping {
    struct Bucket<Member> {
        let className: String?
        let displayName: String
        let members: [Member]
    }

    static func buckets<Member>(
        _ classified: [(member: Member, className: String?)],
        displayName: (String) -> String
    ) -> [Bucket<Member>] {
        var order: [String] = []
        var byClass: [String: [Member]] = [:]
        var unresolved: [Member] = []
        for entry in classified {
            guard let className = entry.className else {
                unresolved.append(entry.member)
                continue
            }
            if byClass[className] == nil { order.append(className) }
            byClass[className, default: []].append(entry.member)
        }
        var buckets = order.map {
            Bucket(className: $0, displayName: displayName($0), members: byClass[$0] ?? [])
        }
        buckets.sort {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        if !unresolved.isEmpty {
            buckets.append(Bucket(
                className: nil, displayName: unresolvedDisplayName, members: unresolved))
        }
        return buckets
    }

    static let unresolvedDisplayName = "Unresolved"
}

/// Shell-side English pluralization for group titles (`30 §5`).
///
/// Deliberately naive plus an irregulars map; a `classDisplayNamePlural`
/// descriptor field is the clean fix and is out of scope. A raw `className`
/// is returned unpluralized as the last-resort fallback, which is why plan 30
/// also sweeps a `classDisplayName` onto every provider class.
enum WPSClassNamePlural {
    private static let irregulars: [String: String] = [
        "person": "People",
        "child": "Children",
        "man": "Men",
        "woman": "Women",
    ]

    static func pluralize(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return trimmed }
        // Only the last word inflects: "Slurm Job" → "Slurm Jobs".
        var words = trimmed.split(separator: " ", omittingEmptySubsequences: false)
            .map(String.init)
        guard let last = words.last else { return trimmed }
        words[words.count - 1] = pluralizeWord(last)
        return words.joined(separator: " ")
    }

    private static func pluralizeWord(_ word: String) -> String {
        if let irregular = irregulars[word.lowercased()] {
            // Preserve the caller's capitalization style for lowercase inputs.
            return word.first?.isUppercase == false ? irregular.lowercased() : irregular
        }
        let lower = word.lowercased()
        if lower.hasSuffix("s") { return word }
        for suffix in ["x", "z", "ch", "sh"] where lower.hasSuffix(suffix) {
            return word + "es"
        }
        if lower.hasSuffix("y"), let beforeY = lower.dropLast().last, !"aeiou".contains(beforeY) {
            return String(word.dropLast()) + "ies"
        }
        return word + "s"
    }
}
