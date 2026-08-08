import Foundation

public enum WPSKitInfo {
    /// Bumped 8 → 9 for `FolderEA.sortKey: String` → `String?` (plan 53 §11):
    /// nil now means "never chosen, the class's declared sort applies", the
    /// `viewMode` precedent. Every provider names `FolderEA` through
    /// `WPAbstract`'s `containerPresentation:` parameter, and changing a stored
    /// property's **type** on such a struct is the same category of layout change
    /// ADR-0144 bumped 7 → 8 for — a stale bundle would read the struct wrong
    /// rather than fail to find a symbol.
    ///
    /// Bumped 7 → 8 for `ProviderCalendarEvent.calendarID` (plan 49 §5.1): a
    /// Calendar View colours a block by the calendar it sits on, and no existing
    /// field can key that. Adding a stored property to a public struct in a
    /// framework loaded by separately-compiled `.wpsprovider` bundles is a
    /// **layout** change, so unlike 40's purely additive protocol growth this one
    /// is not merely a witness-table matter. The version gate exists to
    /// refuse exactly that (ADR-0062's lockstep rule).
    ///
    /// The two new `ObjectProvider` hooks that came with it are both defaulted,
    /// so they contribute no lockstep pressure of their own.
    public static let apiVersion = 9

    public static let providerIDKey = "WPSProviderID"
    public static let displayNameKey = "WPSProviderDisplayName"
    public static let uriSchemesKey = "WPSProviderURISchemes"
    public static let apiVersionKey = "WPSProviderAPIVersion"
}

public enum WPSLogLevel: Sendable {
    case debug
    case info
    case error
}

public struct ProviderActivityToken: Hashable, Sendable {
    public let id: UUID
    public let containerURI: ObjectURI

    public init(id: UUID = UUID(), containerURI: ObjectURI) {
        self.id = id
        self.containerURI = containerURI
    }
}

public struct ProviderOperationToken: Hashable, Sendable {
    public let id: UUID

    public init(id: UUID = UUID()) { self.id = id }
}

public struct ProviderOperationUpdate: Hashable, Sendable {
    public let title: String
    public let message: String
    public let completedBytes: Int64?
    public let totalBytes: Int64?
    public let isCancellable: Bool

    public init(
        title: String,
        message: String,
        completedBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        isCancellable: Bool = false
    ) {
        self.title = title
        self.message = message
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.isCancellable = isCancellable
    }
}

/// The shell-owned services available to provider bundles.
public protocol ProviderHost: Sendable {
    func log(_ level: WPSLogLevel, _ message: String)
    func containerContentsChanged(_ uri: ObjectURI)

    @discardableResult
    func beginContainerActivity(
        for uri: ObjectURI, message: String
    ) -> ProviderActivityToken
    func updateContainerActivity(_ token: ProviderActivityToken, message: String)
    func endContainerActivity(_ token: ProviderActivityToken)

    @discardableResult
    func beginOperation(
        title: String, message: String, cancellable: Bool
    ) -> ProviderOperationToken
    func updateOperation(
        _ token: ProviderOperationToken,
        message: String,
        completedBytes: Int64?,
        totalBytes: Int64?)
    func isOperationCancelled(_ token: ProviderOperationToken) -> Bool
    func endOperation(_ token: ProviderOperationToken)

    func directoryAvailable() async -> Bool
    func directoryEntries(matching query: String, limit: Int) async -> [DirectoryEntry]
    func directoryEntry(for lookup: DirectoryLookup) async -> DirectoryEntry?
    func directoryMatches(
        for candidate: DirectoryCandidate, limit: Int
    ) async -> [DirectoryDuplicateMatch]
    func addDirectoryEntry(
        _ candidate: DirectoryCandidate, resolution: DirectoryAddResolution
    ) async throws -> DirectoryEntry

