import Foundation

/// Actor-backed bidirectional handle registry persisted by `WPINIStore`.
public actor WPHandleRegistry {
    private let store: WPINIStore

    public init(store: WPINIStore) {
        self.store = store
    }

    public func handle(forWellKnown id: WPObjectID) async throws -> WPHandle? {
        try await store.handle(forWellKnown: id)
    }

    public func bindWellKnown(_ id: WPObjectID, to handle: WPHandle) async throws {
        try await store.bindWellKnown(id, to: handle)
    }

    public func handle(for identity: WPIdentity) async throws -> WPHandle? {
        try await store.handle(for: identity)
    }

    public func mint(for identity: WPIdentity) async throws -> WPHandle {
        try await store.insertHandle(for: identity)
    }

    public func identity(of handle: WPHandle) async throws -> WPIdentity? {
        try await store.identity(of: handle)
    }

    public func rebind(_ handle: WPHandle, to identity: WPIdentity) async throws {
        try await store.rebind(handle, to: identity)
    }
}

