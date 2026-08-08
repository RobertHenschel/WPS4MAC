import Foundation
import WPSKit

/// Everything `WPSearchService` needs from the provider registry, as a protocol
/// so the dispatch rules are testable without the app's `ProviderRegistry`
/// (the injected-seam pattern RT/Slurm/Tracker use for their transports).
///
/// Main-actor isolated because the real `ProviderRegistry` is, and the service
/// that consumes it is too.
@MainActor
protocol WPSearchProviderLookup {
    func provider(id: String) -> (any ObjectProvider)?
    var allProviders: [any ObjectProvider] { get }
}

/// Where a search reports progress. The app passes its `ProviderHost` bridge, so
/// a search's activity reaches the same bottom-of-window activity bar a
/// provider's enumeration does; tests pass a recorder.
protocol WPSearchActivitySink: Sendable {
    func begin(for uri: ObjectURI, message: String) -> ProviderActivityToken
    func update(_ token: ProviderActivityToken, message: String)
    func end(_ token: ProviderActivityToken)
}

/// One slice with its provider already resolved, so the concurrent tasks touch
/// neither the registry nor the activity sink (both actor-bound).
private struct PreparedSlice: Sendable {
    let index: Int
    let provider: any ObjectProvider
    let displayName: String
    let slice: WPSearchPlanning.Slice
}

/// One slice's outcome, carried back out of a concurrent task.
///
/// `@unchecked Sendable` for the reason `WPObjectCreationRequest` is: the
/// contained `WPObject`s are immutable snapshots the provider just built and
/// hands over, and the conformance only bridges Swift's spelling of that.
private struct SliceOutcome: @unchecked Sendable {
    let index: Int
    let objects: [WPObject]
    /// The provider's display name when its slice failed; nil on success.
    let failure: String?
}

/// One completed search.
struct WPSearchResults {
    var objects: [WPObject]
    /// The global cap was reached, so this listing is a prefix of the matches.
    /// Never silent — the caller words it on the activity surface (`37 §4.2`).
    var truncated: Bool
    /// Providers whose slice failed, by display name. One dead source must not
    /// empty the window (`37 §4.1.5`, `§6`).
    var failedProviders: [String]

    static let empty = WPSearchResults(objects: [], truncated: false, failedProviders: [])
}

/// The runtime Find engine (`37 §4`): it turns a Search Folder's stored
/// `ObjectSearchQuery` into per-provider `SearchProviderQuery` slices, dispatches
/// them **live**, and unions the results.
///
/// It holds no cache and writes nothing: a Search Folder's query is durable, its
/// results are always as fresh as the backends the moment the window opened
/// (`37 §1`). This is the shell-side half of the §6.1 reclassification — search
/// orchestration is a shell facility, and providers only answer about their own
/// object space.
@MainActor
final class WPSearchService {
    /// One generous per-search cap, deliberately the same magnitude as the IMAP
    /// mailbox window (`20 §7`). Reaching it is reported, never silent.
    static let resultCap = 2_000

    private let registry: any WPSearchProviderLookup
    private let abstractObjects: WPAbstractObjectService
    private let activity: any WPSearchActivitySink
    /// The still-open token carrying a finished search's status line ("showing
    /// the first N matches", "IMAP could not be searched"). The progress token
    /// itself must end when the search does, but the *outcome* has to stay
    /// readable, so it is reported through a second token that is only ended when
    /// the same container is searched again (`37 §4.2` — reported, never silent).
    private var statusTokens: [ObjectURI: ProviderActivityToken] = [:]
    /// How many provider slices may be in flight at once. Slices are few in
    /// practice (enabled sources × their classes), but a query with many sources
    /// should not open an unbounded number of network connections together.
    static let maxConcurrentSlices = 4

    init(
        registry: any WPSearchProviderLookup,
        abstractObjects: WPAbstractObjectService,
        activity: any WPSearchActivitySink
    ) {
        self.registry = registry
        self.abstractObjects = abstractObjects
        self.activity = activity
    }

    // MARK: - Stored query

