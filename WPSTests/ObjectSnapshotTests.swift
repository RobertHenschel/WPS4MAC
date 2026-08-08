import XCTest
@testable import WPSKit

private final class SnapshotTestObject: WPObject, @unchecked Sendable {
    let values: [String: DetailsValue]

    init(
        uri: ObjectURI,
        title: String,
        handle: WPHandle?,
        values: [String: DetailsValue] = [:]
    ) {
        self.values = values
        super.init(
            uri: uri,
            className: "SnapshotTestObject",
            providerID: "org.wps.test.snapshot",
            title: title,
            capabilities: [.open],
            handle: handle)
    }

    override func detailsValue(for columnID: String) -> DetailsValue {
        values[columnID] ?? .none
    }
}

private actor SnapshotResolveCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor SnapshotNotificationRecorder {
    private(set) var containers: Set<ObjectURI> = []
    func record(_ uris: Set<ObjectURI>) { containers.formUnion(uris) }
}

@MainActor
final class ObjectSnapshotTests: XCTestCase {
    func testCaptureScopeUpsertDetailsIconCapAndDeletion() async throws {
        let ini = try WPINIStore(inMemory: true)
        let store = WPSnapshotStore(store: ini)
        let handle = WPHandle(rawValue: 42)

        let unreferenced = SnapshotTestObject(
            uri: ObjectURI("snapshot-test://unreferenced"),
            title: "Unreferenced",
            handle: nil)
        try await store.capture(unreferenced, columnIDs: ["subject"])
        let emptyCount = try await ini.objectSnapshotCount()
        XCTAssertEqual(emptyCount, 0)

        let first = SnapshotTestObject(
            uri: ObjectURI("snapshot-test://referenced"),
            title: "First",
            handle: handle,
            values: [
                "subject": .text("Hello"),
                "date": .date(Date(timeIntervalSince1970: 123)),
                "size": .byteSize(2048),
            ])
        try await store.capture(
            first,
            columnIDs: ["subject", "date", "size"],
            iconPNG: Data([1, 2, 3]))
        let capturedValue = try await store.snapshot(for: handle)
        let captured = try XCTUnwrap(capturedValue)
        XCTAssertEqual(captured.title, "First")
        XCTAssertEqual(captured.details["subject"], .text("Hello"))
        XCTAssertEqual(captured.details["date"], .date(Date(timeIntervalSince1970: 123)))
        XCTAssertEqual(captured.details["size"], .byteSize(2048))
        XCTAssertEqual(captured.iconPNG, Data([1, 2, 3]))

        let renamed = SnapshotTestObject(
            uri: first.uri, title: "Renamed", handle: handle,
            values: ["subject": .text("Updated")])
        try await store.capture(
            renamed,
            columnIDs: ["subject"],
            iconPNG: Data(repeating: 7, count: WPSnapshotStore.maximumIconBytes + 1))
        let updatedValue = try await store.snapshot(for: handle)
        let updated = try XCTUnwrap(updatedValue)
        XCTAssertEqual(updated.title, "Renamed")
        XCTAssertEqual(updated.details["subject"], .text("Updated"))
        XCTAssertEqual(updated.details["date"], DetailsValue.none)
        XCTAssertEqual(updated.details["size"], DetailsValue.none)
        XCTAssertEqual(updated.iconPNG, Data([1, 2, 3]))
        let populatedCount = try await ini.objectSnapshotCount()
        XCTAssertEqual(populatedCount, 1)

        try await store.delete(handle)
        let deleted = try await store.snapshot(for: handle)
        XCTAssertNil(deleted)
    }

