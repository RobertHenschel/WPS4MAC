import AppKit
import Foundation
import WPSKit

/// The closures `AppProviderHost` bridges its directory methods to. A struct of
/// `@Sendable` closures rather than a protocol, matching how every other host
/// dependency is injected — and so the `@MainActor` service on the other side
/// needs no isolation gymnastics to be a witness.
struct ProviderDirectoryRouting: Sendable {
    var available: @Sendable () async -> Bool
    var entries: @Sendable (String, Int) async -> [DirectoryEntry]
    var entry: @Sendable (DirectoryLookup) async -> DirectoryEntry?
    var matches: @Sendable (DirectoryCandidate, Int) async -> [DirectoryDuplicateMatch]
    var add: @Sendable (DirectoryCandidate, DirectoryAddResolution) async throws -> DirectoryEntry
}

/// The shell's people directory: one place where directory publishers, host
/// routing, and every view that colors an address meet (`40 §5`).
///
/// It keeps a **complete mirror** of all publishers' entries rather than
/// querying per address. That is the design decision the Details list forces: a
/// mail listing paints hundreds of address cells per scroll, and an `await` per
/// cell would mean either a per-view cache, a stale-result guard, and a
/// re-layout pass — or dropped frames. A people directory is inherently small
/// (V1 already prefetched 2,000 entries for one token field), so mirroring it
/// makes every resolution a synchronous dictionary hit and every one of those
/// problems disappear.
@MainActor
final class PeopleDirectoryService {
    private let providers: @MainActor () -> [any ObjectProvider]
    /// The directory boundary (`40 §2`): the folder whose person files are
    /// "known", and the drop target that means "add this address to People".
    let directoryHomeURL: URL
    let directoryHomeURI: ObjectURI

    private var entriesByEmail: [String: DirectoryEntry] = [:]
    private var entriesByIdentity: [String: DirectoryEntry] = [:]
    private(set) var allEntries: [DirectoryEntry] = []
    private(set) var hasLoaded = false
    private var refreshTask: Task<Void, Never>?

    /// Coalesces the burst a single edit produces: the provider invalidates,
    /// reports, and FSEvents fires, all within a few milliseconds.
    private let refreshDebounce = Duration.milliseconds(250)

    init(
        directoryHomeURL: URL = WPSDesktopLocation.peopleFolderURL,
        providers: @escaping @MainActor () -> [any ObjectProvider]
    ) {
        self.directoryHomeURL = directoryHomeURL.standardizedFileURL
        self.directoryHomeURI = ObjectURI(fileURL: directoryHomeURL)
        self.providers = providers
    }

    private var publishers: [any ObjectProvider] {
        providers().filter(\.providesDirectory)
    }

    var isAvailable: Bool { !publishers.isEmpty }

    // MARK: - Synchronous resolution (the whole point of the snapshot)

    /// The one rule for "known": an exact, case-insensitive address match
    /// (`40 §3`). Never an undeclared name, never a domain.
    func resolve(_ address: String) -> DirectoryEntry? {
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return entriesByEmail[normalized]
    }

    /// The whole-participant form (`42 §4`), and the one every consumer should
    /// prefer: an address resolves by address, and **only** a participant with
    /// no address at all falls through to its declared identity. That ordering
    /// is the safety property — an alias can never override, contradict, or
    /// silently win over what an address says.
    func resolve(_ participant: WPParticipant) -> DirectoryEntry? {
        if let address = participant.resolvableAddress { return resolve(address) }
        guard let identity = participant.resolvableIdentity else { return nil }
        return resolve(identity: identity)
    }

    /// A declared non-email identity — still exact, against a value the user
    /// put on the person themselves (`42 §3`).
    func resolve(identity: String) -> DirectoryEntry? {
        let normalized = DirectoryIdentity.normalized(identity)
        guard !normalized.isEmpty else { return nil }
        return entriesByIdentity[normalized]
    }

    /// The display name to show for a resolved address, or nil when unknown —
    /// exactly what `AddressPillPresentation.makePill` wants.
    func resolvedName(for address: String) -> String? {
        resolve(address)?.displayName
    }

    // MARK: - Refresh

