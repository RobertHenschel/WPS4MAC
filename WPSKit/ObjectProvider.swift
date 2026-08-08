import AppKit
import Foundation

public enum OpenBehavior: Sendable {
    case container
    case external
    case notebook
}

public enum ProviderError: Error, Sendable {
    /// The provider reached its system of record and established that the
    /// object definitively no longer exists. Authentication, offline,
    /// connection, and timeout failures must use another error so the shell
    /// can preserve an unverified last-known snapshot.
    case unresolvable(ObjectURI)
    case notAContainer(ObjectURI)
    case enumerationFailed(ObjectURI, underlying: String)
    case unsupportedOperation(String)
    case operationFailed(String)
}

/// Template-aware creation request routed to the provider that owns `className`.
/// The contained objects are immutable `WPObject` snapshots; the explicit
/// conformance only bridges Swift's composed existential sendability spelling.
public struct WPObjectCreationRequest: @unchecked Sendable {
    public let className: String
    public let template: WPObject
    public let destination: WPObject & WPContainer
    public let proposedName: String?

    public init(
        className: String,
        template: WPObject,
        destination: WPObject & WPContainer,
        proposedName: String? = nil
    ) {
        self.className = className
        self.template = template
        self.destination = destination
        self.proposedName = proposedName
    }
}

public struct WPAbstractDraft: Hashable, Sendable {
    public let title: String
    public let providerPayload: Data

    public init(title: String, providerPayload: Data) {
        self.title = title
        self.providerPayload = providerPayload
    }
}

public enum WPObjectCreationResult: Sendable {
    case native(WPObject)
    case abstract(WPAbstractDraft)
    /// The provider fully handled the creation gesture itself and there is **no
    /// object for the runtime to place, select, or inline-rename**. Any object
    /// that eventually results appears later through the normal
    /// enumeration/observation path, not this call. IMAP's "New Mail" template
    /// uses this: dropping it onto an account or one of its mailboxes opens a
    /// compose window, and a message only materializes on Send / Save Draft
    /// (`20-imap-provider.md §26`, ADR-0062). Introduced at apiVersion 5.
    case handled
}

extension ProviderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unresolvable(let uri):
            return "The object \(uri) could not be resolved."
        case .notAContainer(let uri):
            return "The object \(uri) is not a container."
        case .enumerationFailed(let uri, let underlying):
            return "Could not list the contents of \(uri): \(underlying)"
        case .unsupportedOperation(let name):
            return "The provider does not support \(name)."
        case .operationFailed(let message):
            return message
        }
    }
}

/// The complete WPSKit v1 provider surface. Only class registration, awakening,
/// filesystem enumeration/open, and observation are exercised by the smallest
/// version; every other hook has a safe default.
public protocol ObjectProvider: Sendable {
    var providerID: String { get }
    var uriSchemes: [String] { get }
    var providerDisplayName: String { get }