    /// The query read from the **record**, not from a held `WPSavedSearch`
    /// instance: an open Properties notebook may have just edited it, and an
    /// open window holds its container in a `let` and never re-resolves it
    /// (ADR-0077, the same reason `WPTagService.groupsByType` reads the record).
    func currentPayload(recordID: String) async throws -> WPSavedSearchPayload {
        let state = try await abstractObjects.state(for: recordID)
        return (try? WPSavedSearchPayload.decode(state.providerPayload)) ?? WPSavedSearchPayload()
    }

    /// Read-modify-write on the record. Every write re-reads first, because a
    /// `WPAbstract` instance is an immutable snapshot and `replacePayload`
    /// re-awakens the object — writing a held instance back would silently
    /// revert a concurrent edit (the plan-30 lesson).
    func updatePayload(
        recordID: String, _ mutate: (inout WPSavedSearchPayload) -> Void
    ) async throws {
        var payload = try await currentPayload(recordID: recordID)
        mutate(&payload)
        _ = try await abstractObjects.replacePayload(
            recordID: recordID, with: payload.encoded())
    }

    func groupsByType(recordID: String) async throws -> Bool {
        try await currentPayload(recordID: recordID).groupByType
    }

    func setGroupsByType(_ enabled: Bool, recordID: String) async throws {
        try await updatePayload(recordID: recordID) { payload in
            payload.groupByType = enabled
        }
    }

    // MARK: - Dispatch

    /// Runs `search` live and returns its results, flat and de-duplicated.
    ///
    /// Sequential over sources on purpose: it keeps the activity messages
    /// honest ("Searching IMAP…" really is what is happening) and makes the cap
    /// deterministic rather than a race between providers. Providers parallelize
    /// internally where it pays.
    /// - `memberClassName`: restricts the dispatch to one result class, for a
    ///   group window (`37 §16.7`).
    /// - `reportingTo`: the container whose activity bar shows the progress.
    ///   Defaults to the Search Folder itself; a group window passes its **own**
    ///   URI, or the progress appears in the parent window rather than the one the
    ///   owner just opened.
    func results(
        for search: WPSavedSearch,
        memberClassName: String? = nil,
        reportingTo containerURI: ObjectURI? = nil
    ) async -> WPSearchResults {
        let query: ObjectSearchQuery
        do {
            query = try await currentPayload(recordID: search.recordID).query
        } catch {
            return .empty
        }
        return await results(
            for: query, reportingTo: containerURI ?? search.uri,
            memberClassName: memberClassName)
    }

