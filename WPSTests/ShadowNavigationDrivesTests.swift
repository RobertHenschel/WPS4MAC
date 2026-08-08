import Darwin
import XCTest
@testable import WPSKit

private final class DrivesTestHost: ProviderHost, @unchecked Sendable {
    func log(_ level: WPSLogLevel, _ message: String) {}
    func containerContentsChanged(_ uri: ObjectURI) {}
    func beginContainerActivity(
        for uri: ObjectURI, message: String
    ) -> ProviderActivityToken { ProviderActivityToken(containerURI: uri) }
    func updateContainerActivity(_ token: ProviderActivityToken, message: String) {}
    func endContainerActivity(_ token: ProviderActivityToken) {}
    func directoryAvailable() async -> Bool { false }
    func directoryEntries(matching query: String, limit: Int) async -> [DirectoryEntry] { [] }
    func directoryEntry(for lookup: DirectoryLookup) async -> DirectoryEntry? { nil }
    func directoryMatches(
        for candidate: DirectoryCandidate, limit: Int
    ) async -> [DirectoryDuplicateMatch] { [] }
    func addDirectoryEntry(
        _ candidate: DirectoryCandidate, resolution: DirectoryAddResolution
    ) async throws -> DirectoryEntry {
        throw ProviderError.unsupportedOperation("directory")
    }
    func openObject(_ uri: ObjectURI) async {}
    func handle(for identity: WPIdentity) async -> WPHandle { WPHandle(rawValue: 1) }
    func abstractState(for recordID: String) async throws -> WPAbstractStateEnvelope {
        throw WPSRuntimeError.abstractRecordNotFound(recordID)
    }
    func replaceAbstractPayload(for recordID: String, with payload: Data) async throws {}
}

@MainActor
final class ShadowNavigationDrivesTests: XCTestCase {
    private func makeFolderDescriptor() -> WPClassDescriptor {
        WPClassDescriptor(
            className: "org.wps.tests.folder",
            parentClassName: "WPFolder",
            providerID: "org.wps.tests",
            defaultCapabilities: [.open, .container, .shadowable, .properties],
            awaken: { identity, handle in
                guard case .fileSystem(_, let path) = identity else {
                    throw ProviderError.unresolvable(identity.uri)
                }
                let url = URL(filePath: path)
                return WPFolder(
                    fileURL: url,
                    className: "org.wps.tests.folder",
                    providerID: "org.wps.tests",
                    title: url.lastPathComponent,
                    capabilities: [.open, .container, .shadowable, .properties],
                    handle: handle)
            })
    }

    func testNewAndLegacyShadowPayloadsNormalizeWithoutPersistingURI() throws {
        let handle = WPHandle(rawValue: 77)
        let payload = WPShadowPayload(
            targetHandle: handle, titleMode: .followsTarget)
        let encoded = try payload.encoded()
        let decoded = try WPShadowPayload.decode(encoded)
        XCTAssertEqual(decoded.targetHandle, handle)
        XCTAssertEqual(decoded.titleMode, .followsTarget)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("file://"))

