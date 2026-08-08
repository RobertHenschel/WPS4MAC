import Foundation
import WPSKit

/// The pure, dependency-free half of Search Folders (`37-search-folders.md`):
/// the stored payload, the group identity grammar, and the dispatch planning
/// rules. Like `WPTagGrouping` and `WPTagRules`, it is kept free of AppKit and
/// of every shell service so the test bundle — which links the kit and the
/// providers, not the app — can compile and cover it directly.

/// What a Search Folder stores: the query, and whether results are grouped.
///
/// The query is the kit's `ObjectSearchQuery` **verbatim** — sources (which
/// provider, which scopes, which include/exclude roots) plus criteria groups.
/// Results are never stored: a Search Folder's query is durable, its results are
/// always live (`37 §1`).
struct WPSavedSearchPayload: Codable, Sendable, Hashable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int
    var query: ObjectSearchQuery
    /// Whether opening this search shows virtual by-class subfolders (`37 §10`).
    /// Default **off**: flat is the heterogeneous surface a search wants.
    var groupByType: Bool

    init(
        schemaVersion: Int = currentSchemaVersion,
        query: ObjectSearchQuery = ObjectSearchQuery(),
        groupByType: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.query = query
        self.groupByType = groupByType
    }

    /// Hand-written because a synthesized `Codable` fails outright on a missing
    /// key for a non-optional property, and because this payload is reached
    /// through a lenient decode: ADR-0089's rule is that any such `Codable`
    /// gets hand-written decoding *before* it ever grows a field. Every key
    /// after `schemaVersion` is optional-with-default, so a payload written by
    /// an older build keeps decoding and an older build ignores extra keys.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        query = try values.decodeIfPresent(ObjectSearchQuery.self, forKey: .query)
            ?? ObjectSearchQuery()
        groupByType = try values.decodeIfPresent(Bool.self, forKey: .groupByType) ?? false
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

/// Pure builder/parser for the `wpssearch://` group identity (`37 §3.3`).
///
/// Both segments are percent-encoded: a decoded abstract record ID may
/// legitimately contain `/` (the `isSafeRecordID` lesson from the Galerie and
/// Request Tracker parsers, and ADR-0097's restatement of it). Unlike
/// `WPTagGroupURI` there is **no `unresolved` form** — search results are live
/// provider objects, never unresolved shadows — so a class segment is always
/// present.
enum WPSearchGroupURI {
    static let scheme = "wpssearch"

    private static let allowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func uri(searchRecordID: String, memberClassName: String) -> ObjectURI {
        ObjectURI(
            "\(scheme)://group/\(encode(searchRecordID))/class/\(encode(memberClassName))")
    }

    /// nil when `uri` is not a search-group identity.
    static func parse(_ uri: ObjectURI) -> (searchRecordID: String, memberClassName: String)? {
        let prefix = "\(scheme)://group/"
        guard uri.rawValue.hasPrefix(prefix) else { return nil }
        let segments = uri.rawValue.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count == 3, segments[1] == "class",
              let recordID = segments[0].removingPercentEncoding, !recordID.isEmpty,
              let className = segments[2].removingPercentEncoding, !className.isEmpty
        else { return nil }
        return (recordID, className)
    }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// How one include/exclude root is labelled in the Sources page (`37 §16.6`).
///
/// Pure so the rule is testable without a notebook: the page supplies what it
/// resolved, this decides what the row says.
enum WPSearchRootLabel {
    /// - `scopeName`: the owning scope's display name, when the provider could
    ///   name it ("Cendio").
    /// - `title`: the root object's own title ("INBOX"), or nil when it has not
    ///   resolved yet.
    /// - `isWholeScope`: the root *is* the scope — an account or database picked
    ///   directly, which is the case `§16.4` showed is easy to misread.
    /// - `isMissing`: resolved to nothing, so it currently has no effect.
    /// - `fallback`: the raw URI, the last resort when nothing resolved.
    static func text(
        scopeName: String?, title: String?, isWholeScope: Bool, isMissing: Bool,
        fallback: String
    ) -> String {
        var text: String
        switch (scopeName, title) {
        case (let scope?, _) where isWholeScope:
            // Spelled out, because "Cendio" alone next to "Cendio ▸ INBOX" reads
            // like an unfinished row rather than "the whole account".
            text = "\(scope) (all folders)"
        case (let scope?, let title?):
            text = "\(scope) ▸ \(title)"
        case (let scope?, nil):
            text = scope
        case (nil, let title?):
            text = title
        case (nil, nil):
            text = fallback
        }
        if isMissing { text += " (missing)" }
        return text
    }
}

/// How one Search Folder query fans out into per-provider dispatch slices
/// (`37 §4.1`). Pure so the gating, ordering, and per-class grouping rules are
/// directly testable without a provider registry.
enum WPSearchPlanning {
    /// One dispatch: a provider, and all of one class's groups in a single call
    /// so the provider unions them itself rather than paying one round-trip per
    /// group (the V1 rule).
    struct Slice: Equatable {
        let providerID: String
        let typeID: String
        let source: SearchSource
        let groups: [SearchCriteriaGroup]
    }