    func providerClasses() -> [WPClassDescriptor]
    func awaken(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject
    func resolve(_ uri: ObjectURI) async throws -> WPObject
    func children(of container: WPObject & WPContainer) async throws -> [WPObject]
    func open(_ object: WPObject) async throws -> OpenBehavior

    func rootObjects() async -> [WPObject]
    func providerIcon(size: CGFloat) async -> NSImage?
    func notebookPages(for object: WPObject) async -> [ProviderNotebookPage]
    func detailsColumns(
        for container: WPObject & WPContainer
    ) async -> [DetailsColumnDescriptor]
    func containerPanes(
        for container: WPObject & WPContainer
    ) async -> [ProviderContainerPane]
    func hoverAnnotation(for object: WPObject) async -> String?

    /// The named group this object belongs to, if its class has one
    /// (`38-thread-scope-in-mail-view.md §4`) — IMAP answers **Thread**.
    ///
    /// **I/O-free by contract**, like `searchScopeID(forRoot:)` (`37 §16.6`):
    /// the shell calls it on every settled selection change, so it must be a
    /// pure statement about the class, never a lookup.
    func relation(for object: WPObject) -> ObjectRelation?

    /// Members of `object`'s relation that the container's own listing does not
    /// already hold — for IMAP, the same thread's messages in *other*
    /// mailboxes, so a reply you sent appears beside the one you received.
    ///
    /// Yields in **batches** so a first, fast answer reaches the window before
    /// a slow exhaustive one completes; the shell folds each batch in as it
    /// arrives. Order the work by likely value (IMAP: this mailbox, Sent,
    /// Drafts, Archive, then the rest) rather than running it concurrently when
    /// the backend serialises anyway.
    ///
    /// The shell stops consuming as soon as the scope changes, so **honor
    /// `Task.isCancelled` between units of work**: an abandoned walk that keeps
    /// going holds whatever shared connection the provider owns and delays the
    /// next answer the owner is actually waiting for.
    ///
    /// Objects the container already lists may be included; the shell unions by
    /// URI. Failures are the provider's to report and swallow — the stream
    /// simply finishes, and the local narrowing that already happened stands.
    func relatedObjects(to object: WPObject) -> AsyncStream<[WPObject]>

    func objectCommands(for object: WPObject) async -> [ProviderObjectCommand]
    func performCommand(id: String, on object: WPObject) async throws
    func attachments(of object: WPObject) async throws -> [WPObject]

    func searchableFields() async -> [SearchFieldDescriptor]
    func searchScopes() async -> [SearchScope]
    func objects(matching query: SearchQuery) async throws -> [WPObject]
    func searchableClasses() async -> [SearchClassDescriptor]
    /// Runs one slice of a Search Folder's query (`37-search-folders.md`).
    ///
    /// **The live-search contract (`37 §1`, `§7.4`; owner decision `37 §15.9`):**
    /// results must come from this provider's **authoritative backend at call
    /// time** — the IMAP server, the Notion API, `find` over a filesystem,
    /// `squeue` on a cluster. Never answer from a local index, cache, or stale
    /// snapshot. This is ADR-0050 applied to search: a Search Folder's *query*
    /// is durable, its *results* are always as fresh as the backend the moment
    /// the window was opened, and the shell persists nothing.
    ///
    /// Honor `query.resultLimit` as a **fetch** bound (stop walking, not merely
    /// trim), report progress by *updating* `query.activityToken` only, and keep
    /// per-scope failures isolated so one dead scope cannot empty the listing.
    func objects(matching query: SearchProviderQuery) async throws -> [WPObject]

    func createObject(_ request: WPObjectCreationRequest) async throws
        -> WPObjectCreationResult

    /// Class-owned opaque-state lifecycle hooks. The runtime remains the sole
    /// writer of identity, common state, placement, and handles.
    func cloneAbstractPayload(
        _ payload: Data, forClass className: String
    ) async throws -> Data
    func preflightDestroyAbstract(
        recordID: String, className: String, payload: Data
    ) async throws
    func cleanupDestroyedAbstract(
        recordID: String, className: String, payload: Data
    ) async throws

    func dropProposal(
        for source: WPObject, into container: WPObject & WPContainer
    ) async -> DropOperation
    func performDrop(
        of source: WPObject, into container: WPObject & WPContainer
    ) async throws -> WPObject?
    func dropProposal(
        forExternal content: ExternalDropContent,
        into container: WPObject & WPContainer
    ) async -> DropOperation
    func performDrop(
        ofExternal content: ExternalDropContent,
        into container: WPObject & WPContainer
    ) async throws -> WPObject?
    func dropProposal(
        forExternal content: ExternalDropContent, onto item: WPObject
    ) async -> DropOperation
    func performDrop(
        ofExternal content: ExternalDropContent, onto item: WPObject
    ) async throws

    func rename(_ object: WPObject, to newName: String) async throws -> WPObject
    func delete(_ object: WPObject) async throws
    func readContent(of object: WPObject) async throws -> String
    func writeContent(_ markdown: String, to object: WPObject) async throws
    /// Returns one complete, provider-authoritative plain-text snapshot. Unlike
    /// `readContent`, this is not an editable persistence format.
    func textContent(of object: WPObject) async throws -> String

    /// Whether this provider can answer calendar-availability queries at all —
    /// the `providesDirectory` pattern (`43 §6`, plan 40 precedent). Defaulted
    /// `false`, so adding this pair changed no other provider and **`apiVersion`
    /// stayed 7**.
    var providesCalendarAvailability: Bool { get }
    /// Every event on `accountRecordID`'s *considered* calendars overlapping
    /// `interval`, fetched fresh and targeted — never answered from the account's
    /// browsing window (`daysPast`/`daysFuture`) and never from a cache.
    ///
    /// A record that is not one of this provider's account records returns `[]`.
    /// An account that is configured but signed out, or unreachable, **throws an
    /// actionable error**: the shell renders it as that account's attributable
    /// failure row, so the message must name the fix ("Sign in again in
    /// Properties") rather than a bare transport code.
    func calendarEvents(
        accountRecordID: String, overlapping interval: DateInterval
    ) async throws -> [ProviderCalendarEvent]
    /// Every calendar on `accountRecordID`, for the Calendar View picker
    /// (`49 §5`). Name and id only — the colour is the shell's business.
    ///
    /// A record that is not one of this provider's account records returns `[]`;
    /// a configured-but-signed-out or unreachable account **throws the same
    /// actionable error** `calendarEvents` throws, because the picker renders it
    /// as that account's own dimmed row and must be able to name the fix.
    func calendars(accountRecordID: String) async throws -> [ProviderCalendarListing]
    /// `calendarEvents`, narrowed to specific calendars (`49 §5`).
    ///
    /// `nil` means "the provider's own considered set" and is exactly the
    /// unnarrowed hook. A non-nil list is an **inclusion** list, and the
    /// provider's *scheduling* exclusions are deliberately **not** consulted on
    /// this path: a Calendar View's selection is its own, and a calendar the
    /// owner excluded from scheduling is a perfectly reasonable thing to look at
    /// (`49 §6`).
    func calendarEvents(
        accountRecordID: String, calendarIDs: [String]?, overlapping interval: DateInterval
    ) async throws -> [ProviderCalendarEvent]

    var providesDirectory: Bool { get }
    func directoryEntries(matching query: String, limit: Int) async -> [DirectoryEntry]
    func directoryEntry(for lookup: DirectoryLookup) async -> DirectoryEntry?
    func directoryMatches(
        for candidate: DirectoryCandidate, limit: Int
    ) async -> [DirectoryDuplicateMatch]
    func addDirectoryEntry(
        _ candidate: DirectoryCandidate, resolution: DirectoryAddResolution
    ) async throws -> DirectoryEntry

    func tagMappingContext(
        for scope: WPObject & WPContainer
    ) async throws -> ProviderTagMappingContext?
    func objects(matchingTag query: ProviderTagQuery) async throws -> [WPObject]
    func tagValues(
        for object: WPObject, sources: [ProviderTagSource]
    ) async throws -> [ProviderTagValue]

    func beginObserving(_ container: WPObject & WPContainer) async
    func endObserving(_ container: WPObject & WPContainer) async
    func shutdown() async
}

public extension ObjectProvider {
    var providerDisplayName: String { providerID }

