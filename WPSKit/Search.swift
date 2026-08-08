import Foundation

/// The value type of a searchable field, which determines the operators the
/// Criteria page offers and how a criterion's `value` string is interpreted.
public enum SearchValueKind: String, Sendable, Codable {
    case text
    case date
    case number
    case boolean
}

/// One property a provider can match search criteria against. The `id` is
/// stable and provider-scoped (reuse the details-column id where one exists so
/// properties and columns stay one vocabulary); `valueKind` alone determines
/// which operators apply.
public struct SearchFieldDescriptor: Sendable, Hashable {
    public let id: String
    public let displayName: String
    public let valueKind: SearchValueKind
    /// A text field whose backend can only test **substring containment**, so a
    /// glob cannot be honored — IMAP's Message Text is the motivating case: the
    /// server runs `BODY` and no body exists client-side to apply a residual
    /// pattern to (`37 §8.4`). Such a field reads as "contains" in the Criteria
    /// page, and the surrounding `*`s an owner naturally types next to the glob
    /// fields are stripped rather than searched for literally (ADR-0102).
    public let isSubstringOnly: Bool

    public init(
        id: String, displayName: String, valueKind: SearchValueKind,
        isSubstringOnly: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.valueKind = valueKind
        self.isSubstringOnly = isSubstringOnly
    }
}

/// The value handling of a substring-only text field (`SearchFieldDescriptor
/// .isSubstringOnly`). Pure, and shared so the compiler that builds the server
/// key and the page that warns about a value it cannot honor agree by
/// construction.
public enum SearchSubstringValue {
    /// The substring to send, or nil when the value constrains nothing.
    ///
    /// `*purdue*` means "contains purdue" to anyone who just typed `*purdue*`
    /// into the From field one row above, and a body containing a literal
    /// asterisk-purdue-asterisk is not a thing anyone searches for — so the
    /// surrounding wildcard runs are stripped. Interior wildcards have no
    /// substring equivalent at all and stay literal; `unsupportedWildcards`
    /// reports them so the owner is told rather than handed an empty result.
    public static func term(_ raw: String) -> String? {
        var value = Substring(raw.trimmingCharacters(in: .whitespaces))
        while value.first == "*" { value = value.dropFirst() }
        while value.last == "*" { value = value.dropLast() }
        let term = value.trimmingCharacters(in: .whitespaces)
        return term.isEmpty ? nil : term
    }

    /// Whether the value still carries wildcards after the surrounding ones are
    /// stripped, i.e. wildcards this field cannot honor.
    public static func unsupportedWildcards(_ raw: String) -> Bool {
        guard let term = term(raw) else { return false }
        return term.contains("*") || term.contains("?")
    }
}

/// One object class a provider makes available to generic search, together
/// with the class-specific field vocabulary used to build criteria groups.
///
/// The trailing presentation members let a provider describe how its grouped
/// result folder should look and open, so the generic Object Search provider
/// stays free of per-provider knowledge. All three are optional: a provider
/// that leaves them nil gets the class display name as the folder name, a
/// generic stack badge, and a plain Details view.
public struct SearchClassDescriptor: Sendable, Hashable {
    public let typeID: String
    public let displayName: String
    public let fields: [SearchFieldDescriptor]
    /// The grouped-view result folder's display name; `nil` uses `displayName`.
    public let folderDisplayName: String?
    /// SF Symbol name for the result folder's badge; `nil` uses a generic stack.
    public let iconSymbolName: String?
    /// A provider container-pane id the result folder should open in (e.g. a
    /// mail reading pane); `nil` opens the folder in Details view.
    public let preferredPaneID: String?

    public init(
        typeID: String, displayName: String, fields: [SearchFieldDescriptor],
        folderDisplayName: String? = nil, iconSymbolName: String? = nil,
        preferredPaneID: String? = nil
    ) {
        self.typeID = typeID
        self.displayName = displayName
        self.fields = fields
        self.folderDisplayName = folderDisplayName
        self.iconSymbolName = iconSymbolName
        self.preferredPaneID = preferredPaneID
    }
}