    func results(
        for query: ObjectSearchQuery, reportingTo containerURI: ObjectURI,
        memberClassName: String? = nil
    ) async -> WPSearchResults {
        // Any previous outcome is stale the moment a new search starts.
        clearStatus(for: containerURI)

        // A universal-only query names no class, so the planner needs the
        // provider's own class list to synthesize its slices (`48 §7.1`). Resolved
        // here, on the actor, before any task group exists.
        let typeIDs = await searchableTypeIDsBySource(for: query)
        let slices = WPSearchPlanning.slices(
            for: query, memberClassName: memberClassName,
            searchableTypeIDs: { typeIDs[$0] ?? [] })
        // A virgin or half-edited search does no work and shows no progress.
        guard !slices.isEmpty else { return .empty }
        // Derived once: the bounds are a hint every slice shares, and `withinLast`
        // must resolve against **one** "now" so two slices cannot disagree.
        let universalBounds = WPUniversalCriteria.bounds(query.universalCriteria)

        let umbrella = activity.begin(
            for: containerURI,
            message: slices.count > 1
                ? "Searching \(slices.count) sources…" : "Searching…")
        defer { activity.end(umbrella) }

        // Resolve every provider up front, on the actor: a task-group body is
        // nonisolated and may touch neither the registry nor the activity sink.
        var prepared: [PreparedSlice] = []
        for (index, slice) in slices.enumerated() {
            guard let provider = registry.provider(id: slice.providerID) else { continue }
            prepared.append(
                PreparedSlice(
                    index: index, provider: provider,
                    displayName: provider.providerDisplayName, slice: slice))
        }

        // Slices run **concurrently** (`37 §16.8`): a Notion API walk should not
        // wait behind an IMAP mailbox walk. Bounded in batches, because a query
        // with many enabled sources should not open an unbounded number of
        // connections at once — and because batching keeps every token begin/end
        // on the actor, where the sink requires them.
        var perSlice = [[WPObject]](repeating: [], count: slices.count)
        var failed: [String] = []
        var batchStart = 0
        while batchStart < prepared.count {
            let batch = Array(
                prepared[batchStart..<min(batchStart + Self.maxConcurrentSlices, prepared.count)])
            batchStart += batch.count

            // Each slice gets its own token, so a provider's own progress lines
            // ("Searching Cendio: INBOX…") stay coherent instead of several
            // providers overwriting one shared message.
            var tokens: [Int: ProviderActivityToken] = [:]
            var queries: [Int: SearchProviderQuery] = [:]
            for item in batch {
                let token = activity.begin(
                    for: containerURI, message: "Searching \(item.displayName)…")
                tokens[item.index] = token
                // The whole cap is offered to every slice rather than a share of
                // it: which slice contributes what is unknowable up front, and
                // splitting it would starve a productive source to reserve room
                // for one that returns nothing. The union below is truncated, so
                // the cap still holds — per slice it is a *fetch* bound (`§4.2`).
                queries[item.index] = SearchProviderQuery(
                    source: item.slice.source, groups: item.slice.groups,
                    activityToken: token, resultLimit: Self.resultCap,
                    universalDateBounds: universalBounds)
            }

            let outcomes = await withTaskGroup(of: SliceOutcome.self) { group in
                for item in batch {
                    guard let query = queries[item.index] else { continue }
                    let provider = item.provider
                    let index = item.index
                    let name = item.displayName
                    group.addTask {
                        do {
                            return SliceOutcome(
                                index: index,
                                objects: try await provider.objects(matching: query),
                                failure: nil)
                        } catch {
                            return SliceOutcome(index: index, objects: [], failure: name)
                        }
                    }
                }
                var collected: [SliceOutcome] = []
                for await outcome in group { collected.append(outcome) }
                return collected
            }

            for token in tokens.values { activity.end(token) }
            for outcome in outcomes {
                perSlice[outcome.index] = outcome.objects
                guard let failure = outcome.failure else { continue }
                // Isolated, and *visible* — V1 swallowed this with `try?`.
                if !failed.contains(failure) { failed.append(failure) }
                activity.update(umbrella, message: "\(failure) search failed")
            }
        }

        // The universal criteria are enforced **exactly, shell-side, on the
        // union** (`48 §7.2`) — zero provider code, and sound for every adopter
        // including the all-client-side ones. A provider's `universalDateBounds`
        // is a prefilter only; this is the behaviour. Applied before the cap, so
        // truncation counts matches rather than candidates.
        if WPUniversalCriteria.isEffective(query.universalCriteria) {
            for index in perSlice.indices {
                perSlice[index] = perSlice[index].filter {
                    WPUniversalCriteria.matches($0, criteria: query.universalCriteria)
                }
            }
        }

        // Union in **slice order**, never completion order (`WPSearchPlanning.union`).
        let (objects, truncated) = WPSearchPlanning.union(
            perSlice, cap: Self.resultCap, key: { $0.uri.rawValue })

        let results = WPSearchResults(
            objects: objects, truncated: truncated, failedProviders: failed)
        if let status = Self.statusMessage(for: results) {
            statusTokens[containerURI] = activity.begin(
                for: containerURI, message: status)
        }
        return results
    }

    /// Each enabled source's searchable class ids, keyed by provider — the input
    /// the planner needs to synthesize slices for a universal-only query
    /// (`48 §7.1`). Asked for only when there is such a query to plan, so an
    /// ordinary group-driven search pays nothing.
    private func searchableTypeIDsBySource(
        for query: ObjectSearchQuery
    ) async -> [String: [String]] {
        guard WPUniversalCriteria.isEffective(query.universalCriteria) else { return [:] }
        var result: [String: [String]] = [:]
        for source in query.sources where result[source.providerID] == nil {
            guard let provider = registry.provider(id: source.providerID) else { continue }
            result[source.providerID] = await provider.searchableClasses().map(\.typeID)
        }
        return result
    }

    private func clearStatus(for containerURI: ObjectURI) {
        guard let previous = statusTokens.removeValue(forKey: containerURI) else { return }
        activity.end(previous)
    }