    func resolve(_ uri: ObjectURI) async throws -> WPObject {
        if let fileURL = uri.fileURL {
            return try await awaken(
                .fileSystem(bookmark: nil, path: fileURL.path), handle: nil)
        }
        return try await awaken(.transient(uri: uri), handle: nil)
    }

    func rootObjects() async -> [WPObject] { [] }
    func providerIcon(size: CGFloat) async -> NSImage? { nil }
    func notebookPages(for object: WPObject) async -> [ProviderNotebookPage] { [] }
    func detailsColumns(
        for container: WPObject & WPContainer
    ) async -> [DetailsColumnDescriptor] { [] }
    func containerPanes(
        for container: WPObject & WPContainer
    ) async -> [ProviderContainerPane] { [] }
    func hoverAnnotation(for object: WPObject) async -> String? { nil }
    func relation(for object: WPObject) -> ObjectRelation? { nil }
    func relatedObjects(to object: WPObject) -> AsyncStream<[WPObject]> {
        AsyncStream { $0.finish() }
    }
    func objectCommands(for object: WPObject) async -> [ProviderObjectCommand] { [] }
    func performCommand(id: String, on object: WPObject) async throws {
        throw ProviderError.unsupportedOperation("command")
    }
    func attachments(of object: WPObject) async throws -> [WPObject] { [] }

    func searchableFields() async -> [SearchFieldDescriptor] { [] }
    func searchScopes() async -> [SearchScope] { [] }
    func objects(matching query: SearchQuery) async throws -> [WPObject] { [] }
    func searchableClasses() async -> [SearchClassDescriptor] { [] }
    func objects(matching query: SearchProviderQuery) async throws -> [WPObject] { [] }

