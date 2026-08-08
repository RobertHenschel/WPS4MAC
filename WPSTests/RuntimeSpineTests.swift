import XCTest
@testable import WPSKit

private final class StubObject: WPTransient, @unchecked Sendable {}

private final class NativeTestFile: WPDataFile, @unchecked Sendable {}
private final class ReclassifiedTestFile: WPDataFile, @unchecked Sendable {}
private final class NativeTestFolder: WPFolder, @unchecked Sendable {}

private final class ReclassFixtureProvider: ObjectProvider, @unchecked Sendable {
    static let nativeFileClass = "org.wps.tests.native-file"
    static let nativeFolderClass = "org.wps.tests.native-folder"
    static let foreignFileClass = "org.wps.tests.reclassified-file"

    let providerID = "org.wps.tests.reclass-fixture"
    let uriSchemes = ["file"]
    let providerDisplayName = "Reclass Fixture"

    func providerClasses() -> [WPClassDescriptor] {
        [WPClassDescriptor(
            className: Self.foreignFileClass,
            parentClassName: "WPDataFile",
            providerID: providerID,
            defaultCapabilities: [.open, .properties],
            awaken: { identity, handle in
                guard case .fileSystem(_, let path) = identity else {
                    throw ProviderError.unresolvable(identity.uri)
                }
                let url = URL(filePath: path)
                return ReclassifiedTestFile(
                    fileURL: url,
                    className: Self.foreignFileClass,
                    providerID: "org.wps.tests.foreign-class-owner",
                    title: url.deletingPathExtension().lastPathComponent,
                    capabilities: [.open, .properties],
                    handle: handle)
            })]
    }

    func awaken(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject {
        guard case .fileSystem(_, let path) = identity else {
            throw ProviderError.unresolvable(identity.uri)
        }
        return nativeObject(at: URL(filePath: path), handle: handle)
    }

    func resolve(_ uri: ObjectURI) async throws -> WPObject {
        guard let url = uri.fileURL else { throw ProviderError.unresolvable(uri) }
        return nativeObject(at: url, handle: nil)
    }

    func children(of container: WPObject & WPContainer) async throws -> [WPObject] {
        guard let folder = container as? WPFileSystem else {
            throw ProviderError.notAContainer(container.uri)
        }
        return try FileManager.default.contentsOfDirectory(
            at: folder.fileURL,
            includingPropertiesForKeys: [.isDirectoryKey])
            .map { nativeObject(at: $0, handle: nil) }
            .sorted { $0.title < $1.title }
    }

    func open(_ object: WPObject) async throws -> OpenBehavior { .notebook }

    private func nativeObject(at url: URL, handle: WPHandle?) -> WPObject {
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        if isDirectory {
            return NativeTestFolder(
                fileURL: url,
                className: Self.nativeFolderClass,
                providerID: providerID,
                title: url.lastPathComponent,
                capabilities: [.open, .container],
                handle: handle)
        }
        return NativeTestFile(
            fileURL: url,
            className: Self.nativeFileClass,
            providerID: providerID,
            title: url.lastPathComponent,
            capabilities: [.open],
            handle: handle)
    }
}

@MainActor
final class RuntimeSpineTests: XCTestCase {
    func testFilesystemClassInfoReclassesEnumerationAndResolveAndPersistsOneHandle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-reclass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let taggedURL = root.appendingPathComponent("Tagged.person")
        let plainURL = root.appendingPathComponent("Plain.txt")
        try Data("{}".utf8).write(to: taggedURL)
        try Data("plain".utf8).write(to: plainURL)
        try ExtendedAttributeStore.write(
            ClassInfoEA(className: ReclassFixtureProvider.foreignFileClass),
            at: taggedURL)

        let store = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: store)
        let active = WPActiveObjectTable()
        let manager = WPClassManager(handleRegistry: handles, activeObjects: active)
        let provider = ReclassFixtureProvider()
        for descriptor in provider.providerClasses() { await manager.register(descriptor) }
        let runtime = WPSRuntime(
            store: store,
            handleRegistry: handles,
            classManager: manager,
            activeObjects: active,
            uriProviderResolver: { _ in provider },
            objectProviderResolver: { _ in provider })
        let resolvedFolder = try await provider.resolve(ObjectURI(fileURL: root))
        let folder = try XCTUnwrap(resolvedFolder as? NativeTestFolder)

        let listed = try await runtime.contents(of: folder)
        let tagged = try XCTUnwrap(listed.first { $0.uri == ObjectURI(fileURL: taggedURL) })
        let plain = try XCTUnwrap(listed.first { $0.uri == ObjectURI(fileURL: plainURL) })
        XCTAssertTrue(tagged is ReclassifiedTestFile)
        XCTAssertTrue(plain is NativeTestFile)
        XCTAssertEqual(tagged.className, ReclassFixtureProvider.foreignFileClass)
        let firstHandle = try XCTUnwrap(tagged.handle)
        XCTAssertEqual(
            try ExtendedAttributeStore.classInfo(at: taggedURL).handle,
            firstHandle.rawValue)

