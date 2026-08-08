import Foundation

public enum WPAbstractChangeKind: Equatable, Sendable {
    case created
    case updated
    case relocated
    case destroyed
}

public struct WPAbstractChange: Sendable {
    public let kind: WPAbstractChangeKind
    public let objectURI: ObjectURI
    public let oldLocation: WPHandle?
    public let newLocation: WPHandle?
}

/// The sole writer for durable abstract-object identity, common state, opaque
/// payload, and authoritative location. Providers interact through ProviderHost
/// and never receive `WPINIStore`.
public actor WPAbstractObjectService {
    public typealias ChangeObserver = @Sendable (WPAbstractChange) -> Void

    private let store: WPINIStore
    private let handleRegistry: WPHandleRegistry
    private let classManager: WPClassManager
    private var changeObserver: ChangeObserver?

    public init(
        store: WPINIStore,
        handleRegistry: WPHandleRegistry,
        classManager: WPClassManager
    ) {
        self.store = store
        self.handleRegistry = handleRegistry
        self.classManager = classManager
    }

    public func setChangeObserver(_ observer: ChangeObserver?) {
        changeObserver = observer
    }

    public func state(for recordID: String) async throws -> WPAbstractStateEnvelope {
        guard let state = try await store.abstractState(withID: recordID) else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }
        return state
    }

    /// Every **configured** record of one class, as the provider-facing
    /// summaries behind `AbstractRecordEnumeratingHost` (`37 §16.1`) — the set a
    /// search adopter offers as scopes.
    ///
    /// **Templates are excluded.** A `.template`-styled record is the stationery
    /// a configured object is torn off *from*, not a configured object, and
    /// `WPAbstractRecordSummary` deliberately carries no style — so an adopter
    /// could not tell the two apart even if it tried. The rule therefore lives
    /// here, where no present or future adopter can forget it (`44 §13`,
    /// ADR-0135). Plan 44 found the failure: the Slack archive template ships a
    /// *working* default `objectsDirectory`, so it offered a duplicate of every
    /// workspace the real archive did; IMAP/Notion/Tracker were spared only
    /// because their own templates' payloads happen to be unconfigured.
    ///
    /// A record whose state cannot be read is still returned, with an empty
    /// payload, exactly as before: an adopter's configured-ness guard rejects
    /// it, and dropping it here would hide a corrupt record instead of letting
    /// it fail where the owner can see it.
    public func configuredRecordSummaries(
        ofClass className: String
    ) async throws -> [WPAbstractRecordSummary] {
        var summaries: [WPAbstractRecordSummary] = []
        for record in try await store.abstractRecords(ofClass: className) {
            let state = try? await state(for: record.recordID)
            if state?.style.contains(.template) == true { continue }
            summaries.append(WPAbstractRecordSummary(
                recordID: record.recordID,
                className: record.className,
                title: state?.title ?? "",
                providerPayload: state?.providerPayload ?? Data(),
                // From the **record**, not the envelope: a record whose state
                // cannot be read is still returned (see above), and its dates
                // are readable regardless of the payload blob.
                createdAt: record.createdAt,
                updatedAt: record.updatedAt))
        }
        return summaries
    }

    public func create(
        recordID: String? = nil,
        className: String,
        locationHandle: WPHandle?,
        state: WPAbstractStateEnvelope
    ) async throws -> WPObject {
        guard await classManager.descriptor(for: className) != nil else {
            throw WPSRuntimeError.unknownClass(className)
        }
        let created: (record: WPAbstractRecord, handle: WPHandle)
        if let recordID {
            created = try await store.createAbstract(
                recordID: recordID, className: className,
                locationHandle: locationHandle, state: state)
        } else {
            created = try await store.createAbstract(
                className: className, locationHandle: locationHandle, state: state)
        }
        let object = try await classManager.awaken(
            identity: .abstract(recordID: created.record.recordID),
            className: className,
            handle: created.handle)
        notify(
            .created,
            recordID: created.record.recordID,
            oldLocation: nil,
            newLocation: locationHandle)
        return object
    }

    /// Transactional one-time installation used by runtime-owned system
    /// abstracts. Existing rows are never rewritten; a missing row behind an
    /// existing marker is intentional removal and returns nil.
    public func installOnce(
        markerKey: String,
        recordID: String,
        className: String,
        locationHandle: WPHandle?,
        state: WPAbstractStateEnvelope
    ) async throws -> WPObject? {
        guard await classManager.descriptor(for: className) != nil else {
            throw WPSRuntimeError.unknownClass(className)
        }
        let result = try await store.installAbstractOnce(
            markerKey: markerKey,
            recordID: recordID,
            className: className,
            locationHandle: locationHandle,
            state: state)
        switch result {
        case .installed(_, let handle):
            let object = try await classManager.awaken(
                identity: .abstract(recordID: recordID),
                className: className,
                handle: handle)
            notify(
                .created, recordID: recordID,
                oldLocation: nil, newLocation: locationHandle)
            return object
        case .alreadyInstalled(let record, let handle):
            guard let record, let handle else { return nil }
            return try await classManager.awaken(
                identity: .abstract(recordID: recordID),
                className: record.className,
                handle: handle)
        }
    }

    public func rename(recordID: String, to title: String) async throws -> WPObject {
        var state = try await state(for: recordID)
        state.title = title
        return try await replaceState(recordID: recordID, state: state)
    }

    @discardableResult
    public func replacePayload(recordID: String, with payload: Data) async throws -> WPObject {
        var state = try await state(for: recordID)
        state.providerPayload = payload
        return try await replaceState(recordID: recordID, state: state)
    }

    @discardableResult
    public func replaceContainerPresentation(
        recordID: String,
        with presentation: FolderEA?
    ) async throws -> WPObject {
        var state = try await state(for: recordID)
        state.containerPresentation = presentation
        return try await replaceState(recordID: recordID, state: state)
    }

    /// Reads a transient container's durable presentation (the `FolderPos`
    /// analog, `04 §4`). Returns nil when the user has never customized it, so
    /// the caller falls back to class defaults. A missing handle means the same.
    public func transientPresentation(for uri: ObjectURI) async throws -> FolderEA? {
        let identity = WPIdentity.transient(uri: uri)
        guard let handle = try await handleRegistry.handle(for: identity),
              let data = try await store.transientPresentation(forHandle: handle)
        else { return nil }
        return try PropertyListDecoder().decode(FolderEA.self, from: data)
    }

    /// Persists (or, with nil, clears) a transient container's presentation.
    /// The transient HOBJECT is minted lazily on first customization — the same
    /// "referenced ⇒ mint a handle" rule that shadows and manual positions use
    /// (`04 §4`) — so browsing remote data that is never customized writes
    /// nothing durable.
    public func replaceTransientPresentation(
        for uri: ObjectURI,
        with presentation: FolderEA?
    ) async throws {
        let identity = WPIdentity.transient(uri: uri)
        if let presentation {
            let handle: WPHandle
            if let existing = try await handleRegistry.handle(for: identity) {
                handle = existing
            } else {
                handle = try await handleRegistry.mint(for: identity)
            }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(presentation)
            try await store.setTransientPresentation(data, forHandle: handle)
        } else if let handle = try await handleRegistry.handle(for: identity) {
            try await store.clearTransientPresentation(forHandle: handle)
        }
    }

    @discardableResult
    public func relocate(recordID: String, to locationHandle: WPHandle?) async throws -> WPObject {
        guard let record = try await store.abstractRecord(withID: recordID) else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }
        try await store.relocateAbstract(recordID: recordID, to: locationHandle)
        let object = try await awaken(recordID: recordID, className: record.className)
        notify(
            .relocated,
            recordID: recordID,
            oldLocation: record.locationHandle,
            newLocation: locationHandle)
        return object
    }

    public func copy(
        recordID: String,
        to locationHandle: WPHandle?,
        clonePayload: @Sendable (Data) async throws -> Data
    ) async throws -> WPObject {
        guard let record = try await store.abstractRecord(withID: recordID) else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }
        var state = try await state(for: recordID)
        state.providerPayload = try await clonePayload(state.providerPayload)
        return try await create(
            className: record.className,
            locationHandle: locationHandle,
            state: state)
    }

    public func destroy(
        recordID: String,
        preflight: @Sendable (String, Data) async throws -> Void,
        cleanup: @Sendable (String, Data) async throws -> Void
    ) async throws {
        guard let record = try await store.abstractRecord(withID: recordID) else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }
        let state = try await state(for: recordID)
        try await preflight(record.className, state.providerPayload)
        try await store.deleteAbstract(recordID: recordID)
        await classManager.makeDormant(WPIdentity.abstract(recordID: recordID).uri)
        notify(
            .destroyed,
            recordID: recordID,
            oldLocation: record.locationHandle,
            newLocation: nil)
        try await cleanup(record.className, state.providerPayload)
    }

    /// Materializes each descriptor declaration as one real `.template` row.
    /// A deterministic runtime-owned record id makes installation idempotent
    /// without introducing a parallel template registry/table.
    public func ensureDefaultTemplates(
        from descriptors: [WPClassDescriptor],
        in templatesHandle: WPHandle
    ) async throws {
        for descriptor in descriptors {
            for declaration in descriptor.defaultTemplates {
                let recordID = Self.templateRecordID(
                    providerID: descriptor.providerID,
                    className: descriptor.className,
                    installationID: declaration.installationID)
                if try await store.abstractRecord(withID: recordID) != nil { continue }
                let state = WPAbstractStateEnvelope(
                    title: declaration.title,
                    style: [.template],
                    providerPayload: declaration.providerPayload)
                let created = try await store.createAbstract(
                    recordID: recordID,
                    className: descriptor.className,
                    locationHandle: templatesHandle,
                    state: state)
                _ = try await classManager.awaken(
                    identity: .abstract(recordID: recordID),
                    className: descriptor.className,
                    handle: created.handle)
                notify(
                    .created,
                    recordID: recordID,
                    oldLocation: nil,
                    newLocation: templatesHandle)
            }
        }
    }

    public func replaceState(
        recordID: String,
        state: WPAbstractStateEnvelope
    ) async throws -> WPObject {
        guard let record = try await store.abstractRecord(withID: recordID) else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }
        try await store.updateAbstractState(recordID: recordID, state: state)
        await classManager.makeDormant(WPIdentity.abstract(recordID: recordID).uri)
        let object = try await awaken(recordID: recordID, className: record.className)
        notify(
            .updated,
            recordID: recordID,
            oldLocation: record.locationHandle,
            newLocation: record.locationHandle)
        return object
    }

    private func awaken(recordID: String, className: String) async throws -> WPObject {
        let identity = WPIdentity.abstract(recordID: recordID)
        let handle: WPHandle
        if let existing = try await handleRegistry.handle(for: identity) {
            handle = existing
        } else {
            // Repairs only legacy rows created before immediate abstract handles.
            // New rows always receive this handle inside `createAbstract`.
            handle = try await handleRegistry.mint(for: identity)
        }
        return try await classManager.awaken(
            identity: identity,
            className: className,
            handle: handle)
    }

    private func notify(
        _ kind: WPAbstractChangeKind,
        recordID: String,
        oldLocation: WPHandle?,
        newLocation: WPHandle?
    ) {
        changeObserver?(WPAbstractChange(
            kind: kind,
            objectURI: WPIdentity.abstract(recordID: recordID).uri,
            oldLocation: oldLocation,
            newLocation: newLocation))
    }

    private static func templateRecordID(
        providerID: String,
        className: String,
        installationID: String
    ) -> String {
        let key = "\(providerID)\u{0}\(className)\u{0}\(installationID)"
        let encoded = Data(key.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "default-template-\(encoded)"
    }
}