/// The comparison a criterion applies. The valid set for a field is derived
/// solely from its `SearchValueKind` (see `SearchOperator.operators(for:)`),
/// so the criteria model carries no per-field operator list.
///
/// These are deliberately **the ⌘F Find semantics** (`37 §7.3`, owner decision
/// `37 §15.10`): a text criterion is a glob-within-substring `FindPattern`, and
/// dates and numbers are inclusive *ranges* rather than one-sided comparisons —
/// so what the owner learns in the find bar is what a saved search means. The
/// vocabulary was reshaped from the original dormant set (contains/before/
/// greaterThan/…) while nothing implemented or persisted it; it is frozen now.
public enum SearchOperator: String, Sendable, Codable, CaseIterable {
    /// text — `FindPattern`: `*` = any run, `?` = one character, folded, and
    /// matched anywhere in the value.
    case matches
    case notMatches
    /// date — inclusive whole-day range. `value` / `secondValue` are
    /// `YYYY/MM/DD`; either may be empty for an open-ended bound.
    case dateRange
    /// date — a relative window that never goes stale in a *saved* search.
    /// `value` = decimal hours.
    case withinLast
    /// number — inclusive range. `value` / `secondValue` are decimal (or a
    /// `12 MB`-style byte size for a size field); either may be empty.
    case numberRange
    // boolean
    case isTrue
    case isFalse

    /// The operators offered for a value kind. Every field of a kind offers
    /// exactly this set — there are no per-field restrictions.
    public static func operators(for kind: SearchValueKind) -> [SearchOperator] {
        switch kind {
        case .text: return [.matches, .notMatches]
        case .date: return [.dateRange, .withinLast]
        case .number: return [.numberRange]
        case .boolean: return [.isTrue, .isFalse]
        }
    }

    /// The label for this operator on a field whose comparison is substring
    /// containment rather than a glob match (`SearchFieldDescriptor
    /// .isSubstringOnly`), so the page never invites a pattern it cannot honor.
    public func displayName(substringOnly: Bool) -> String {
        guard substringOnly else { return displayName }
        switch self {
        case .matches: return "contains"
        case .notMatches: return "does not contain"
        default: return displayName
        }
    }

    public var displayName: String {
        switch self {
        case .matches: return "matches"
        case .notMatches: return "does not match"
        case .dateRange: return "between"
        case .withinLast: return "within last"
        case .numberRange: return "between"
        case .isTrue: return "is true"
        case .isFalse: return "is false"
        }
    }

    /// Whether this operator needs no typed value (boolean predicates).
    public var isValueless: Bool {
        self == .isTrue || self == .isFalse
    }

    /// Whether this operator reads `SearchCriterion.secondValue` as the upper
    /// bound of a range, so an editor knows to show two value controls.
    public var isRange: Bool {
        self == .dateRange || self == .numberRange
    }

    /// Whether the operator is satisfied by the *absence* of a match. Such a
    /// criterion can never be narrowed by an over-approximating server-side
    /// prefilter (`37 §8.4`) and must be evaluated exactly.
    public var isNegative: Bool { self == .notMatches }
}

/// How the criteria of a query combine.
public enum SearchConjunction: String, Sendable, Codable {
    /// AND — an object must satisfy every criterion.
    case all
    /// OR — an object must satisfy at least one criterion.
    case any
}

/// One condition: a field, an operator, and one or two value strings
/// interpreted per the operator (`matches`/`notMatches` = a `FindPattern`;
/// `withinLast` = decimal hours; `dateRange` = `YYYY/MM/DD` bounds;
/// `numberRange` = decimal or byte-size bounds; boolean = "").
///
/// `secondValue` is the upper bound of a range operator. It decodes as `nil`
/// when absent, so the type could grow it additively.
public struct SearchCriterion: Sendable, Codable, Hashable {
    public var fieldID: String
    public var op: SearchOperator
    public var value: String
    /// Upper bound for `dateRange` / `numberRange`; nil or empty = open-ended.
    public var secondValue: String?

    public init(
        fieldID: String, op: SearchOperator, value: String, secondValue: String? = nil
    ) {
        self.fieldID = fieldID
        self.op = op
        self.value = value
        self.secondValue = secondValue
    }
}