        let resolved = try await runtime.resolve(ObjectURI(fileURL: taggedURL))
        XCTAssertTrue(resolved is ReclassifiedTestFile)
        XCTAssertTrue(resolved === tagged)
        XCTAssertEqual(resolved.handle, firstHandle)
        let reminted = try await handles.mint(for: .fileSystem(
            bookmark: Data([9]), path: taggedURL.path))
        XCTAssertEqual(reminted, firstHandle)
        XCTAssertNil(try ExtendedAttributeStore.classInfo(at: plainURL).handle)
    }

    func testAbstractStoreLifecycleIsAtomicAndPreservesIdentityAcrossReopen() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-abstract-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("registry/wps-registry.sqlite")
        let destinationURL = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(
            at: destinationURL, withIntermediateDirectories: true)

        var recordID: String!
        var objectHandle: WPHandle!
        do {
            let store = try WPINIStore(databaseURL: databaseURL)
            let destinationHandle = try await store.insertHandle(for: .fileSystem(
                bookmark: nil, path: destinationURL.path))
            let baselineHandles = try await store.handleCount()
            let originalPayload = Data("provider-v1".utf8)
            let created = try await store.createAbstract(
                className: "org.wps.tests.abstract",
                locationHandle: destinationHandle,
                state: WPAbstractStateEnvelope(
                    title: "Original",
                    providerPayload: originalPayload))
            recordID = created.record.recordID
            objectHandle = created.handle

            let createdRecordCount = try await store.abstractRecordCount()
            let createdHandleCount = try await store.handleCount()
            let persistedHandle = try await store.handle(
                for: .abstract(recordID: recordID))
            XCTAssertEqual(createdRecordCount, 1)
            XCTAssertEqual(createdHandleCount, baselineHandles + 1)
            XCTAssertEqual(persistedHandle, objectHandle)
            XCTAssertTrue(
                try FileManager.default.contentsOfDirectory(atPath: destinationURL.path).isEmpty,
                "durable abstracts must not create files or sidecars in their folder")

            let storedState = try await store.abstractState(withID: recordID)
            var state = try XCTUnwrap(storedState)
            state.title = "Renamed"
            state.style = [.template]
            state.providerPayload = Data("provider-v2".utf8)
            try await store.updateAbstractState(recordID: recordID, state: state)
            try await store.relocateAbstract(recordID: recordID, to: nil)

            let storedUpdated = try await store.abstractRecord(withID: recordID)
            let updated = try XCTUnwrap(storedUpdated)
            let handleAfterUpdate = try await store.handle(
                for: .abstract(recordID: recordID))
            XCTAssertNil(updated.locationHandle)
            XCTAssertEqual(handleAfterUpdate, objectHandle)
            await store.close()
        }

        do {
            let reopened = try WPINIStore(databaseURL: databaseURL)
            let reopenedRecord = try await reopened.abstractRecord(withID: recordID)
            let reopenedState = try await reopened.abstractState(withID: recordID)
            let reopenedHandle = try await reopened.handle(
                for: .abstract(recordID: recordID))
            let record = try XCTUnwrap(reopenedRecord)
            let state = try XCTUnwrap(reopenedState)
            XCTAssertEqual(record.recordID, recordID)
            XCTAssertEqual(record.className, "org.wps.tests.abstract")
            XCTAssertEqual(record.locationHandle, nil)
            XCTAssertEqual(state.title, "Renamed")
            XCTAssertEqual(state.style, [.template])
            XCTAssertEqual(state.providerPayload, Data("provider-v2".utf8))
            XCTAssertEqual(reopenedHandle, objectHandle)
            XCTAssertEqual(WPIdentity.abstract(recordID: recordID).uri,
                           ObjectURI("wps://abstract/\(recordID!)"))

            try await reopened.deleteAbstract(recordID: recordID)
            let deletedRecordCount = try await reopened.abstractRecordCount()
            let deletedHandle = try await reopened.handle(
                for: .abstract(recordID: recordID))
            XCTAssertEqual(deletedRecordCount, 0)
            XCTAssertNil(deletedHandle)
            await reopened.close()
        }
    }

    func testAbstractCreateRollsBackHandleWhenLocationIsInvalid() async throws {
        let store = try WPINIStore(inMemory: true)
        let invalidLocation = WPHandle(rawValue: 9_999)

        do {
            _ = try await store.createAbstract(
                className: "org.wps.tests.abstract",
                locationHandle: invalidLocation,
                state: WPAbstractStateEnvelope(title: "Must Roll Back"))
            XCTFail("creation with a missing location handle must fail")
        } catch {
            // The foreign-key failure is the intended pre-commit failure.
        }

        let recordCount = try await store.abstractRecordCount()
        let handleCount = try await store.handleCount()
        XCTAssertEqual(recordCount, 0)
        XCTAssertEqual(handleCount, 0)
    }

    func testLegacyRawShadowPropertiesRemainReadableWithoutRewrite() async throws {
        let store = try WPINIStore(inMemory: true)
        let target = WPHandle(rawValue: 42)
        let raw = try WPShadowProperties(title: "Legacy Shadow", targetHandle: target).encoded()
        let record = WPAbstractRecord(
            recordID: "legacy-shadow",
            className: "WPShadow",
            locationHandle: nil,
            properties: raw)
        try await store.saveAbstractRecord(record)

        let storedState = try await store.abstractState(withID: record.recordID)
        let storedRecord = try await store.abstractRecord(withID: record.recordID)
        let state = try XCTUnwrap(storedState)
        XCTAssertEqual(state.title, "Legacy Shadow")
        XCTAssertEqual(state.providerPayload, raw)
        XCTAssertEqual(
            storedRecord?.properties, raw,
            "compatibility decoding must not rewrite state during a read")
    }

    func testAwakenByHandleAndIdentityReturnsURIIdentitySingleton() async throws {
        let store = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: store)
        let activeObjects = WPActiveObjectTable()
        let className = "org.wps.tests.stub"
        let manager = WPClassManager(
            handleRegistry: handles,
            activeObjects: activeObjects,
            classNameResolver: { _ in className })

        await manager.register(WPClassDescriptor(
            className: className,
            parentClassName: "WPTransient",
            providerID: "org.wps.tests",
            defaultCapabilities: [.open],
            awaken: { identity, handle in
                StubObject(
                    uri: identity.uri,
                    className: className,
                    providerID: "org.wps.tests",
                    title: "Stub",
                    capabilities: [.open],
                    handle: handle)
            }))

        let identity = WPIdentity.transient(uri: ObjectURI("stub://object/1"))
        let handle = try await handles.mint(for: identity)
        let duplicateMint = try await handles.mint(for: identity)
        XCTAssertEqual(handle, duplicateMint, "mint(for:) must be idempotent")

        try await handles.bindWellKnown(.desktop, to: handle)
        let wellKnown = try await handles.handle(forWellKnown: .desktop)
        XCTAssertEqual(wellKnown, handle)

        let fromHandle = try await manager.awaken(handle)
        let fromIdentity = try await manager.awaken(
            identity: identity, className: className, handle: handle)

        XCTAssertTrue(fromHandle === fromIdentity)
        XCTAssertEqual(fromHandle.uri, identity.uri)
        XCTAssertEqual(fromHandle.handle, handle)
        let activeCount = activeObjects.allObjects.count
        XCTAssertEqual(activeCount, 1)
    }

    /// Bug fix (ADR-0008): a filesystem identity's per-launch bookmark bytes must
    /// not defeat `mint` idempotency — the same path reuses one handle.
    func testFileSystemMintIsIdempotentAcrossDifferingBookmarks() async throws {
        let store = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: store)
        let path = "/tmp/wps-tests/desktop"

        let first = try await handles.mint(for: .fileSystem(bookmark: Data([1, 2, 3]), path: path))
        let second = try await handles.mint(
            for: .fileSystem(bookmark: Data([9, 9, 9, 9]), path: path))
        XCTAssertEqual(first, second, "same path, different bookmark must reuse the handle")

        let other = try await handles.mint(
            for: .fileSystem(bookmark: nil, path: "/tmp/wps-tests/other"))
        XCTAssertNotEqual(first, other, "a different path must mint a distinct handle")
    }

    /// Bug fix (ADR-0008): the built-in `org.wps.shell` `WPShadow` class is
    /// registered, so the `contents(of:)` union can awaken a located abstract
    /// instead of throwing `unknownClass`.
    func testBuiltInShadowClassAwakensLocatedAbstract() async throws {
        let store = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: store)
        let activeObjects = WPActiveObjectTable()
        let manager = WPClassManager(handleRegistry: handles, activeObjects: activeObjects)
        await manager.registerBuiltInShellClasses(store: store)

        let target = try await handles.mint(for: .transient(uri: ObjectURI("stub://target/1")))
        let container = try await handles.mint(
            for: .fileSystem(bookmark: nil, path: "/tmp/wps-tests/folder"))

        let recordID = "shadow-1"
        let properties = try WPShadowProperties(title: "My Shadow", targetHandle: target).encoded()
        try await store.saveAbstractRecord(WPAbstractRecord(
            recordID: recordID,
            className: "WPShadow",
            locationHandle: container,
            properties: properties))

        let locatedCount = try await store.abstractRecords(locatedIn: container).count
        XCTAssertEqual(locatedCount, 1)

        let identity = WPIdentity.abstract(recordID: recordID)
        let handle = try await handles.mint(for: identity)
        let awakened = try await manager.awaken(
            identity: identity, className: "WPShadow", handle: handle)

        let shadow = try XCTUnwrap(awakened as? WPShadow)
        XCTAssertEqual(shadow.title, "My Shadow")
        XCTAssertEqual(shadow.targetHandle, target)
        XCTAssertEqual(shadow.className, "WPShadow")
        XCTAssertEqual(shadow.uri, identity.uri)
    }
}
