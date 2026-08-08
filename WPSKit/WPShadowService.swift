import Foundation

/// Sole runtime-owned facade for shadow creation, target routing, relocation,
/// removal, and background resolution. Providers never receive this service
/// and never touch the registry or snapshot store.
public actor WPShadowService {
    public typealias ContainerChangeHandler =
        @Sendable (Set<ObjectURI>) async -> Void

    private enum ResolutionResult: Sendable {
        case resolved(WPObject)
        case unverified
        case stale
    }

    private struct Work: Sendable {
        let handle: WPHandle
        let providerID: String
        let refresh: Bool
    }

    private let classManager: WPClassManager
    private let creation: WPObjectCreationService
    private let abstractObjects: WPAbstractObjectService
    private let snapshots: WPSnapshotStore?

    private var results: [WPHandle: ResolutionResult] = [:]
    private var containersByHandle: [WPHandle: Set<ObjectURI>] = [:]
    private var handlesByContainer: [ObjectURI: Set<WPHandle>] = [:]

    private var queue: [Work] = []
    private var queuedHandles: Set<WPHandle> = []
    private var inFlightHandles: Set<WPHandle> = []
    private var inFlightByProvider: [String: Int] = [:]
    private var waiters: [WPHandle: [CheckedContinuation<WPObject, Error>]] = [:]

    private var pendingNotifications: Set<ObjectURI> = []
    private var notificationTask: Task<Void, Never>?
    private var onContainerChange: ContainerChangeHandler?

    private static let globalLimit = 16
    private static let providerLimit = 4
    private static let coalescingNanoseconds: UInt64 = 250_000_000

    public init(
        classManager: WPClassManager,
        creation: WPObjectCreationService,
        abstractObjects: WPAbstractObjectService,
        snapshots: WPSnapshotStore? = nil
    ) {
        self.classManager = classManager
        self.creation = creation
        self.abstractObjects = abstractObjects
        self.snapshots = snapshots
    }

    public func setContainerChangeHandler(
        _ handler: @escaping ContainerChangeHandler
    ) {
        onContainerChange = handler
    }

    public func state(for handle: WPHandle) async -> WPShadowTargetState? {
        guard let result = results[handle] else { return nil }
        switch result {
        case .resolved(let target):
            return .resolved(target)
        case .unverified:
            return .unverified(snapshot: try? await snapshots?.snapshot(for: handle))
        case .stale:
            return .stale
        }
    }

    /// Registers pending shadows after a container listing. The work is
    /// deduplicated across every open container and only pending (never an
    /// already-unverified result) is automatically retried.
    public func enqueue(_ shadows: [WPShadow], in containerURI: ObjectURI) async {
        for shadow in shadows {
            containersByHandle[shadow.targetHandle, default: []].insert(containerURI)
            handlesByContainer[containerURI, default: []].insert(shadow.targetHandle)
            guard case .pending = shadow.targetState,
                  results[shadow.targetHandle] == nil,
                  !queuedHandles.contains(shadow.targetHandle),
                  !inFlightHandles.contains(shadow.targetHandle)
            else { continue }
            let providerID = await providerID(for: shadow.targetHandle)
            queue.append(Work(
                handle: shadow.targetHandle,
                providerID: providerID,
                refresh: false))
            queuedHandles.insert(shadow.targetHandle)
        }
        pump()
    }

    /// One target changed in a way its shadows must show — the durable state
    /// behind it was rewritten, not merely re-read. `results` caches the
    /// resolved target *instance*, and a rewritten abstract is a different
    /// instance, so without this a shadow keeps drawing the previous title and
    /// icon for the rest of the session no matter how often its container
    /// reloads (`31-tag-colors.md §6`, ADR-0081).
    ///
    /// Narrower than `refresh(in:)`: only this handle is discarded, and only
    /// the shadows pointing at it are made dormant.
    public func invalidateResolution(of handle: WPHandle) async {
        results[handle] = nil
        await classManager.makeShadowsDormant(targeting: handle)
        guard !queuedHandles.contains(handle), !inFlightHandles.contains(handle) else { return }
        queue.append(Work(
            handle: handle,
            providerID: await providerID(for: handle),
            refresh: true))
        queuedHandles.insert(handle)
        pump()
    }

    /// Explicit Refresh means "check again": discard this container's
    /// per-session results, make its shadow instances dormant, and re-enqueue.
    public func refresh(in containerURI: ObjectURI) async {
        let handles = handlesByContainer[containerURI] ?? []
        for handle in handles {
            containersByHandle[handle, default: []].insert(containerURI)
            results[handle] = nil
            await classManager.makeShadowsDormant(targeting: handle)
            guard !queuedHandles.contains(handle), !inFlightHandles.contains(handle)
            else { continue }
            let providerID = await providerID(for: handle)
            queue.append(Work(
                handle: handle,
                providerID: providerID,
                refresh: true))
            queuedHandles.insert(handle)
        }
        pump()
    }

    public func createShadow(
        of target: WPObject,
        in destination: WPObject & WPContainer,
        title: WPShadowTitlePolicy = .followsTarget
    ) async throws -> WPShadow {
        guard target.capabilities.contains(.shadowable) || target is WPShadow else {
            throw ProviderError.unsupportedOperation("create shadow")
        }
        let ultimate = try await operationalTarget(of: target)
        let targetHandle = try await creation.ensureHandle(for: ultimate)
        // The handle now exists, so this obeys the automatic capture scope.
        try await snapshots?.capture(ultimate, handle: targetHandle)
        // Creation holds the live target, so record it as this session's
        // resolution *before* the new record awakens. Otherwise a purely local
        // gesture returns a pending shadow with no icon and no target until the
        // background actor happens to revisit a handle already known good.
        results[targetHandle] = .resolved(ultimate)
        let destinationHandle = try await creation.ensureHandle(for: destination)
        let fallbackTitle: String
        let titleMode: WPShadowTitleMode
        switch title {
        case .followsTarget:
            fallbackTitle = ultimate.title
            titleMode = .followsTarget
        case .fixed(let fixed):
            fallbackTitle = fixed
            titleMode = .fixed
        }
        let object = try await abstractObjects.create(
            className: "WPShadow",
            locationHandle: destinationHandle,
            state: WPAbstractStateEnvelope(
                title: fallbackTitle,
                providerPayload: try WPShadowPayload(
                    targetHandle: targetHandle, titleMode: titleMode).encoded()))
        guard let shadow = object as? WPShadow else {
            throw WPSRuntimeError.invalidShadowState
        }
        return shadow
    }

    public func installShadowOnce(
        markerKey: String,
        recordID: String,
        of target: WPObject,
        in destination: WPObject & WPContainer,
        title: String
    ) async throws -> WPShadow? {
        let ultimate = try await operationalTarget(of: target)
        let targetHandle = try await creation.ensureHandle(for: ultimate)
        try await snapshots?.capture(ultimate, handle: targetHandle)
        results[targetHandle] = .resolved(ultimate)
        let destinationHandle = try await creation.ensureHandle(for: destination)
        let object = try await abstractObjects.installOnce(
            markerKey: markerKey,
            recordID: recordID,
            className: "WPShadow",
            locationHandle: destinationHandle,
            state: WPAbstractStateEnvelope(
                title: title,
                providerPayload: try WPShadowPayload(
                    targetHandle: targetHandle, titleMode: .fixed).encoded()))
        return object as? WPShadow
    }

    public func resolveTarget(of shadow: WPShadow) async -> WPObject? {
        if let target = shadow.target { return target }
        return try? await forceResolve(shadow.targetHandle)
    }

    /// Operational gestures never trust a snapshot. Pending and unverified
    /// shadows jump the background queue and await one live resolution.
    public func operationalTarget(of object: WPObject) async throws -> WPObject {
        guard let shadow = object as? WPShadow else { return object }
        if let target = shadow.target { return target }
        return try await forceResolve(shadow.targetHandle)
    }

    public func forceResolve(_ handle: WPHandle) async throws -> WPObject {
        try await withCheckedThrowingContinuation { continuation in
            waiters[handle, default: []].append(continuation)
            if let index = queue.firstIndex(where: { $0.handle == handle }) {
                let work = queue.remove(at: index)
                queue.insert(work, at: 0)
            } else if !inFlightHandles.contains(handle) {
                Task { [weak self] in
                    guard let self else { return }
                    let providerID = await self.providerID(for: handle)
                    await self.enqueueInteractive(
                        Work(handle: handle, providerID: providerID, refresh: true))
                }
            }
            pump()
        }
    }

    private func enqueueInteractive(_ work: Work) {
        guard !inFlightHandles.contains(work.handle) else { return }
        if let index = queue.firstIndex(where: { $0.handle == work.handle }) {
            queue.remove(at: index)
        }
        queue.insert(work, at: 0)
        queuedHandles.insert(work.handle)
        pump()
    }

    @discardableResult
    public func relocate(
        _ shadow: WPShadow,
        to destination: WPObject & WPContainer
    ) async throws -> WPShadow {
        let handle = try await creation.ensureHandle(for: destination)
        let object = try await abstractObjects.relocate(
            recordID: shadow.recordID, to: handle)
        guard let relocated = object as? WPShadow else {
            throw WPSRuntimeError.invalidShadowState
        }
        return relocated
    }

    public func remove(_ shadow: WPShadow) async throws {
        try await abstractObjects.destroy(
            recordID: shadow.recordID,
            preflight: { _, _ in },
            cleanup: { _, _ in })
    }

    @discardableResult
    public func rename(_ shadow: WPShadow, to title: String) async throws -> WPShadow {
        var state = try await abstractObjects.state(for: shadow.recordID)
        var payload = try WPShadowPayload.decode(state.providerPayload)
        state.title = title
        payload.titleMode = .fixed
        state.providerPayload = try payload.encoded()
        let object = try await abstractObjects.replaceState(
            recordID: shadow.recordID, state: state)
        guard let renamed = object as? WPShadow else {
            throw WPSRuntimeError.invalidShadowState
        }
        return renamed
    }

    private func providerID(for handle: WPHandle) async -> String {
        if let snapshots {
            do {
                if let snapshot = try await snapshots.snapshot(for: handle) {
                    return snapshot.providerID
                }
            } catch {
                // A registry read failure must not prevent bounded resolution.
            }
        }
        return "unknown"
    }

    private func pump() {
        while inFlightHandles.count < Self.globalLimit {
            guard let index = queue.firstIndex(where: {
                inFlightByProvider[$0.providerID, default: 0] < Self.providerLimit
            }) else { return }
            let work = queue.remove(at: index)
            queuedHandles.remove(work.handle)
            guard !inFlightHandles.contains(work.handle) else { continue }
            inFlightHandles.insert(work.handle)
            inFlightByProvider[work.providerID, default: 0] += 1
            Task { [weak self] in
                await self?.perform(work)
            }
        }
    }

    private func perform(_ work: Work) async {
        let outcome: ResolutionResult
        let completion: Result<WPObject, Error>
        do {
            let target = try await classManager.resolveUltimateTarget(
                work.handle,
                refresh: work.refresh)
            try? await snapshots?.captureResolvedTarget(target, handle: work.handle)
            outcome = .resolved(target)
            completion = .success(target)
        } catch {
            if Self.isDefinitivelyGone(error) {
                try? await snapshots?.delete(work.handle)
                outcome = .stale
            } else {
                outcome = .unverified
            }
            completion = .failure(error)
        }

        results[work.handle] = outcome
        inFlightHandles.remove(work.handle)
        let current = inFlightByProvider[work.providerID, default: 1] - 1
        inFlightByProvider[work.providerID] = current == 0 ? nil : current
        await classManager.makeShadowsDormant(targeting: work.handle)

        let continuations = waiters.removeValue(forKey: work.handle) ?? []
        for continuation in continuations {
            continuation.resume(with: completion)
        }
        pendingNotifications.formUnion(containersByHandle[work.handle] ?? [])
        scheduleNotification()
        pump()
    }

    private static func isDefinitivelyGone(_ error: Error) -> Bool {
        if case ProviderError.unresolvable = error { return true }
        guard let runtimeError = error as? WPSRuntimeError else { return false }
        switch runtimeError {
        case .unknownHandle, .invalidStoredIdentity, .abstractRecordNotFound:
            return true
        default:
            return false
        }
    }

    private func scheduleNotification() {
        guard notificationTask == nil else { return }
        notificationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.coalescingNanoseconds)
            await self?.flushNotifications()
        }
    }

    private func flushNotifications() async {
        let containers = pendingNotifications
        pendingNotifications.removeAll()
        notificationTask = nil
        guard !containers.isEmpty else { return }
        await onContainerChange?(containers)
    }
}

public enum WPShadowTitlePolicy: Sendable, Hashable {
    case followsTarget
    case fixed(String)
}
