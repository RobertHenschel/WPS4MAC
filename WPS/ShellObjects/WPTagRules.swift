import Foundation
import WPSKit

/// The pure, dependency-free half of tag suggestion rules
/// (`32-tag-suggestion-rules.md`): the stored rule model, the matching
/// semantics, and the evaluator. Like `WPTagGrouping`, it is kept free of
/// AppKit and of every shell service so the test bundle — which links the kit
/// and the providers, not the app — can compile and cover it directly.
///
/// Nothing here knows what a thread or a person is. Both owner scenarios are
/// configuration over the generic details-column surface (`32 §4`).

/// How a criterion compares a subject's column value to its literal.
///
/// Deliberately **not** `WPSKit`'s `SearchOperator` (`32 §3`): that vocabulary
/// is dormant, lacks begins/ends-with, and extending a public kit enum is an
/// avoidable compatibility surface. The rule model is shell-owned.
enum WPTagRuleComparison: String, Codable, Sendable, CaseIterable {
    case contains, notContains, equals, notEquals, beginsWith, endsWith

    var displayName: String {
        switch self {
        case .contains: return "contains"
        case .notContains: return "does not contain"
        case .equals: return "is"
        case .notEquals: return "is not"
        case .beginsWith: return "begins with"
        case .endsWith: return "ends with"
        }
    }

    /// Both sides arrive already normalized (`ProviderTagNormalization`).
    func matches(value: String, literal: String) -> Bool {
        switch self {
        case .contains: return value.contains(literal)
        case .notContains: return !value.contains(literal)
        case .equals: return value == literal
        case .notEquals: return value != literal
        case .beginsWith: return value.hasPrefix(literal)
        case .endsWith: return value.hasSuffix(literal)
        }
    }

    /// A negative comparison is satisfied by the *absence* of a match, so a
    /// multi-valued column (address pills) must be all-of rather than any-of:
    /// "From does not contain purdue.edu" has to fail when any one recipient
    /// does contain it.
    var isNegative: Bool {
        self == .notContains || self == .notEquals
    }
}

struct WPTagRuleCriterion: Codable, Sendable, Hashable {
    var columnID: String
    var comparison: WPTagRuleComparison
    var value: String

    init(columnID: String, comparison: WPTagRuleComparison, value: String) {
        self.columnID = columnID
        self.comparison = comparison
        self.value = value
    }
}

/// One rule on a tag. Multiple rules per tag are OR-ed; a criteria rule's rows
/// are AND-ed (`32 §1`).
struct WPTagSuggestionRule: Codable, Sendable, Hashable {
    /// The subject class this rule is scoped to, e.g. `org.wps.imap.message`.
    var className: String
    var kind: Kind

    enum Kind: Codable, Sendable, Hashable {
        /// ANDed. **Empty matches nothing**, not everything — a half-edited
        /// rule must never spray suggestions across every listing.
        case criteria([WPTagRuleCriterion])
        /// Matches when a value the subject carries in any of
        /// `subjectColumnIDs` equals a value an existing member of the tag
        /// carries in `memberColumnID`. Nil member fields mean "the same as
        /// the subject", which is the thread case; the person case names a
        /// different class and column.
        case memberAffinity(
            subjectColumnIDs: [String],
            memberClassName: String?,
            memberColumnID: String?)
    }

    init(className: String, kind: Kind) {
        self.className = className
        self.kind = kind
    }

    /// The class whose members contribute values to an affinity rule.
    var effectiveMemberClassName: String? {
        guard case .memberAffinity(_, let memberClassName, _) = kind else { return nil }
        return memberClassName ?? className
    }

    /// The member column an affinity rule reads out of member snapshots.
    var effectiveMemberColumnID: String? {
        guard case .memberAffinity(let subjectColumnIDs, _, let memberColumnID) = kind else {
            return nil
        }
        return memberColumnID ?? subjectColumnIDs.first
    }
}

/// One suggestion for one object: which tag, and how to draw it. The label is
/// the same `WPSTagLabel` a real pill draws from, so a coloured tag's
/// suggestion is recognisably that tag (`31 §8`); `recordID` is what apply and
/// dismiss both need.
struct WPTagSuggestion: Sendable, Hashable {
    let tagRecordID: String
    let label: WPSTagLabel

    init(tagRecordID: String, label: WPSTagLabel) {
        self.tagRecordID = tagRecordID
        self.label = label
    }
}

/// Everything a container reload needs from one pass over the tag store
/// (`32 §5`, widened by `27 §16`).
///
/// `orderedTags` and `appliedRecordIDs` exist so the right-click Tag submenu can
/// be built **synchronously** when the menu pops up: `NSMenu` construction
/// cannot await, and both facts already fall out of this walk — the tag records
/// with their payloads, and which of them hold each displayed object.
struct WPTagColumnData: Sendable {
    var labels: [ObjectURI: [WPSTagLabel]]
    var suggestions: [ObjectURI: [WPTagSuggestion]]
    /// Every tag that exists, most recently used first (`WPTagRecencyOrder`).
    /// Independent of the displayed objects — a container full of untagged rows
    /// still offers the whole list.
    var orderedTags: [WPTagMenuEntry]
    /// Which tags already contain each displayed object, by record ID rather
    /// than by name, keyed by the same display URIs `labels` uses (so a shadow
    /// row and its target both answer).
    var appliedRecordIDs: [ObjectURI: Set<String>]

