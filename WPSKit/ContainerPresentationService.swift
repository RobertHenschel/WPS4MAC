import CoreGraphics
import Foundation

/// One storage-class-aware presentation gateway shared by icon windows and the
/// standard View/Sort/Window pages. Transient state exists only in this process.
@MainActor
public final class ContainerPresentationService {
    private let abstractObjects: WPAbstractObjectService
    private var cachedSettings: [ObjectURI: FolderEA] = [:]
    private var sessionPositions: [ObjectURI: [ObjectURI: EAPoint]] = [:]
    /// Zoom level for a zoomable full-window provider pane, keyed by
    /// container URI then pane-descriptor id. Session-only, like
    /// `sessionPositions`: a remote-derived container's chosen zoom is never
    /// written to `FolderEA`, xattrs, or an abstract payload.
    private var sessionPaneZoom: [ObjectURI: [String: Int]] = [:]

    public init(abstractObjects: WPAbstractObjectService) {
        self.abstractObjects = abstractObjects
    }

    public func settings(for container: WPObject) -> FolderEA {
        if let cached = cachedSettings[container.uri] { return cached }
        let settings: FolderEA
        if let fileSystem = container as? WPFileSystem {
            settings = (try? ExtendedAttributeStore.folder(at: fileSystem.fileURL))
                ?? FolderEA()
        } else if let abstract = container as? WPAbstract {
            settings = abstract.containerPresentation ?? FolderEA()
        } else {
            settings = FolderEA()
        }
        cachedSettings[container.uri] = settings
        return settings
    }

    public func refresh(_ container: WPObject) async throws -> FolderEA {
        let settings: FolderEA
        if let fileSystem = container as? WPFileSystem {
            settings = try ExtendedAttributeStore.folder(at: fileSystem.fileURL)
        } else if let abstract = container as? WPAbstract {
            settings = (try await abstractObjects.state(for: abstract.recordID))
                .containerPresentation ?? FolderEA()
        } else if container is WPTransient {
            settings = (try await abstractObjects.transientPresentation(for: container.uri))
                ?? FolderEA()
        } else {
            settings = cachedSettings[container.uri] ?? FolderEA()
        }
        cachedSettings[container.uri] = settings
        return settings
    }

    /// Hydrates the synchronous `settings(for:)` cache before a window is
    /// built, so a `WPTransient` container's persisted layout, view mode,
    /// icon size, and window frame are honored at open time — not only after
    /// the first async reload. Filesystem/abstract containers read their state
    /// synchronously already, so this is a cheap no-op refresh for them.
    public func preload(_ container: WPObject) async {
        _ = try? await refresh(container)
    }

    @discardableResult
    public func update(
        _ container: WPObject,
        _ mutation: (inout FolderEA) -> Void
    ) async throws -> FolderEA {
        var settings = settings(for: container)
        mutation(&settings)
        try await persist(settings, for: container)
        cachedSettings[container.uri] = settings
        return settings
    }

    /// Child icon positions belong to the container that owns the children, not
    /// necessarily to the window showing them (`30 §6`). A `WPChildPositionProxy`
    /// — a tag's by-type group — redirects only this one concern; every other
    /// `FolderEA` field (view mode, frame, sort) stays with the proxy itself.
    private func positionOwner(of container: WPObject) -> WPObject {
        (container as? any WPChildPositionProxy)?.childPositionOwner ?? container
    }

    public func positions(
        in container: WPObject,
        for objects: [WPObject]
    ) -> [ObjectURI: CGPoint] {
        let container = positionOwner(of: container)
        let settings = settings(for: container)
        let session = sessionPositions[container.uri] ?? [:]
        var result: [ObjectURI: CGPoint] = [:]
        for object in objects {
            if container is WPTransient {
                if let point = session[object.uri] { result[object.uri] = point.cgPoint }
            } else if let file = object as? WPFileSystem,
                      let point = settings.childPositions[file.fileURL.lastPathComponent]
            {
                result[object.uri] = point.cgPoint
            } else if let abstract = object as? WPAbstract,
                      let handle = abstract.handle,
                      let point = settings.abstractPositions[String(handle.rawValue)]
            {
                result[object.uri] = point.cgPoint
            } else if let point = session[object.uri] {
                result[object.uri] = point.cgPoint
            }
        }
        return result
    }