    /// A details payload this build cannot decode—an encoding from an earlier
    /// build, a truncated blob—must read back as "no cached details" rather than
    /// throwing, because the read happens inside capture and would otherwise
    /// fail the enumeration or awaken that only meant to refresh the row.
    func testUnreadableDetailsPayloadDegradesInsteadOfThrowing() async throws {
        let ini = try WPINIStore(inMemory: true)
        let store = WPSnapshotStore(store: ini)
        let handle = WPHandle(rawValue: 77)

        let foreignPayload = try PropertyListSerialization.data(
            fromPropertyList: ["wps.type": ["kind": "text", "text": "Folder"]],
            format: .binary,
            options: 0)
        try await ini.upsertObjectSnapshot(WPStoredObjectSnapshot(
            handle: handle,
            className: "org.wps.fs.folder",
            providerID: "org.wps.provider.filesystem",
            title: "Legacy",
            details: foreignPayload,
            iconPNG: Data([9]),
            capturedAt: Date(timeIntervalSince1970: 1)))

        let degradedValue = try await store.snapshot(for: handle)
        let degraded = try XCTUnwrap(degradedValue)
        XCTAssertEqual(degraded.title, "Legacy")
        XCTAssertEqual(degraded.iconPNG, Data([9]))
        XCTAssertTrue(degraded.details.isEmpty)
        XCTAssertTrue(degraded.columns.isEmpty)

        // The next capture must succeed and replace the unreadable payload.
        let fresh = SnapshotTestObject(
            uri: ObjectURI("snapshot-test://legacy"),
            title: "Fresh",
            handle: handle,
            values: ["subject": .text("Readable")])
        try await store.capture(fresh, columnIDs: ["subject"])
        let repairedValue = try await store.snapshot(for: handle)
        let repaired = try XCTUnwrap(repairedValue)
        XCTAssertEqual(repaired.title, "Fresh")
        XCTAssertEqual(repaired.details["subject"], .text("Readable"))
    }

    func testShadowAwakenIsOfflineAndUsesSnapshotFallbacks() async throws {
        let ini = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: ini)
        let active = WPActiveObjectTable()
        let counter = SnapshotResolveCounter()
        let classes = WPClassManager(
            handleRegistry: handles,
            activeObjects: active,
            store: ini,
            classNameResolver: { _ in
                await counter.increment()
                throw ProviderError.operationFailed("network must not be touched")
            })
        let snapshots = WPSnapshotStore(store: ini)
        let targetHandle = try await handles.mint(for: .transient(
            uri: ObjectURI("snapshot-test://remote/target")))
        try await snapshots.capture(
            SnapshotTestObject(
                uri: ObjectURI("snapshot-test://remote/target"),
                title: "Last Known Subject",
                handle: targetHandle,
                values: ["from": .text("sender@example.test")]),
            columnIDs: ["from"])

        await classes.registerBuiltInShellClasses(
            store: ini, snapshots: snapshots)
        let created = try await ini.createAbstract(
            recordID: "offline-shadow",
            className: "WPShadow",
            locationHandle: nil,
            state: WPAbstractStateEnvelope(
                title: "Envelope fallback",
                providerPayload: try WPShadowPayload(
                    targetHandle: targetHandle,
                    titleMode: .followsTarget).encoded()))
        let awakened = try await classes.awaken(created.handle)
        let shadow = try XCTUnwrap(awakened as? WPShadow)