    init(
        labels: [ObjectURI: [WPSTagLabel]] = [:],
        suggestions: [ObjectURI: [WPTagSuggestion]] = [:],
        orderedTags: [WPTagMenuEntry] = [],
        appliedRecordIDs: [ObjectURI: Set<String>] = [:]
    ) {
        self.labels = labels
        self.suggestions = suggestions
        self.orderedTags = orderedTags
        self.appliedRecordIDs = appliedRecordIDs
    }
}

/// Builds the (title, value) pairs a rules-editor popup shows.
///
/// Pure and separately tested because getting it wrong corrupts *stored data*
/// silently: display names are **not** unique across providers ("Notion Row"
/// and "Calendar Event" are each declared twice), so a popup that maps
/// `indexOfSelectedItem` back into the source array stores the wrong class —
/// which is exactly how a rule displaying "Message" came to be saved as
/// `org.wps.imap.mailbox`. Every item carries its own value; nothing is ever
/// resolved by position.
enum WPTagRuleMenu {
    /// Order is preserved. A title shared by more than one entry is suffixed
    /// with its identifier so the user can tell the two apart.
    static func items(
        titles: [String], values: [String]
    ) -> [(title: String, value: String)] {
        precondition(titles.count == values.count)
        var counts: [String: Int] = [:]
        for title in titles { counts[title, default: 0] += 1 }
        return zip(titles, values).map { title, value in
            counts[title, default: 0] > 1
                ? (title: "\(title) (\(value))", value: value)
                : (title: title, value: value)
        }
    }
}

/// The pure matching engine. It reads a subject only through the two
/// synchronous, provider-neutral accessors every `WPObject` has —
/// `detailsValue(for:)` and `addressPills(for:)` — and a member only through
/// the text values its snapshot already carries. No I/O, no provider calls.
enum WPTagRuleEvaluator {

    // MARK: - Subject values

    /// Every value the subject carries in one column, normalized, empties
    /// dropped. An `.addressPills` column contributes each pill's **real
    /// address** rather than its display name, so `From ends with
    /// @purdue.edu` is precise; when a provider returns no structured pills,
    /// the `.text` summary is the fallback (`32 §3`).
    static func subjectValues(
        of subject: WPObject, columnID: String, kind: DetailsValueKind?
    ) -> [String] {
        if kind == .addressPills, let pills = subject.addressPills(for: columnID) {
            return pills.map(\.address).map(ProviderTagNormalization.normalize)
                .filter { !$0.isEmpty }
        }
        switch subject.detailsValue(for: columnID) {
        case .text(let value):
            let normalized = ProviderTagNormalization.normalize(value)
            return normalized.isEmpty ? [] : [normalized]
        // Date/byte-size/number columns never match: the editor does not offer
        // them, and inventing a string form would make a rule's meaning depend
        // on a locale-formatted display value.
        case .number, .byteSize, .date, .none:
            return []
        }
    }

    /// Splits one member snapshot value into the individual values it stands
    /// for. Only a `multiValue` column carries more than one (`32 §3`).
    static func memberValues(from value: DetailsValue, multiValue: Bool) -> [String] {
        guard case .text(let text) = value else { return [] }
        let parts = multiValue ? text.components(separatedBy: ", ") : [text]
        return parts.map(ProviderTagNormalization.normalize).filter { !$0.isEmpty }
    }

    // MARK: - Matching

    static func matches(
        criterion: WPTagRuleCriterion,
        subject: WPObject,
        columnKinds: [String: DetailsValueKind]
    ) -> Bool {
        let literal = ProviderTagNormalization.normalize(criterion.value)
        let values = subjectValues(
            of: subject, columnID: criterion.columnID, kind: columnKinds[criterion.columnID])
        guard !values.isEmpty else {
            // No value at all cannot satisfy a positive criterion. A negative
            // one is satisfied — a message with no Cc genuinely does not have
            // a Cc containing anything.
            return criterion.comparison.isNegative && !literal.isEmpty
        }
        if criterion.comparison.isNegative {
            return values.allSatisfy { criterion.comparison.matches(value: $0, literal: literal) }
        }
        return values.contains { criterion.comparison.matches(value: $0, literal: literal) }
    }

    /// Whether one rule fires for `subject`. `memberValues` is the pre-built
    /// value set for this (tag, rule) pair; it is empty for criteria rules.
    static func matches(
        rule: WPTagSuggestionRule,
        subject: WPObject,
        columnKinds: [String: DetailsValueKind],
        memberValues: Set<String>
    ) -> Bool {
        guard subject.className == rule.className else { return false }
        switch rule.kind {
        case .criteria(let criteria):
            guard !criteria.isEmpty else { return false }
            return criteria.allSatisfy {
                matches(criterion: $0, subject: subject, columnKinds: columnKinds)
            }
        case .memberAffinity(let subjectColumnIDs, _, _):
            guard !memberValues.isEmpty else { return false }
            return subjectColumnIDs.contains { columnID in
                subjectValues(of: subject, columnID: columnID, kind: columnKinds[columnID])
                    .contains { memberValues.contains($0) }
            }
        }
    }

    /// Whether any of a tag's rules fires. Rules are OR-ed, so the first match
    /// wins and a tag is suggested at most once for an object.
    static func matchesAnyRule(
        _ rules: [WPTagSuggestionRule],
        subject: WPObject,
        columnKinds: [String: DetailsValueKind],
        memberValuesByRuleIndex: [Int: Set<String>]
    ) -> Bool {
        for (index, rule) in rules.enumerated() {
            if matches(
                rule: rule, subject: subject, columnKinds: columnKinds,
                memberValues: memberValuesByRuleIndex[index] ?? [])
            {
                return true
            }
        }
        return false
    }
}