    /// Opens a WPS object exactly as a double-click in a container window
    /// would: the shell awakens it, applies its class's open behavior, and
    /// brings the resulting window forward.
    ///
    /// Deliberately general rather than a People-specific "reveal person": any
    /// provider UI holding an `ObjectURI` for something outside its own world —
    /// a directory entry, a tag, a search result — needs the same door, and the
    /// shell is the only layer allowed to open it. A URI the shell cannot
    /// resolve is a no-op, not an error: provider windows are not the right
    /// place to report shell routing failures.
    func openObject(_ uri: ObjectURI) async

    /// Returns the existing handle for an identity or mints one atomically.
    func handle(for identity: WPIdentity) async -> WPHandle

    /// Reads common + opaque state for one of this provider's abstract records.
    /// Providers still cannot access the registry itself.
    func abstractState(for recordID: String) async throws -> WPAbstractStateEnvelope

    /// Replaces only class-owned opaque state. The runtime preserves common
    /// title/style/presentation, refreshes the immutable snapshot, and notifies.
    func replaceAbstractPayload(for recordID: String, with payload: Data) async throws
}

/// One of a provider's own abstract records, as
/// `AbstractRecordEnumeratingHost` reports it.
public struct WPAbstractRecordSummary: Sendable, Hashable {
    public let recordID: String
    public let className: String
    public let title: String
    public let providerPayload: Data
    /// The record's universal dates (`48 §4.2`), defaulted so every existing
    /// construction — including the test stand-ins — compiles unchanged. An
    /// adopter that builds an object per summary passes them to its init.
    public let createdAt: Date?
    public let updatedAt: Date?

    public init(
        recordID: String, className: String, title: String, providerPayload: Data,
        createdAt: Date? = nil, updatedAt: Date? = nil
    ) {
        self.recordID = recordID
        self.className = className
        self.title = title
        self.providerPayload = providerPayload
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Optional additive host seam letting a provider enumerate **its own**
/// configured abstract objects (`37 §8.1`).
///
/// `ProviderHost.abstractState(for:)` reads one record by ID, which is enough
/// for enumeration and resolution — the provider is always handed the ID. It is
/// *not* enough to answer "which accounts/databases exist?", because those are
/// located abstracts the shell placed wherever the owner dropped them, and V2
/// deliberately dropped the per-provider SQLite stores that answered this in V1
/// (ADR-0050). Search Folders need exactly that set to offer scopes, and so will
/// every later adopter with account-like roots (Slurm clusters, RT accounts,
/// Notion databases, Slack archives).
///
/// The host returns only records of classes **this provider registered**, so the
/// rule that providers cannot see the registry or each other's objects holds.
/// Kept as a separate protocol, adopted via `as?`, so the `ProviderHost` witness
/// table every bundle links against is unchanged and no lockstep version bump is
/// needed (the `FilesystemHandleRebindingHost` precedent).
public protocol AbstractRecordEnumeratingHost: Sendable {
    func abstractRecords(ofClass className: String) async throws -> [WPAbstractRecordSummary]
}

/// Optional additive host seam for a filesystem-class provider that renames a
/// native object itself (for example, a composed contact name). Keeping this
/// separate preserves the API-v3 ProviderHost witness table.
public protocol FilesystemHandleRebindingHost: Sendable {
    func rebindFilesystemHandle(
        _ handle: WPHandle, from oldURI: ObjectURI, to identity: WPIdentity
    ) async throws
}

public extension ProviderHost {
    func beginOperation(
        title: String, message: String, cancellable: Bool
    ) -> ProviderOperationToken {
        ProviderOperationToken()
    }

    func updateOperation(
        _ token: ProviderOperationToken,
        message: String,
        completedBytes: Int64?,
        totalBytes: Int64?
    ) {}

    func isOperationCancelled(_ token: ProviderOperationToken) -> Bool { false }
    func endOperation(_ token: ProviderOperationToken) {}
}

public protocol ProviderPlugin: NSObject {
    static var apiVersion: Int { get }
    func makeProvider(host: any ProviderHost) -> any ObjectProvider
}