    func createObject(_ request: WPObjectCreationRequest) async throws
        -> WPObjectCreationResult
    {
        throw ProviderError.unsupportedOperation("create instance")
    }

    func cloneAbstractPayload(
        _ payload: Data, forClass className: String
    ) async throws -> Data { payload }
    func preflightDestroyAbstract(
        recordID: String, className: String, payload: Data
    ) async throws {}
    func cleanupDestroyedAbstract(
        recordID: String, className: String, payload: Data
    ) async throws {}

    func dropProposal(
        for source: WPObject, into container: WPObject & WPContainer
    ) async -> DropOperation { .notAllowed }
    func performDrop(
        of source: WPObject, into container: WPObject & WPContainer
    ) async throws -> WPObject? {
        throw ProviderError.unsupportedOperation("drop")
    }
    func dropProposal(
        forExternal content: ExternalDropContent,
        into container: WPObject & WPContainer
    ) async -> DropOperation { .notAllowed }
    func performDrop(
        ofExternal content: ExternalDropContent,
        into container: WPObject & WPContainer
    ) async throws -> WPObject? {
        throw ProviderError.unsupportedOperation("external drop")
    }
    func dropProposal(
        forExternal content: ExternalDropContent, onto item: WPObject
    ) async -> DropOperation { .notAllowed }
    func performDrop(
        ofExternal content: ExternalDropContent, onto item: WPObject
    ) async throws {
        throw ProviderError.unsupportedOperation("external drop")
    }

    func rename(_ object: WPObject, to newName: String) async throws -> WPObject {
        throw ProviderError.unsupportedOperation("rename")
    }
    func delete(_ object: WPObject) async throws {
        throw ProviderError.unsupportedOperation("delete")
    }
    func readContent(of object: WPObject) async throws -> String {
        throw ProviderError.unsupportedOperation("content editing")
    }
    func writeContent(_ markdown: String, to object: WPObject) async throws {
        throw ProviderError.unsupportedOperation("content editing")
    }
    func textContent(of object: WPObject) async throws -> String {
        throw ProviderError.unsupportedOperation("return content as text")
    }

    var providesCalendarAvailability: Bool { false }
    func calendarEvents(
        accountRecordID: String, overlapping interval: DateInterval
    ) async throws -> [ProviderCalendarEvent] { [] }
    func calendars(accountRecordID: String) async throws -> [ProviderCalendarListing] { [] }
    /// Forwards to the unnarrowed hook, so a provider that never adopts the
    /// narrowed form still answers correctly for `nil` and answers its own
    /// considered set for a narrowed request. Deliberately **not** a shell-side
    /// post-filter on `calendarID`: a provider that has not adopted the field
    /// leaves it empty, and filtering on it here would silently turn "did not
    /// adopt" into "returned nothing".
    func calendarEvents(
        accountRecordID: String, calendarIDs: [String]?, overlapping interval: DateInterval
    ) async throws -> [ProviderCalendarEvent] {
        try await calendarEvents(accountRecordID: accountRecordID, overlapping: interval)
    }

    var providesDirectory: Bool { false }
    func directoryEntries(matching query: String, limit: Int) async -> [DirectoryEntry] { [] }
    func directoryEntry(for lookup: DirectoryLookup) async -> DirectoryEntry? { nil }
    func directoryMatches(
        for candidate: DirectoryCandidate, limit: Int
    ) async -> [DirectoryDuplicateMatch] { [] }
    func addDirectoryEntry(
        _ candidate: DirectoryCandidate, resolution: DirectoryAddResolution
    ) async throws -> DirectoryEntry {
        throw ProviderError.unsupportedOperation("directory")
    }

    func tagMappingContext(
        for scope: WPObject & WPContainer
    ) async throws -> ProviderTagMappingContext? { nil }
    func objects(matchingTag query: ProviderTagQuery) async throws -> [WPObject] { [] }
    func tagValues(
        for object: WPObject, sources: [ProviderTagSource]
    ) async throws -> [ProviderTagValue] { [] }

    func beginObserving(_ container: WPObject & WPContainer) async {}
    func endObserving(_ container: WPObject & WPContainer) async {}
    func shutdown() async {}
}