        XCTAssertEqual(shadow.title, "Last Known Subject")
        guard case .pending(let snapshot) = shadow.targetState else {
            return XCTFail("new-session shadow must awaken pending")
        }
        XCTAssertEqual(snapshot?.details["from"], .text("sender@example.test"))
        let resolveCount = await counter.count
        XCTAssertEqual(resolveCount, 0)
    }

    func testResolutionTaxonomyKeepsUnverifiedAndDeletesGoneSnapshot() async throws {
        let ini = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: ini)
        let active = WPActiveObjectTable()
        let classes = WPClassManager(
            handleRegistry: handles,
            activeObjects: active,
            store: ini,
            classNameResolver: { _ in "SnapshotRemote" })
        await classes.register(WPClassDescriptor(
            className: "SnapshotRemote",
            parentClassName: "WPTransient",
            providerID: "org.wps.test.snapshot",
            defaultCapabilities: [.open],
            awaken: { identity, _ in
                if identity.uri.rawValue.hasSuffix("/gone") {
                    throw ProviderError.unresolvable(identity.uri)
                }
                throw ProviderError.operationFailed("offline")
            }))
        let abstracts = WPAbstractObjectService(
            store: ini, handleRegistry: handles, classManager: classes)
        let creation = WPObjectCreationService(
            classManager: classes,
            handleRegistry: handles,
            abstractObjects: abstracts,
            providerResolver: { _ in nil })
        let snapshots = WPSnapshotStore(store: ini)
        let service = WPShadowService(
            classManager: classes,
            creation: creation,
            abstractObjects: abstracts,
            snapshots: snapshots)

        let offline = try await handles.mint(for: .transient(
            uri: ObjectURI("snapshot-test://remote/offline")))
        let gone = try await handles.mint(for: .transient(
            uri: ObjectURI("snapshot-test://remote/gone")))
        for handle in [offline, gone] {
            try await snapshots.capture(
                SnapshotTestObject(
                    uri: ObjectURI("snapshot-test://seed/\(handle.rawValue)"),
                    title: "Remembered",
                    handle: handle))
        }

        do {
            _ = try await service.forceResolve(offline)
            XCTFail("offline resolution must fail")
        } catch {}
        guard case .some(.unverified(let snapshot)) =
            await service.state(for: offline)
        else { return XCTFail("offline must classify as unverified") }
        XCTAssertEqual(snapshot?.title, "Remembered")
        let retainedSnapshot = try await snapshots.snapshot(for: offline)
        XCTAssertNotNil(retainedSnapshot)

        do {
            _ = try await service.forceResolve(gone)
            XCTFail("gone resolution must fail")
        } catch {}
        guard case .some(.stale) = await service.state(for: gone)
        else { return XCTFail("unresolvable must classify as stale") }
        let deletedSnapshot = try await snapshots.snapshot(for: gone)
        XCTAssertNil(deletedSnapshot)
    }

    func testBackgroundResolutionCoalescesReloadAndRefreshRequeues() async throws {
        let ini = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: ini)
        let active = WPActiveObjectTable()
        let counter = SnapshotResolveCounter()
        let classes = WPClassManager(
            handleRegistry: handles,
            activeObjects: active,
            store: ini,
            classNameResolver: { _ in "SnapshotSlowRemote" })
        await classes.register(WPClassDescriptor(
            className: "SnapshotSlowRemote",
            parentClassName: "WPTransient",
            providerID: "org.wps.test.snapshot",
            defaultCapabilities: [.open],
            awaken: { identity, handle in
                await counter.increment()
                try await Task.sleep(nanoseconds: 20_000_000)
                return SnapshotTestObject(
                    uri: identity.uri,
                    title: "Resolved",
                    handle: handle)
            }))
        let abstracts = WPAbstractObjectService(
            store: ini, handleRegistry: handles, classManager: classes)
        let creation = WPObjectCreationService(
            classManager: classes,
            handleRegistry: handles,
            abstractObjects: abstracts,
            providerResolver: { _ in nil })
        let snapshots = WPSnapshotStore(store: ini)
        let service = WPShadowService(
            classManager: classes,
            creation: creation,
            abstractObjects: abstracts,
            snapshots: snapshots)
        let recorder = SnapshotNotificationRecorder()
        await service.setContainerChangeHandler { uris in
            await recorder.record(uris)
        }

        let handle = try await handles.mint(for: .transient(
            uri: ObjectURI("snapshot-test://remote/slow")))
        try await snapshots.capture(
            SnapshotTestObject(
                uri: ObjectURI("snapshot-test://remote/slow"),
                title: "Remembered",
                handle: handle))
        let shadow = WPShadow(
            recordID: "slow-shadow",
            uri: ObjectURI("wps-abstract://slow-shadow"),
            title: "Remembered",
            targetHandle: handle,
            targetState: .pending(snapshot: try await snapshots.snapshot(for: handle)))
        let containerURI = ObjectURI("snapshot-test://container/tag")

        await service.enqueue([shadow], in: containerURI)
        for _ in 0..<100 {
            if case .some(.resolved) = await service.state(for: handle) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .some(.resolved(let target)) = await service.state(for: handle)
        else { return XCTFail("background work must publish a resolved result") }
        XCTAssertEqual(target.title, "Resolved")
        let firstCount = await counter.count
        XCTAssertEqual(firstCount, 1)

        try await Task.sleep(nanoseconds: 300_000_000)
        let notified = await recorder.containers
        XCTAssertTrue(notified.contains(containerURI))

        await service.refresh(in: containerURI)
        for _ in 0..<100 {
            if await counter.count >= 2,
               case .some(.resolved) = await service.state(for: handle)
            {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let refreshedCount = await counter.count
        XCTAssertEqual(refreshedCount, 2)
    }
}