        let legacy = try WPShadowProperties(
            title: "Legacy", targetHandle: handle).encoded()
        let normalized = try WPShadowPayload.decode(legacy)
        XCTAssertEqual(normalized.targetHandle, handle)
        XCTAssertEqual(normalized.titleMode, .fixed)
    }

    func testShadowServiceCreatesRelocatesAndRemovesOnlyReference() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-shadow-service-\(UUID().uuidString)")
        let targetURL = root.appendingPathComponent("Target")
        let firstURL = root.appendingPathComponent("First")
        let secondURL = root.appendingPathComponent("Second")
        for url in [targetURL, firstURL, secondURL] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: store)
        let active = WPActiveObjectTable()
        let manager = WPClassManager(
            handleRegistry: handles, activeObjects: active, store: store)
        await manager.register(makeFolderDescriptor())
        await manager.setClassNameResolver { _ in "org.wps.tests.folder" }
        let abstracts = WPAbstractObjectService(
            store: store, handleRegistry: handles, classManager: manager)
        let creation = WPObjectCreationService(
            classManager: manager,
            handleRegistry: handles,
            abstractObjects: abstracts,
            providerResolver: { _ in nil })
        let shadows = WPShadowService(
            classManager: manager, creation: creation, abstractObjects: abstracts)
        // Shadow awaken is offline (29 §4); the shell supplies target state from
        // the resolution service, so wire it exactly as WorkspaceController does.
        await manager.registerBuiltInShellClasses(
            store: store,
            shadowState: { [weak shadows] handle in
                await shadows?.state(for: handle)
            })

        func folder(_ url: URL) -> WPFolder {
            WPFolder(
                fileURL: url, className: "org.wps.tests.folder",
                providerID: "org.wps.tests", title: url.lastPathComponent,
                capabilities: [.open, .container, .shadowable, .properties])
        }
        let target = folder(targetURL)
        let first = folder(firstURL)
        let second = folder(secondURL)
        let shadow = try await shadows.createShadow(of: target, in: first)
        XCTAssertEqual(shadow.target?.uri, target.uri)
        let shadowOfShadow = try await shadows.createShadow(of: shadow, in: second)
        XCTAssertEqual(shadowOfShadow.targetHandle, shadow.targetHandle)
        let firstHandleValue = try await handles.handle(for: .fileSystem(
            bookmark: nil, path: firstURL.path))
        let firstHandle = try XCTUnwrap(firstHandleValue)
        let firstRecord = try await store.abstractRecord(withID: shadow.recordID)
        XCTAssertEqual(firstRecord?.locationHandle, firstHandle)

        let renamed = try await shadows.rename(shadow, to: "Target Alias")
        XCTAssertEqual(renamed.title, "Target Alias")
        let renamedState = try await abstracts.state(for: renamed.recordID)
        let renamedPayload = try WPShadowPayload.decode(renamedState.providerPayload)
        XCTAssertEqual(renamedPayload.titleMode, .fixed)
        let relocated = try await shadows.relocate(renamed, to: second)
        let secondHandleValue = try await handles.handle(for: .fileSystem(
            bookmark: nil, path: secondURL.path))
        let secondHandle = try XCTUnwrap(secondHandleValue)
        let secondRecord = try await store.abstractRecord(withID: relocated.recordID)
        XCTAssertEqual(secondRecord?.locationHandle, secondHandle)

        try await shadows.remove(relocated)
        try await shadows.remove(shadowOfShadow)
        let removedRecord = try await store.abstractRecord(withID: shadow.recordID)
        XCTAssertNil(removedRecord)
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetURL.path))
    }

    func testHomeStyleInstallRunsOnceAndRespectsRemoval() async throws {
        let store = try WPINIStore(inMemory: true)
        let location = try await store.insertHandle(for: .fileSystem(
            bookmark: nil, path: "/tmp/wps-install-location"))
        let target = try await store.insertHandle(for: .fileSystem(
            bookmark: nil, path: "/tmp/wps-install-target"))
        let state = WPAbstractStateEnvelope(
            title: "Home Directory",
            providerPayload: try WPShadowPayload(
                targetHandle: target, titleMode: .fixed).encoded())
        let first = try await store.installAbstractOnce(
            markerKey: "org.wps.tests.install.home",
            recordID: "system-home-directory-shadow-v1",
            className: "WPShadow",
            locationHandle: location,
            state: state)
        guard case .installed = first else { return XCTFail("first install must create") }
        try await store.deleteAbstract(recordID: "system-home-directory-shadow-v1")
        let second = try await store.installAbstractOnce(
            markerKey: "org.wps.tests.install.home",
            recordID: "system-home-directory-shadow-v1",
            className: "WPShadow",
            locationHandle: location,
            state: state)
        guard case .alreadyInstalled(let record, _) = second else {
            return XCTFail("marker must suppress recreation")
        }
        XCTAssertNil(record)

        do {
            _ = try await store.installAbstractOnce(
                markerKey: "org.wps.tests.install.failure",
                recordID: "failed-home-shadow",
                className: "WPShadow",
                locationHandle: WPHandle(rawValue: 999_999),
                state: state)
            XCTFail("invalid location must roll back the install transaction")
        } catch {}
        let failedMarker = try await store.globalState(
            forKey: "org.wps.tests.install.failure")
        let failedRecord = try await store.abstractRecord(withID: "failed-home-shadow")
        XCTAssertNil(failedMarker)
        XCTAssertNil(failedRecord)
    }

    func testCorruptShadowCycleTerminatesAndParentRulesAreSpatial() async throws {
        let store = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: store)
        let active = WPActiveObjectTable()
        let manager = WPClassManager(
            handleRegistry: handles, activeObjects: active, store: store)
        let handleA = try await handles.mint(for: .abstract(recordID: "a"))
        let handleB = try await handles.mint(for: .abstract(recordID: "b"))
        let stateA = WPAbstractStateEnvelope(
            title: "A", providerPayload: try WPShadowPayload(targetHandle: handleB).encoded())
        let stateB = WPAbstractStateEnvelope(
            title: "B", providerPayload: try WPShadowPayload(targetHandle: handleA).encoded())
        try await store.saveAbstractRecord(WPAbstractRecord(
            recordID: "a", className: "WPShadow", locationHandle: nil,
            properties: try stateA.encoded()))
        try await store.saveAbstractRecord(WPAbstractRecord(
            recordID: "b", className: "WPShadow", locationHandle: nil,
            properties: try stateB.encoded()))
        do {
            _ = try await manager.resolveUltimateTarget(handleA)
            XCTFail("cycle must fail")
        } catch WPSRuntimeError.shadowCycle {}

        let ordinary = WPFolder(
            fileURL: URL(filePath: "/tmp/Parent/Child"), className: "folder",
            providerID: "tests", title: "Child", capabilities: [.container])
        let root = WPRootFolder(
            fileURL: URL(filePath: "/"), className: "root", providerID: "tests",
            title: "Root", capabilities: [.container])
        let desktop = WPDesktop(
            fileURL: URL(filePath: "/tmp/Desktop"), className: "desktop",
            providerID: "tests", title: "Desktop", capabilities: [.container])
        let drives = WPDrives(
            fileURL: URL(filePath: "/tmp/Desktop/Drives"), className: "drives",
            providerID: "tests", title: "Drives", capabilities: [.container])
        XCTAssertEqual(ordinary.parentURI, ObjectURI(fileURL: URL(filePath: "/tmp/Parent")))
        XCTAssertNil(root.parentURI)
        XCTAssertNil(desktop.parentURI)
        XCTAssertEqual(drives.parentURI, desktop.uri)
    }

    /// Every plugin must report the *same* version as the kit — the loader
    /// refuses any bundle that does not (ADR-0062). Asserted against the kit
    /// constant rather than a literal: the invariant is lockstep, not a
    /// particular number, and pinning the number only guaranteed this test
    /// broke on every legitimate bump (it did, at 5, 6, and 7).
    func testProviderAPIIsAtomicAcrossPlugins() {
        // FileSystem is the only plugin in this build; the invariant is the
        // same one every additional provider would have to satisfy.
        XCTAssertEqual(FileSystemPlugin.apiVersion, WPSKitInfo.apiVersion)
    }

    func testDrivesUnionDeduplicatesMountedRootsAndBrowsableRuleIncludesUnknown() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-drives-union-\(UUID().uuidString)")
        let drivesURL = root.appendingPathComponent("Drives")
        let physicalURL = drivesURL.appendingPathComponent("Physical")
        let mountedURL = root.appendingPathComponent("Mounted Fixture")
        for url in [physicalURL, mountedURL] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = FileSystemObjectProvider(
            host: DrivesTestHost(),
            mountedVolumeSource: { [mountedURL] in [mountedURL, mountedURL] })
        let drives = FSDrivesFolder(url: drivesURL, title: "Drives")
        let children = try await provider.children(of: drives)
        XCTAssertEqual(children.filter { $0.uri == ObjectURI(fileURL: physicalURL) }.count, 1)
        XCTAssertEqual(children.filter { $0.uri == ObjectURI(fileURL: mountedURL) }.count, 1)
        XCTAssertTrue(children.first { $0.uri == ObjectURI(fileURL: mountedURL) } is FSVolume)
        XCTAssertFalse(FileSystemObjectProvider.shouldIncludeMountedVolume(isBrowsable: false))
        XCTAssertTrue(FileSystemObjectProvider.shouldIncludeMountedVolume(isBrowsable: true))
        XCTAssertTrue(FileSystemObjectProvider.shouldIncludeMountedVolume(isBrowsable: nil))
    }

    func testVolumeObserverReferenceCountsWithoutDuplicateRegistration() async {
        let observer = FileSystemVolumeObserver()
        let uri = ObjectURI("file:///tmp/Drives")
        await observer.beginObserving(uri: uri) { _ in }
        await observer.beginObserving(uri: uri) { _ in }
        let firstCount = await observer.referenceCount(for: uri)
        XCTAssertEqual(firstCount, 2)
        await observer.endObserving(uri: uri)
        let secondCount = await observer.referenceCount(for: uri)
        XCTAssertEqual(secondCount, 1)
        await observer.endObserving(uri: uri)
        let finalCount = await observer.referenceCount(for: uri)
        XCTAssertEqual(finalCount, 0)
    }

    func testReadOnlyXattrRefusalKeepsRegistryBookmarkHandle() async throws {
        let store = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: store)
        let active = WPActiveObjectTable()
        let manager = WPClassManager(handleRegistry: handles, activeObjects: active)
        let abstracts = WPAbstractObjectService(
            store: store, handleRegistry: handles, classManager: manager)
        let creation = WPObjectCreationService(
            classManager: manager,
            handleRegistry: handles,
            abstractObjects: abstracts,
            providerResolver: { _ in nil },
            filesystemHandleWriter: { _, _ in
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS))
            })
        let volume = WPRootFolder(
            fileURL: URL(filePath: "/Volumes/Read Only Fixture"),
            className: "org.wps.fs.volume",
            providerID: "tests",
            title: "Read Only Fixture",
            capabilities: [.open, .container, .shadowable])
        let handle = try await creation.ensureHandle(for: volume)
        let identity = try await handles.identity(of: handle)
        XCTAssertEqual(identity?.uri, volume.uri)
    }
}