    /// The status line a finished search leaves behind, or nil when it has
    /// nothing to say. Truncation and failure are both reported here so no
    /// caller can forget one (`37 §4.2`, `§6`).
    static func statusMessage(for results: WPSearchResults) -> String? {
        var parts: [String] = []
        if results.truncated {
            parts.append("Showing first \(resultCap) matches — narrow the search.")
        }
        if !results.failedProviders.isEmpty {
            let names = results.failedProviders.joined(separator: ", ")
            parts.append("\(names) could not be searched.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: - Discovery, for the Sources and Criteria pages

    /// One searchable provider as the notebook pages see it.
    struct ProviderDescriptor {
        let providerID: String
        let displayName: String
        let classes: [SearchClassDescriptor]
        let scopes: [SearchScope]
    }

    /// Every provider that has adopted generic search, ordered with the ones the
    /// query already names first (in its own order), then alphabetically — so
    /// enabling a source does not make the list jump around.
    func searchableProviders(query: ObjectSearchQuery) async -> [ProviderDescriptor] {
        var descriptors: [ProviderDescriptor] = []
        for provider in registry.allProviders where provider.providerID != shellProviderID {
            let classes = await provider.searchableClasses()
            guard !classes.isEmpty else { continue }
            descriptors.append(
                ProviderDescriptor(
                    providerID: provider.providerID,
                    displayName: provider.providerDisplayName,
                    classes: classes,
                    scopes: await provider.searchScopes()))
        }
        let order = Dictionary(
            query.sources.enumerated().map { ($0.element.providerID, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        return descriptors.sorted { lhs, rhs in
            switch (order[lhs.providerID], order[rhs.providerID]) {
            case (.some(let left), .some(let right)): return left < right
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil):
                return lhs.displayName.localizedStandardCompare(rhs.displayName)
                    == .orderedAscending
            }
        }
    }

    /// Which scope a stored include/exclude root belongs to, when its provider
    /// can say (`37 §16.6`). Synchronous and I/O-free by contract, so the Sources
    /// page may call it for every root on every rebuild.
    func scopeID(forRoot rawURI: String, providerID: String) -> String? {
        guard let scoping = registry.provider(id: providerID) as? any WPSearchRootScoping
        else { return nil }
        return scoping.searchScopeID(forRoot: rawURI)
    }

    /// The field vocabulary a criteria group may choose from: the class's own
    /// fields, plus the per-scope fields of every scope the source selects, for
    /// a provider that conforms to `WPScopedSearchFields` (`37 §5.2`, `§7.2`).
    ///
    /// Scope-contributed fields carry their scope's name so the owner can see
    /// which database a schema property came from; a duplicate id (the same
    /// property in two databases) collapses to one entry, and its label loses
    /// the qualifier because it is not specific to either.
    func fields(
        providerID: String, typeID: String, source: SearchSource
    ) async -> [SearchFieldDescriptor] {
        guard let provider = registry.provider(id: providerID) else { return [] }
        let classes = await provider.searchableClasses()
        var result = classes.first { $0.typeID == typeID }?.fields ?? []
        var seen = Set(result.map(\.id))

        guard let scoped = provider as? any WPScopedSearchFields else { return result }
        let allScopes = await provider.searchScopes()
        let selected = source.scopeIDs.map { ids in
            allScopes.filter { ids.contains($0.id) }
        } ?? allScopes
        var qualified: [String: SearchFieldDescriptor] = [:]
        for scope in selected {
            for field in await scoped.searchableFields(scopeID: scope.id, typeID: typeID)
            where !seen.contains(field.id) {
                if qualified[field.id] == nil {
                    qualified[field.id] = SearchFieldDescriptor(
                        id: field.id,
                        displayName: selected.count > 1
                            ? "\(field.displayName) — \(scope.displayName)" : field.displayName,
                        valueKind: field.valueKind)
                } else {
                    // The same property id exists in more than one selected
                    // scope, so naming either scope would be misleading — drop
                    // the qualifier rather than pick one.
                    qualified[field.id] = SearchFieldDescriptor(
                        id: field.id, displayName: field.displayName,
                        valueKind: field.valueKind)
                }
            }
        }
        for field in qualified.values.sorted(by: {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }) where seen.insert(field.id).inserted {
            result.append(field)
        }
        return result
    }
}
