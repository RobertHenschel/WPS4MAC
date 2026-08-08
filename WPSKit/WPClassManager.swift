import Foundation

/// Selects a provider-default class when no persisted class override exists.
/// The shell supplies this after its provider registry has loaded.
public typealias WPClassNameResolver = @Sendable (WPIdentity) async throws -> String
public typealias WPShadowStateResolver =
    @Sendable (WPHandle) async -> WPShadowTargetState?

@MainActor
public final class WPActiveObjectTable {
    private var objects: [ObjectURI: WPObject] = [:]

    public init() {}

    public func object(for uri: ObjectURI) -> WPObject? {
        objects[uri]
    }

    /// Returns the canonical object, retaining an existing instance on collision.
    @discardableResult
    public func insert(_ object: WPObject) -> WPObject {
        if let existing = objects[object.uri] { return existing }
        objects[object.uri] = object
        return object
    }

    public func makeDormant(_ uri: ObjectURI) {
        objects.removeValue(forKey: uri)
    }

    public var allObjects: [WPObject] { Array(objects.values) }
}

/// SOMClassMgr analog: class registration plus singleton awakening.
public actor WPClassManager {
    private var descriptors: [String: WPClassDescriptor] = [:]
    private var classNameResolver: WPClassNameResolver?
    private let handleRegistry: WPHandleRegistry
    private let activeObjects: WPActiveObjectTable
    private let store: WPINIStore?

    public init(
        handleRegistry: WPHandleRegistry,
        activeObjects: WPActiveObjectTable,
        store: WPINIStore? = nil,
        classNameResolver: WPClassNameResolver? = nil
    ) {
        self.handleRegistry = handleRegistry
        self.activeObjects = activeObjects
        self.store = store
        self.classNameResolver = classNameResolver
    }

    public func setClassNameResolver(_ resolver: @escaping WPClassNameResolver) {
        classNameResolver = resolver
    }

    public func register(_ descriptor: WPClassDescriptor) async {
        descriptors[descriptor.className] = descriptor
        let active = await activeObjects.allObjects
        for object in active {
            if let unavailable = object as? WPUnavailableAbstract,
               unavailable.unavailableClassName == descriptor.className
            {
                await activeObjects.makeDormant(unavailable.uri)
            }
        }
    }

    public func unregister(className: String) async {
        descriptors[className] = nil
        let active = await activeObjects.allObjects
        for object in active where object.className == className {
            await activeObjects.makeDormant(object.uri)
        }
    }

    public func descriptor(for className: String) -> WPClassDescriptor? {
        descriptors[className]
    }

    /// The registered friendly name for `className`, if any
    /// (`15-details-view.md §7`); nil when unregistered or the provider
    /// hasn't supplied one, in which case callers fall back to `className`.
    public func displayName(for className: String) -> String? {
        descriptors[className]?.classDisplayName
    }

    public var allDescriptors: [WPClassDescriptor] {
        Array(descriptors.values)
    }

    public func awaken(_ handle: WPHandle) async throws -> WPObject {
        guard let identity = try await handleRegistry.identity(of: handle) else {
            throw WPSRuntimeError.unknownHandle(handle)
        }
        if let active = await activeObjects.object(for: identity.uri) {
            return active
        }
        let className: String
        if case .abstract(let recordID) = identity,
           let store,
           let record = try await store.abstractRecord(withID: recordID)
        {
            className = record.className
        } else {
            guard let classNameResolver else {
                throw WPSRuntimeError.classNameUnresolved(identity)
            }
            className = try await classNameResolver(identity)
        }
        return try await awaken(identity: identity, className: className, handle: handle)
    }

    public func awaken(
        identity: WPIdentity,
        className: String,
        handle: WPHandle?
    ) async throws -> WPObject {
        if let active = await activeObjects.object(for: identity.uri) {
            return active
        }
        guard let descriptor = descriptors[className] else {
            guard case .abstract(let recordID) = identity,
                  let store,
                  let record = try await store.abstractRecord(withID: recordID)
            else {
                throw WPSRuntimeError.unknownClass(className)
            }
            let state = try WPAbstractStateEnvelope.decode(
                properties: record.properties, className: record.className)
            let unavailable = WPUnavailableAbstract(
                recordID: recordID,
                uri: identity.uri,
                unavailableClassName: record.className,
                title: state.title,
                handle: handle,
                style: state.style,
                containerPresentation: state.containerPresentation,
                createdAt: record.createdAt,
                updatedAt: record.updatedAt)
            return await activeObjects.insert(unavailable)
        }
        let awakened = try await descriptor.awaken(identity, handle)
        return await activeObjects.insert(awakened)
    }

    public func makeDormant(_ uri: ObjectURI) async {
        await activeObjects.makeDormant(uri)
    }

    /// Resolves a shadow handle chain without awakening intermediate shadow
    /// snapshots. This keeps legal resolution re-entrant and makes corrupt
    /// cycles terminate deterministically.
    public func resolveUltimateTarget(
        _ handle: WPHandle,
        visited: Set<WPHandle> = [],
        refresh: Bool = false
    ) async throws -> WPObject {
        guard !visited.contains(handle) else { throw WPSRuntimeError.shadowCycle }
        guard let identity = try await handleRegistry.identity(of: handle) else {
            throw WPSRuntimeError.unknownHandle(handle)
        }
        guard case .abstract(let recordID) = identity,
              let store,
              let record = try await store.abstractRecord(withID: recordID),
              record.className == "WPShadow"
        else {
            if refresh {
                await activeObjects.makeDormant(identity.uri)
            }
            return try await awaken(handle)
        }
        let state = try WPAbstractStateEnvelope.decode(
            properties: record.properties, className: record.className)
        let payload = try WPShadowPayload.decode(state.providerPayload)
        var nextVisited = visited
        nextVisited.insert(handle)
        return try await resolveUltimateTarget(
            payload.targetHandle,
            visited: nextVisited,
            refresh: refresh)
    }

    public func makeShadowsDormant(targeting handle: WPHandle) async {
        for object in await activeObjects.allObjects {
            if let shadow = object as? WPShadow, shadow.targetHandle == handle {
                await activeObjects.makeDormant(shadow.uri)
            }
        }
    }

    /// Registers the built-in, shell-owned abstract classes (under `org.wps.shell`)
    /// so the `contents(of:)` union can awaken a located abstract instead of
    /// throwing `unknownClass`. Currently only `WPShadow` — the one concrete
    /// built-in abstract class that exists. Concrete abstract-folder classes
    /// (Tags, Templates, …) register themselves when their slices land (ADR-0008).
    /// The awaken closure reconstructs the object from its stored abstract record.
    public func registerBuiltInShellClasses(
        store: WPINIStore,
        snapshots: WPSnapshotStore? = nil,
        shadowState: @escaping WPShadowStateResolver = { _ in nil }
    ) async {
        await register(WPClassDescriptor(
            className: "WPShadow",
            parentClassName: "WPAbstract",
            providerID: "org.wps.shell",
            defaultCapabilities: [.open, .properties, .rename, .delete],
            classDisplayName: "Shadow",
            awaken: { identity, handle in
                guard case .abstract(let recordID) = identity,
                    let record = try await store.abstractRecord(withID: recordID)
                else {
                    throw WPSRuntimeError.invalidStoredIdentity
                }
                let state = try WPAbstractStateEnvelope.decode(
                    properties: record.properties,
                    className: record.className)
                let payload = try WPShadowPayload.decode(state.providerPayload)
                let snapshot = try? await snapshots?.snapshot(
                    for: payload.targetHandle)
                let targetState = await shadowState(payload.targetHandle)
                    ?? .pending(snapshot: snapshot)
                let title: String
                if payload.titleMode == .followsTarget {
                    title = targetState.target?.title
                        ?? targetState.snapshot?.title
                        ?? state.title
                } else {
                    title = state.title
                }
                return WPShadow(
                    recordID: recordID,
                    uri: identity.uri,
                    title: title,
                    capabilities: [.open, .properties, .rename, .delete],
                    handle: handle,
                    targetHandle: payload.targetHandle,
                    titleMode: payload.titleMode,
                    targetState: targetState,
                    // The shadow's own record dates, not the target's (`48 §13`).
                    createdAt: record.createdAt,
                    updatedAt: record.updatedAt)
            }))
    }
}