    /// Called from the shell's single `containerContentsChanged` funnel. Every
    /// People mutation already reports through it (`40 §5.3`), so the directory
    /// needs no signalling surface of its own.
    func containerContentsChanged(_ uri: ObjectURI) {
        guard let url = uri.fileURL?.standardizedFileURL else { return }
        guard url == directoryHomeURL || url.path.hasPrefix(directoryHomeURL.path + "/")
        else { return }
        scheduleRefresh()
    }

    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.refreshDebounce)
            guard !Task.isCancelled else { return }
            await self.refresh()
        }
    }

    /// Re-pulls every publisher and swaps the snapshot. Posts only when the
    /// contents actually differ: an unchanged rescan must notify nobody, or
    /// every open mail window repaints on every unrelated folder write (the
    /// change-digest lesson from ADR-0113).
    func refresh() async {
        var collected: [DirectoryEntry] = []
        for publisher in publishers {
            collected.append(
                contentsOf: await publisher.directoryEntries(matching: "", limit: 10_000))
        }
        let changed = collected != allEntries || !hasLoaded
        allEntries = collected
        var index: [String: DirectoryEntry] = [:]
        var identities: [String: DirectoryEntry] = [:]
        for entry in collected {
            for address in entry.emailAddresses {
                let key = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !key.isEmpty, index[key] == nil else { continue }
                index[key] = entry
            }
            for identity in entry.identities {
                let key = DirectoryIdentity.normalized(identity)
                guard !key.isEmpty, identities[key] == nil else { continue }
                identities[key] = entry
            }
        }
        entriesByEmail = index
        entriesByIdentity = identities
        hasLoaded = true
        guard changed else { return }
        NotificationCenter.default.post(
            name: WPSNotifications.peopleDirectoryDidChange, object: nil)
    }

    // MARK: - Host routing

    func routing() -> ProviderDirectoryRouting {
        ProviderDirectoryRouting(
            available: { [weak self] in
                await MainActor.run { self?.isAvailable ?? false }
            },
            entries: { [weak self] query, limit in
                guard let self else { return [] }
                return await self.entries(matching: query, limit: limit)
            },
            entry: { [weak self] lookup in
                guard let self else { return nil }
                return await self.entry(for: lookup)
            },
            matches: { [weak self] candidate, limit in
                guard let self else { return [] }
                return await self.matches(for: candidate, limit: limit)
            },
            add: { [weak self] candidate, resolution in
                guard let self else {
                    throw ProviderError.unsupportedOperation("directory")
                }
                return try await self.add(candidate, resolution: resolution)
            })
    }

    func entries(matching query: String, limit: Int) async -> [DirectoryEntry] {
        var collected: [DirectoryEntry] = []
        for publisher in publishers {
            collected.append(
                contentsOf: await publisher.directoryEntries(matching: query, limit: limit))
        }
        return Array(collected.prefix(max(0, limit)))
    }

    func entry(for lookup: DirectoryLookup) async -> DirectoryEntry? {
        // The snapshot answers address lookups without a provider hop — the
        // fast path the reading pane and the details list both ride. Before the
        // first refresh lands, fall through rather than answer a false "unknown".
        if case .emailAddress(let address) = lookup, hasLoaded {
            return resolve(address)
        }
        for publisher in publishers {
            if let entry = await publisher.directoryEntry(for: lookup) { return entry }
        }
        return nil
    }

    func matches(
        for candidate: DirectoryCandidate, limit: Int
    ) async -> [DirectoryDuplicateMatch] {
        var collected: [DirectoryDuplicateMatch] = []
        for publisher in publishers {
            collected.append(
                contentsOf: await publisher.directoryMatches(for: candidate, limit: limit))
        }
        return collected
    }

    /// `mergeInto` routes to the provider owning the match; `createNew` to the
    /// first publisher (V1's rule, and unambiguous while People is the only
    /// one). Refreshes before returning so the caller's next `resolve` is
    /// already green.
    func add(
        _ candidate: DirectoryCandidate, resolution: DirectoryAddResolution
    ) async throws -> DirectoryEntry {
        var target: (any ObjectProvider)?
        switch resolution {
        case .createNew:
            target = publishers.first
        case .mergeInto(let uri):
            // Routing by URI *scheme* would be wrong here: a person is a
            // filesystem object, so its scheme resolves to the FileSystem
            // provider, which publishes no directory. Ask instead which
            // publisher recognizes the entry — the one that does owns it.
            for publisher in publishers
            where await publisher.directoryEntry(for: .objectURI(uri)) != nil {
                target = publisher
                break
            }
            target = target ?? publishers.first
        }
        guard let target else {
            throw ProviderError.unsupportedOperation("directory")
        }
        let entry = try await target.addDirectoryEntry(candidate, resolution: resolution)
        await refresh()
        return entry
    }
}