    public func recordPositions(
        _ positions: [(WPObject, CGPoint)],
        in container: WPObject
    ) async throws {
        let container = positionOwner(of: container)
        var settings = settings(for: container)
        var session = sessionPositions[container.uri] ?? [:]
        var hasPersistentChange = false

        for (object, point) in positions {
            if container is WPTransient {
                session[object.uri] = EAPoint(point)
            } else if let file = object as? WPFileSystem {
                settings.childPositions[file.fileURL.lastPathComponent] = EAPoint(point)
                hasPersistentChange = true
            } else if let abstract = object as? WPAbstract, let handle = abstract.handle {
                settings.abstractPositions[String(handle.rawValue)] = EAPoint(point)
                hasPersistentChange = true
            } else {
                session[object.uri] = EAPoint(point)
            }
        }
        sessionPositions[container.uri] = session
        if hasPersistentChange {
            try await persist(settings, for: container)
            cachedSettings[container.uri] = settings
        }
    }

    public func transferNativePosition(
        from oldObject: WPObject,
        to newObject: WPObject,
        in container: WPObject
    ) async throws {
        guard let oldFile = oldObject as? WPFileSystem,
              let newFile = newObject as? WPFileSystem
        else { return }
        try await update(container) { settings in
            if let point = settings.childPositions.removeValue(
                forKey: oldFile.fileURL.lastPathComponent)
            {
                settings.childPositions[newFile.fileURL.lastPathComponent] = point
            }
        }
    }

    /// Prunes only stale durable abstract placement metadata. Authoritative
    /// membership remains the store's `location_handle` query.
    public func reconcileAbstractPositions(
        in container: WPObject,
        objects: [WPObject]
    ) async throws {
        guard !(container is WPTransient) else { return }
        // A listing that shows position proxies — a grouped tag's by-type
        // folders — is not authoritative over this container's child
        // positions: the real children are inside the proxies, so every
        // member's placement would be pruned here (`30 §6`).
        guard !objects.contains(where: {
            ($0 as? any WPChildPositionProxy)?.childPositionOwner?.uri == container.uri
        }) else { return }
        let liveHandles = Set(objects.compactMap { ($0 as? WPAbstract)?.handle }
            .map { String($0.rawValue) })
        let stale = Set(settings(for: container).abstractPositions.keys)
            .subtracting(liveHandles)
        guard !stale.isEmpty else { return }
        try await update(container) { settings in
            for key in stale { settings.abstractPositions[key] = nil }
        }
    }

    public func paneZoomLevel(for container: WPObject, paneID: String) -> Int? {
        sessionPaneZoom[container.uri]?[paneID]
    }

    public func setPaneZoomLevel(_ level: Int, for container: WPObject, paneID: String) {
        sessionPaneZoom[container.uri, default: [:]][paneID] = level
    }

    private func persist(_ settings: FolderEA, for container: WPObject) async throws {
        if let fileSystem = container as? WPFileSystem {
            try ExtendedAttributeStore.write(settings, at: fileSystem.fileURL)
        } else if let abstract = container as? WPAbstract {
            _ = try await abstractObjects.replaceContainerPresentation(
                recordID: abstract.recordID, with: settings)
        } else if container is WPTransient {
            // The FolderPos analog: durable per-transient layout keyed by the
            // container's lazily minted HOBJECT (`04 §4`). Child icon positions
            // stay session-only — `recordPositions` never routes here.
            try await abstractObjects.replaceTransientPresentation(
                for: container.uri, with: settings)
        }
    }
}