/// One place a search can run — an IMAP account today, any provider sub-scope
/// (a Notion database, an SSH host, …) later. Discovered live via
/// `ObjectProvider.searchScopes()`; only the `id` is persisted (in
/// `SearchQuery.scopeIDs`), so the descriptor can carry display metadata freely.
/// The `id` is opaque and provider-owned — a provider recognizes exactly its own
/// ids when a query names them.
public struct SearchScope: Sendable, Hashable {
    public let id: String
    public let displayName: String
    public let providerID: String
    public let providerDisplayName: String
    /// Whether include/exclude container roots can bound this scope.
    public let supportsHierarchy: Bool
    /// Whether the provider refuses to search this scope without an include root.
    public let requiresRoot: Bool

    public init(
        id: String, displayName: String, providerID: String, providerDisplayName: String,
        supportsHierarchy: Bool = false, requiresRoot: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.providerID = providerID
        self.providerDisplayName = providerDisplayName
        self.supportsHierarchy = supportsHierarchy
        self.requiresRoot = requiresRoot
    }
}

/// A saved search's criteria, combined by `conjunction`, optionally restricted to
/// a set of scopes. The flat criteria list admits only Match All / Match Any (no
/// nested boolean trees in phase 1); the wrapper can grow structure later without
/// rewriting the stored JSON.
public struct SearchQuery: Sendable, Codable, Hashable {
    public var conjunction: SearchConjunction
    public var criteria: [SearchCriterion]
    /// The scopes to search. `nil` means every scope of every provider (the
    /// default, which also auto-includes scopes added later); an explicit list
    /// means exactly those scopes; `[]` means nothing. A provider keeps only the
    /// ids it owns and, given a non-nil selection that names none of its scopes,
    /// contributes nothing.
    public var scopeIDs: [String]?

    public init(
        conjunction: SearchConjunction, criteria: [SearchCriterion], scopeIDs: [String]? = nil
    ) {
        self.conjunction = conjunction
        self.criteria = criteria
        self.scopeIDs = scopeIDs
    }
}

/// One enabled provider in a generic object search, optionally narrowed to
/// provider-owned sub-scopes and hierarchy roots. Root strings are stable
/// container URIs interpreted only by the addressed provider.
public struct SearchSource: Sendable, Codable, Hashable {
    public var providerID: String
    public var scopeIDs: [String]?
    public var includeRoots: [String]
    public var excludeRoots: [String]

    public init(
        providerID: String, scopeIDs: [String]? = nil, includeRoots: [String] = [],
        excludeRoots: [String] = []
    ) {
        self.providerID = providerID
        self.scopeIDs = scopeIDs
        self.includeRoots = includeRoots
        self.excludeRoots = excludeRoots
    }
}

/// One generic-search criteria section. Conditions combine within the group;
/// results from all active groups are unioned by the generic search provider.
public struct SearchCriteriaGroup: Sendable, Codable, Hashable {
    public var providerID: String
    public var typeID: String
    public var conjunction: SearchConjunction
    public var criteria: [SearchCriterion]

    public init(
        providerID: String, typeID: String, conjunction: SearchConjunction,
        criteria: [SearchCriterion]
    ) {
        self.providerID = providerID
        self.typeID = typeID
        self.conjunction = conjunction
        self.criteria = criteria
    }
}

/// The persisted query owned by the generic Object Search provider. Empty
/// sources match nothing; groups whose provider is not enabled remain inert.
public struct ObjectSearchQuery: Sendable, Codable, Hashable {
    public var sources: [SearchSource]
    public var groups: [SearchCriteriaGroup]
    /// Class-independent conditions on the base-class dates — the **"Any Object"**
    /// section (`48 §7`). Field ids are the universal column ids
    /// (`WPUniversalDateField`), so the operators are the ordinary
    /// `dateRange`/`withinLast` and the Criteria page reuses its date controls.
    ///
    /// Semantics, deliberately simple:
    ///
    ///     match = (union of the per-class groups, unchanged) ∧ (every universal criterion)
    ///
    /// One implicit Match-All conjunction. These are **never** injected into a
    /// per-class group: a Match-Any group would OR them and turn a narrowing
    /// date window into a widening one.
    public var universalCriteria: [SearchCriterion]

    public init(
        sources: [SearchSource] = [], groups: [SearchCriteriaGroup] = [],
        universalCriteria: [SearchCriterion] = []
    ) {
        self.sources = sources
        self.groups = groups
        self.universalCriteria = universalCriteria
    }

