import Foundation
import OSLog
import WPSKit

final class AppProviderHost: ProviderHost, FilesystemHandleRebindingHost,
    AbstractRecordEnumeratingHost
{
    private final class ActivityState: @unchecked Sendable {
        let lock = NSLock()
        var cancelled: Set<UUID> = []
        var cancellable: Set<UUID> = []
        var titles: [UUID: String] = [:]
    }

    private let logger: Logger
    private let onContainerChange: @Sendable (ObjectURI) -> Void
    private let onActivityChange: @Sendable (ProviderActivityToken, String?) -> Void
    private let onOperationChange: @Sendable (
        ProviderOperationToken, ProviderOperationUpdate?, (@Sendable () -> Void)?) -> Void
    private let activityState = ActivityState()
    private let handleResolver: @Sendable (WPIdentity) async -> WPHandle
    private let abstractStateReader:
        @Sendable (String) async throws -> WPAbstractStateEnvelope
    private let abstractPayloadWriter:
        @Sendable (String, Data) async throws -> Void
    private let filesystemHandleRebinder:
        @Sendable (WPHandle, ObjectURI, WPIdentity) async throws -> Void
    /// Enumerates this provider's **own** abstract records by class (`37 §8.1`).
    /// The closure the loader supplies performs the ownership check.
    private let abstractRecordEnumerator:
        @Sendable (String) async throws -> [WPAbstractRecordSummary]

    init(
        providerID: String,
        onContainerChange: @escaping @Sendable (ObjectURI) -> Void,
        onActivityChange: @escaping @Sendable (ProviderActivityToken, String?) -> Void,
        onOperationChange: @escaping @Sendable (
            ProviderOperationToken, ProviderOperationUpdate?, (@Sendable () -> Void)?) -> Void,
        handleResolver: @escaping @Sendable (WPIdentity) async -> WPHandle,
        abstractStateReader: @escaping
            @Sendable (String) async throws -> WPAbstractStateEnvelope,
        abstractPayloadWriter: @escaping @Sendable (String, Data) async throws -> Void,
        filesystemHandleRebinder: @escaping
            @Sendable (WPHandle, ObjectURI, WPIdentity) async throws -> Void,
        abstractRecordEnumerator: @escaping
            @Sendable (String) async throws -> [WPAbstractRecordSummary] = { _ in [] },
        directory: ProviderDirectoryRouting? = nil,
        objectOpener: @escaping @Sendable (ObjectURI) async -> Void = { _ in }
    ) {
        logger = Logger(subsystem: "org.wps.app", category: "provider.\(providerID)")
        self.directory = directory
        self.objectOpener = objectOpener
        self.onContainerChange = onContainerChange
        self.onActivityChange = onActivityChange
        self.onOperationChange = onOperationChange
        self.handleResolver = handleResolver
        self.abstractStateReader = abstractStateReader
        self.abstractPayloadWriter = abstractPayloadWriter
        self.filesystemHandleRebinder = filesystemHandleRebinder
        self.abstractRecordEnumerator = abstractRecordEnumerator
    }

    func log(_ level: WPSLogLevel, _ message: String) {
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
    }

    func containerContentsChanged(_ uri: ObjectURI) {
        onContainerChange(uri)
    }

    func beginContainerActivity(
        for uri: ObjectURI, message: String
    ) -> ProviderActivityToken {
        let token = ProviderActivityToken(containerURI: uri)
        onActivityChange(token, message)
        return token
    }

    func updateContainerActivity(_ token: ProviderActivityToken, message: String) {
        onActivityChange(token, message)
    }

    func endContainerActivity(_ token: ProviderActivityToken) {
        onActivityChange(token, nil)
    }

    func beginOperation(
        title: String, message: String, cancellable: Bool
    ) -> ProviderOperationToken {
        let token = ProviderOperationToken()
        if cancellable {
            activityState.lock.withLock { _ = activityState.cancellable.insert(token.id) }
        }
        activityState.lock.withLock { activityState.titles[token.id] = title }
        let cancel: (@Sendable () -> Void)?
        if cancellable {
            cancel = { @Sendable [weak self] in
                guard let self else { return }
                self.activityState.lock.withLock {
                    _ = self.activityState.cancelled.insert(token.id)
                }
            }
        } else {
            cancel = nil
        }
        onOperationChange(
            token,
            ProviderOperationUpdate(
                title: title, message: message, isCancellable: cancellable),
            cancel)
        return token
    }

    func updateOperation(
        _ token: ProviderOperationToken,
        message: String,
        completedBytes: Int64?,
        totalBytes: Int64?
    ) {
        let cancellable = activityState.lock.withLock {
            activityState.cancellable.contains(token.id)
        }
        let title = activityState.lock.withLock {
            activityState.titles[token.id] ?? "Operation"
        }
        onOperationChange(
            token,
            ProviderOperationUpdate(
                title: title,
                message: message,
                completedBytes: completedBytes,
                totalBytes: totalBytes,
                isCancellable: cancellable),
            nil)
    }

    func isOperationCancelled(_ token: ProviderOperationToken) -> Bool {
        activityState.lock.withLock { activityState.cancelled.contains(token.id) }
    }

    func endOperation(_ token: ProviderOperationToken) {
        activityState.lock.withLock {
            activityState.cancelled.remove(token.id)
            activityState.cancellable.remove(token.id)
            activityState.titles.removeValue(forKey: token.id)
        }
        onOperationChange(token, nil, nil)
    }

    /// Bridged to the shell's `PeopleDirectoryService` (`40 §5.2`). Nil leaves
    /// every method answering as it did before the service existed — which is
    /// what keeps IMAP working with no People plugin loaded.
    private let directory: ProviderDirectoryRouting?
    private let objectOpener: @Sendable (ObjectURI) async -> Void

    func directoryAvailable() async -> Bool {
        await directory?.available() ?? false
    }

    func directoryEntries(matching query: String, limit: Int) async -> [DirectoryEntry] {
        await directory?.entries(query, limit) ?? []
    }

    func directoryEntry(for lookup: DirectoryLookup) async -> DirectoryEntry? {
        await directory?.entry(lookup) ?? nil
    }

    func directoryMatches(
        for candidate: DirectoryCandidate, limit: Int
    ) async -> [DirectoryDuplicateMatch] {
        await directory?.matches(candidate, limit) ?? []
    }

    func addDirectoryEntry(
        _ candidate: DirectoryCandidate, resolution: DirectoryAddResolution
    ) async throws -> DirectoryEntry {
        guard let directory else {
            throw ProviderError.unsupportedOperation("directory")
        }
        return try await directory.add(candidate, resolution)
    }

    func openObject(_ uri: ObjectURI) async {
        await objectOpener(uri)
    }

    func handle(for identity: WPIdentity) async -> WPHandle {
        await handleResolver(identity)
    }

    func abstractState(for recordID: String) async throws -> WPAbstractStateEnvelope {
        try await abstractStateReader(recordID)
    }

    func replaceAbstractPayload(for recordID: String, with payload: Data) async throws {
        try await abstractPayloadWriter(recordID, payload)
    }

    func rebindFilesystemHandle(
        _ handle: WPHandle, from oldURI: ObjectURI, to identity: WPIdentity
    ) async throws {
        try await filesystemHandleRebinder(handle, oldURI, identity)
    }

    func abstractRecords(
        ofClass className: String
    ) async throws -> [WPAbstractRecordSummary] {
        try await abstractRecordEnumerator(className)
    }
}
