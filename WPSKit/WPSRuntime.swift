import Foundation

public typealias WPURIProviderResolver =
    @Sendable (ObjectURI) async -> (any ObjectProvider)?
public typealias WPObjectProviderResolver =
    @Sendable (WPObject) async -> (any ObjectProvider)?

/// Headless runtime facade. The app supplies provider routing; this type owns the
/// native-children plus located-abstract union seam required by WPS folders.
public final class WPSRuntime: Sendable {
    public let store: WPINIStore
    public let handleRegistry: WPHandleRegistry
    public let classManager: WPClassManager
    public let activeObjects: WPActiveObjectTable
    public let snapshotStore: WPSnapshotStore
    private let uriProviderResolver: WPURIProviderResolver
    private let objectProviderResolver: WPObjectProviderResolver

    public init(
        store: WPINIStore,
        handleRegistry: WPHandleRegistry,
        classManager: WPClassManager,
        activeObjects: WPActiveObjectTable,
        snapshotStore: WPSnapshotStore? = nil,
        uriProviderResolver: @escaping WPURIProviderResolver,
        objectProviderResolver: @escaping WPObjectProviderResolver
    ) {
        self.store = store
        self.handleRegistry = handleRegistry
        self.classManager = classManager
        self.activeObjects = activeObjects
        self.snapshotStore = snapshotStore ?? WPSnapshotStore(store: store)
        self.uriProviderResolver = uriProviderResolver
        self.objectProviderResolver = objectProviderResolver
    }

    public func resolve(_ uri: ObjectURI) async throws -> WPObject {
        let object: WPObject
        if let active = await activeObjects.object(for: uri) {
            object = active
        } else if let recordID = uri.abstractRecordID,
                  let record = try await store.abstractRecord(withID: recordID)
        {
            let identity = WPIdentity.abstract(recordID: recordID)
            let handle = try await handleRegistry.handle(for: identity)
            object = try await classManager.awaken(
                identity: identity, className: record.className, handle: handle)
        } else {
            guard let provider = await uriProviderResolver(uri) else {
                throw ProviderError.unresolvable(uri)
            }
            object = try await reclassifiedIfNeeded(
                try await provider.resolve(uri), refresh: false)
        }
        // Snapshot capture is a display cache refresh, so it is best-effort: a
        // registry write problem must degrade the next offline render, never
        // fail the resolve or enumeration that produced perfectly good objects.
        try? await snapshotStore.capture(object)
        return object
    }

    public func contents(
        of container: WPObject & WPContainer
    ) async throws -> [WPObject] {
        guard let provider = await objectProviderResolver(container) else {
            throw ProviderError.unresolvable(container.uri)
        }

        let providerChildren = try await provider.children(of: container)
        let columns = await provider.detailsColumns(for: container)
        let columnIDs = columns.map(\.id)
        await snapshotStore.register(columns, for: provider.providerID)
        var nativeObjects: [WPObject] = []
        nativeObjects.reserveCapacity(providerChildren.count)
        for child in providerChildren {
            nativeObjects.append(try await reclassifiedIfNeeded(child, refresh: true))
        }
        let locationHandle: WPHandle?
        if let handle = container.handle {
            locationHandle = handle
        } else if let fileSystem = container as? WPFileSystem {
            locationHandle = try await handleRegistry.handle(for: .fileSystem(
                bookmark: nil, path: fileSystem.fileURL.path))
        } else if container is WPTransient {
            locationHandle = try await handleRegistry.handle(
                for: .transient(uri: container.uri))
        } else {
            locationHandle = nil
        }
        guard let locationHandle else {
            try? await snapshotStore.capture(nativeObjects, columnIDs: columnIDs)
            return nativeObjects
        }

        let records = try await store.abstractRecords(locatedIn: locationHandle)
        var objects = nativeObjects
        var seen = Set(nativeObjects.map(\.uri))
        for record in records {
            let identity = WPIdentity.abstract(recordID: record.recordID)
            let objectHandle = try await handleRegistry.handle(for: identity)
            let object = try await classManager.awaken(
                identity: identity,
                className: record.className,
                handle: objectHandle)
            if seen.insert(object.uri).inserted {
                objects.append(object)
            }
        }
        try? await snapshotStore.capture(objects, columnIDs: columnIDs)
        return objects
    }

    /// Applies the `.CLASSINFO` analogue after the filesystem provider has made
    /// its ordinary native snapshot. Only a registered, persisted foreign class
    /// replaces that snapshot; absent/unknown class metadata deliberately falls
    /// back to the provider's default object.
    private func reclassifiedIfNeeded(
        _ object: WPObject, refresh: Bool
    ) async throws -> WPObject {
        guard let file = object as? WPFileSystem else { return object }
        let url = file.fileURL
        guard var classInfo = try? ExtendedAttributeStore.classInfo(at: url),
              let persistedClassName = classInfo.className,
              persistedClassName != object.className,
              await classManager.descriptor(for: persistedClassName) != nil
        else { return object }

        let identity = WPIdentity.fileSystem(
            bookmark: try? url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil),
            path: url.standardizedFileURL.path)
        let handle: WPHandle
        if let existing = object.handle ?? classInfo.handle.map(WPHandle.init(rawValue:)) {
            handle = existing
            if classInfo.handle != existing.rawValue {
                classInfo.handle = existing.rawValue
                try ExtendedAttributeStore.write(classInfo, at: url)
            }
        } else {
            handle = try await handleRegistry.mint(for: identity)
            classInfo.handle = handle.rawValue
            try ExtendedAttributeStore.write(classInfo, at: url)
        }
        if refresh { await classManager.makeDormant(object.uri) }
        return try await classManager.awaken(
            identity: identity, className: persistedClassName, handle: handle)
    }
}