    /// Hand-written for ADR-0089's reason: this type is reached through
    /// `WPSavedSearchPayload`'s own lenient decode, and a synthesized `Codable`
    /// fails outright on a missing key for a non-optional property — so a query
    /// written before plan 48 would stop decoding the moment this field existed.
    /// Every key is optional-with-default, in both directions.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sources = try values.decodeIfPresent([SearchSource].self, forKey: .sources) ?? []
        groups = try values.decodeIfPresent([SearchCriteriaGroup].self, forKey: .groups) ?? []
        universalCriteria = try values.decodeIfPresent(
            [SearchCriterion].self, forKey: .universalCriteria) ?? []
    }
}

/// The two class-independent date fields of the "Any Object" section (`48 §7.1`).
///
/// The ids **are** the universal Details column ids, so one vocabulary serves the
/// column, the criterion, and the find bar. This enum is the single mapping from
/// a field id to the value on the object — shared by the Criteria page (which
/// offers the fields), the planner (which knows a universal criterion is real
/// work), and the shell's exact filter (which enforces it), so the three can
/// never disagree about what "Updated" reads.
public enum WPUniversalDateField: String, CaseIterable, Sendable {
    case created = "wps.col.created"
    case updated = "wps.col.updated"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .created: return "Created"
        case .updated: return "Updated"
        }
    }

    public var descriptor: SearchFieldDescriptor {
        SearchFieldDescriptor(id: id, displayName: displayName, valueKind: .date)
    }

    public static var descriptors: [SearchFieldDescriptor] {
        allCases.map(\.descriptor)
    }

    /// The field a criterion names, or nil when it is not a universal one.
    public static func field(forID id: String) -> WPUniversalDateField? {
        WPUniversalDateField(rawValue: id)
    }

    /// This field's value on `object`, as the shared evaluator wants it.
    ///
    /// **`SearchFieldValue.none` is qualified** on purpose: a bare `.none` in a
    /// `SearchFieldValue?`-returning position is `Optional.none`, i.e. "unknown
    /// field" — the opposite meaning, and a recurring bug in this codebase. Here
    /// it must be "the field applies but carries no value", which is what makes
    /// an undated object fail a dated criterion (`48 §3` rule 1).
    public func value(for object: WPObject) -> SearchFieldValue {
        let date: Date?
        switch self {
        case .created: date = object.createdAt
        case .updated: date = object.updatedAt
        }
        return date.map { SearchFieldValue.date($0) } ?? SearchFieldValue.none
    }
}

/// The portion of an object search dispatched to one provider. It contains
/// only that provider's source bounds and criteria groups, plus an optional
/// activity token: when set, the provider may report progress for a slow
/// search by calling `ProviderHost.updateContainerActivity(_:message:)` with
/// it. The generic Search provider owns the token's lifecycle (begin/end), so
/// a provider only ever *updates* it — never begins or ends it.
public struct SearchProviderQuery: Sendable {
    public var source: SearchSource
    public var groups: [SearchCriteriaGroup]
    public var activityToken: ProviderActivityToken?
    /// The shell's remaining result budget (`37 §4.2`). A provider *should*
    /// treat it as a **fetch** bound and stop walking once it has this many
    /// matches, not merely trim what it returns; the shell truncates to the
    /// budget regardless. `nil` is unbounded.
    public var resultLimit: Int?
    /// The universal date criteria as a **prefilter hint** (`48 §7.2`), nil when
    /// the query carries none.
    ///
    /// The `resultLimit` shape exactly: a provider that can push a date bound to
    /// its backend *should* narrow with it, but the shell applies every universal
    /// criterion exactly on the union regardless — so a provider may ignore this
    /// (most do) and may safely over-approximate. Under-approximating is the one
    /// thing it may not do: a bound must never exclude an object the exact pass
    /// would have kept, which is why IMAP widens its day-granularity bound and
    /// Tracker keeps its 26 h slop.
    public var universalDateBounds: WPUniversalDateBounds?