    /// The slices to dispatch, in the query's own source order, then first-seen
    /// class order within each source. A group with no criteria is dropped
    /// entirely: an empty group matches nothing, so dispatching it would be
    /// pure cost (and a provider seeing it might read it as "match all").
    ///
    /// `memberClassName` narrows the dispatch to one result class — opening a
    /// Search Folder's "Messages" group must not go and query Notion as well
    /// (`37 §16.7`). Both adopters use their class name as the search `typeID`;
    /// a provider that does not cannot be narrowed this way, so an empty match
    /// falls back to the full set and the caller's class filter still applies.
    /// Narrowing can only ever remove slices that could not have contributed a
    /// member of this class.
    /// `searchableTypeIDs` answers "which classes does this provider offer?" and
    /// is consulted **only** for a universal-only query, where there are no
    /// groups to name the classes (see `synthesizedSlices`). A caller that has no
    /// registry — every pure planning test — passes nothing and gets the
    /// group-driven behaviour unchanged.
    static func slices(
        for query: ObjectSearchQuery, memberClassName: String? = nil,
        searchableTypeIDs: (String) -> [String] = { _ in [] }
    ) -> [Slice] {
        let all = allSlices(for: query, searchableTypeIDs: searchableTypeIDs)
        guard let memberClassName else { return all }
        let narrowed = all.filter { $0.typeID == memberClassName }
        return narrowed.isEmpty ? all : narrowed
    }

    private static func allSlices(
        for query: ObjectSearchQuery, searchableTypeIDs: (String) -> [String]
    ) -> [Slice] {
        var result: [Slice] = []
        for source in query.sources {
            let providerGroups = query.groups.filter {
                $0.providerID == source.providerID && !$0.criteria.isEmpty
            }
            guard !providerGroups.isEmpty else {
                result.append(
                    contentsOf: synthesizedSlices(
                        for: query, source: source, searchableTypeIDs: searchableTypeIDs))
                continue
            }
            var order: [String] = []
            var byType: [String: [SearchCriteriaGroup]] = [:]
            for group in providerGroups {
                if byType[group.typeID] == nil { order.append(group.typeID) }
                byType[group.typeID, default: []].append(group)
            }
            for typeID in order {
                result.append(
                    Slice(
                        providerID: source.providerID, typeID: typeID, source: source,
                        groups: byType[typeID] ?? []))
            }
        }
        return result
    }

    /// A source with **no criteria groups of its own** still has work to do when
    /// the query carries an effective universal criterion (`48 §7.1`): "everything
    /// updated in the last 7 days across my accounts" is precisely the query the
    /// feature exists for, and it names no class anywhere.
    ///
    /// **One** empty-criteria slice per source — not one per class, which the
    /// plan text proposed (`48 §16`). A `SearchProviderQuery` carries no class,
    /// and every adopter decides which of its classes to search from
    /// `query.groups`; with no groups it searches its whole space. So one slice
    /// per class would ask each provider to do exactly the same full walk N
    /// times — three paginated walks per Tracker class instead of one — and the
    /// union would then dedup the duplicates. The slice's `typeID` is a label
    /// only: it makes a group window's `memberClassName` narrowing miss, which
    /// falls back to the full set with the caller's class filter still applied,
    /// exactly as `slices(for:memberClassName:)` already documents.
    ///
    /// Bounded by the provider date bounds, the 2,000-result cap, and truncation
    /// reporting — not silently skipped.
    ///
    /// A virgin folder (no groups **and** no universal criteria) still yields
    /// nothing and opens instantly and empty.
    private static func synthesizedSlices(
        for query: ObjectSearchQuery, source: SearchSource,
        searchableTypeIDs: (String) -> [String]
    ) -> [Slice] {
        guard WPUniversalCriteria.isEffective(query.universalCriteria),
              let label = searchableTypeIDs(source.providerID).first
        else { return [] }
        return [Slice(providerID: source.providerID, typeID: label, source: source, groups: [])]
    }

    /// Combines the per-slice results of a **concurrent** dispatch (`37 §16.8`).
    ///
    /// Ordered by slice, never by completion, so a listing does not reshuffle
    /// between runs just because one provider answered faster; de-duplicated by
    /// key across slices; truncated at `cap`, reporting whether anything was cut.
    /// Pure so exactly these three properties are testable — they are the whole
    /// risk of going parallel.
    static func union<Item>(
        _ perSlice: [[Item]], cap: Int, key: (Item) -> String
    ) -> (items: [Item], truncated: Bool) {
        var items: [Item] = []
        var seen = Set<String>()
        var truncated = false
        for slice in perSlice {
            for item in slice where seen.insert(key(item)).inserted {
                guard items.count < cap else {
                    truncated = true
                    break
                }
                items.append(item)
            }
        }
        return (items, truncated)
    }

    /// Whether the query will do any real work — V1's `hasSearchableWork`. A
    /// virgin Search Folder (no sources, no groups, no universal criteria) must
    /// open instantly and empty rather than running a wide accidental search
    /// (`37 §3.2`).
    ///
    /// Extended for `48 §7.1`: an enabled source plus an effective universal
    /// criterion **is** work, even with no class group anywhere. The registry
    /// lookup is only needed to enumerate that source's classes, so a caller
    /// without one still gets the group-driven answer.
    static func hasSearchableWork(
        _ query: ObjectSearchQuery,
        searchableTypeIDs: (String) -> [String] = { _ in [] }
    ) -> Bool {
        !slices(for: query, searchableTypeIDs: searchableTypeIDs).isEmpty
    }
}