    public init(
        source: SearchSource, groups: [SearchCriteriaGroup],
        activityToken: ProviderActivityToken? = nil,
        resultLimit: Int? = nil,
        universalDateBounds: WPUniversalDateBounds? = nil
    ) {
        self.source = source
        self.groups = groups
        self.activityToken = activityToken
        self.resultLimit = resultLimit
        self.universalDateBounds = universalDateBounds
    }
}

/// A half-open instant range per universal date field, derived from the query's
/// universal criteria (`48 §7.2`). `from` is inclusive, `until` exclusive; either
/// may be nil for an open side.
public struct WPUniversalDateBounds: Sendable, Hashable {
    public var createdFrom: Date?
    public var createdUntil: Date?
    public var updatedFrom: Date?
    public var updatedUntil: Date?

    public init(
        createdFrom: Date? = nil, createdUntil: Date? = nil,
        updatedFrom: Date? = nil, updatedUntil: Date? = nil
    ) {
        self.createdFrom = createdFrom
        self.createdUntil = createdUntil
        self.updatedFrom = updatedFrom
        self.updatedUntil = updatedUntil
    }

    public var isEmpty: Bool {
        createdFrom == nil && createdUntil == nil
            && updatedFrom == nil && updatedUntil == nil
    }

    public func from(_ field: WPUniversalDateField) -> Date? {
        field == .created ? createdFrom : updatedFrom
    }

    public func until(_ field: WPUniversalDateField) -> Date? {
        field == .created ? createdUntil : updatedUntil
    }

    /// Widens every bound by `interval` on each side.
    ///
    /// The pushdown discipline in one call: a backend whose stored value is not
    /// exactly what `createdAt` means — IMAP's INTERNALDATE versus the header
    /// Date, Roundup's printed-versus-filtered timezone frame — must send an
    /// **over**-approximation and let the shell's exact pass trim it.
    public func widened(by interval: TimeInterval) -> WPUniversalDateBounds {
        WPUniversalDateBounds(
            createdFrom: createdFrom?.addingTimeInterval(-interval),
            createdUntil: createdUntil?.addingTimeInterval(interval),
            updatedFrom: updatedFrom?.addingTimeInterval(-interval),
            updatedUntil: updatedUntil?.addingTimeInterval(interval))
    }
}

/// Which of a provider's search scopes a stored container root belongs to
/// (`37 §16.6`).
///
/// The Sources page lists include/exclude roots by the object's own title, so with
/// several scopes configured "INBOX" is ambiguous — every mail account has one.
/// That ambiguity is what hid the `§16.4` bug, where an account-level root was
/// dropped and its whole account silently excluded. The page already holds the
/// provider's `SearchScope`s, so all it needs is the mapping from a root back to
/// its scope; only the provider can supply that, because only it knows how its own
/// URIs are shaped.
///
/// **Must not perform I/O and must not be async:** this is called for every stored
/// root every time the page is built. A root URI is always one this provider's
/// source owns, so a provider may safely treat an unrecognized shape as "the scope
/// itself" (an account/database picked directly *is* a scope).
///
/// Adopted via `as?` — no `ObjectProvider` requirement, so no witness-table change
/// and no lockstep version bump (the `WPScopedSearchFields` precedent).
public protocol WPSearchRootScoping {
    /// The `SearchScope.id` this root lives under, or nil when the provider does
    /// not recognize the URI at all.
    func searchScopeID(forRoot rawURI: String) -> String?
}

/// Per-scope searchable fields, for a provider whose field vocabulary is not
/// one fixed list per class but varies by scope — a Notion database's schema
/// properties being the motivating case (`37 §7.2`, `§9`).
///
/// Deliberately a **separate protocol** adopted via `as?`, not an
/// `ObjectProvider` requirement: adding a requirement would change the witness
/// table every provider bundle links against and force the ADR-0062 lockstep
/// version bump, which is exactly the trap plan 30 documented. This is the
/// `WPChildPositionProxy` / `WPHomogeneousMemberContainer` pattern.
public protocol WPScopedSearchFields {
    /// Extra searchable fields contributed by one scope of one class, beyond
    /// the class's own `SearchClassDescriptor.fields`. Return `[]` when the
    /// scope adds nothing. Field ids must be stable and should reuse the
    /// details-column id where one exists, so criteria and columns stay one
    /// vocabulary.
    func searchableFields(scopeID: String, typeID: String) async -> [SearchFieldDescriptor]
}

