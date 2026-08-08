import Foundation
import XCTest
@testable import WPSKit

private enum TestClassName {
    static let leaf = "org.wps.tests.abstract-leaf"
    static let container = "org.wps.tests.abstract-container"
    static let transientLeaf = "org.wps.tests.transient-leaf"
    static let transientFolder = "org.wps.tests.transient-folder"
    /// A template-flagged class whose `createObject` returns
    /// `.handled` — the IMAP "New Mail" contract (apiVersion 5, ADR-0062).
    static let handled = "org.wps.tests.handled-template"
}

private final class TestAbstractLeaf: WPAbstract, @unchecked Sendable {}
private final class TestAbstractContainer: WPAbstractFolder, @unchecked Sendable {}
private final class TestTransientLeaf: WPTransient, @unchecked Sendable {}
private final class TestTransientContainer: WPTransientFolder, @unchecked Sendable {}

private actor TestLifecycleRecorder {
    var rejectDestroy = false
    var cleanupRecordIDs: [String] = []

    func setRejectDestroy(_ reject: Bool) { rejectDestroy = reject }
    func preflight() throws {
        if rejectDestroy { throw ProviderError.operationFailed("test preflight rejected") }
    }
    func cleaned(_ recordID: String) { cleanupRecordIDs.append(recordID) }
}

private final class TestProviderHost: ProviderHost, @unchecked Sendable {
    let handles: WPHandleRegistry
    let abstractObjects: WPAbstractObjectService

    init(handles: WPHandleRegistry, abstractObjects: WPAbstractObjectService) {
        self.handles = handles
        self.abstractObjects = abstractObjects
    }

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
    func handle(for identity: WPIdentity) async -> WPHandle {
        do { return try await handles.mint(for: identity) }
        catch { preconditionFailure("test handle failure: \(error)") }
    }
    func abstractState(for recordID: String) async throws -> WPAbstractStateEnvelope {
        try await abstractObjects.state(for: recordID)
    }
    func replaceAbstractPayload(for recordID: String, with payload: Data) async throws {
        _ = try await abstractObjects.replacePayload(recordID: recordID, with: payload)
    }
}

private final class TestProductProvider: ObjectProvider, @unchecked Sendable {
    let providerID = "org.wps.tests.product-provider"
    let uriSchemes = ["wpstest"]
    let providerDisplayName = "Test Product Provider"
    let host: TestProviderHost
    let lifecycle: TestLifecycleRecorder

    init(host: TestProviderHost, lifecycle: TestLifecycleRecorder) {
        self.host = host
        self.lifecycle = lifecycle
    }

    func providerClasses() -> [WPClassDescriptor] {
        [
            WPClassDescriptor(
                className: TestClassName.leaf,
                parentClassName: "WPAbstract",
                providerID: providerID,
                defaultCapabilities: [.open, .properties, .rename, .delete],
                defaultTemplates: [WPDefaultAbstractTemplate(
                    installationID: "default-leaf",
                    title: "New Test Leaf",
                    providerPayload: Data("template-payload".utf8))],
                awaken: { [self] identity, handle in
                    try await awaken(identity, as: TestClassName.leaf, handle: handle)
                }),
            WPClassDescriptor(
                className: TestClassName.container,
                parentClassName: "WPAbstractFolder",
                providerID: providerID,
                defaultCapabilities: [.open, .container, .properties],
                awaken: { [self] identity, handle in
                    try await awaken(identity, as: TestClassName.container, handle: handle)
                }),
            WPClassDescriptor(
                className: TestClassName.transientLeaf,
                parentClassName: "WPTransient",
                providerID: providerID,
                defaultCapabilities: [.open, .properties],
                awaken: { [self] identity, handle in
                    try await awaken(identity, as: TestClassName.transientLeaf, handle: handle)
                }),
            WPClassDescriptor(
                className: TestClassName.transientFolder,
                parentClassName: "WPTransientFolder",
                providerID: providerID,
                defaultCapabilities: [.open, .container, .properties],
                awaken: { [self] identity, handle in
                    try await awaken(identity, as: TestClassName.transientFolder, handle: handle)
                }),
            WPClassDescriptor(
                className: TestClassName.handled,
                parentClassName: "WPAbstract",
                providerID: providerID,
                defaultCapabilities: [.template],
                awaken: { [self] identity, handle in
                    try await awaken(identity, as: TestClassName.handled, handle: handle)
                }),
        ]
    }

    func awaken(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject {
        switch identity {
        case .abstract:
            return try await awaken(identity, as: TestClassName.leaf, handle: handle)
        case .transient(let uri):
            let className = uri.rawValue.contains("folder")
                ? TestClassName.transientFolder : TestClassName.transientLeaf
            return try await awaken(identity, as: className, handle: handle)
        case .fileSystem:
            throw ProviderError.unresolvable(identity.uri)
        }
    }

    private func awaken(
        _ identity: WPIdentity,
        as className: String,
        handle: WPHandle?
    ) async throws -> WPObject {
        switch identity {
        case .abstract(let recordID):
            let state = try await host.abstractState(for: recordID)
            var capabilities: ObjectCapabilities = className == TestClassName.container
                ? [.open, .container, .properties]
                : [.open, .properties, .rename, .delete]
            if className == TestClassName.handled { capabilities = [.template] }
            if state.style.contains(.template) { capabilities.insert(.template) }
            if className == TestClassName.container {
                return TestAbstractContainer(
                    recordID: recordID,
                    uri: identity.uri,
                    className: className,
                    providerID: providerID,
                    title: state.title,
                    capabilities: capabilities,
                    handle: handle,
                    abstractStyle: state.style,
                    containerPresentation: state.containerPresentation)
            }
            return TestAbstractLeaf(
                recordID: recordID,
                uri: identity.uri,
                className: className,
                providerID: providerID,
                title: state.title,
                capabilities: capabilities,
                handle: handle,
                abstractStyle: state.style,
                containerPresentation: state.containerPresentation)
        case .transient(let uri):
            if className == TestClassName.transientFolder {
                return TestTransientContainer(
                    uri: uri,
                    className: className,
                    providerID: providerID,
                    title: "Transient Folder",
                    capabilities: [.open, .container, .properties],
                    handle: handle)
            }
            return TestTransientLeaf(
                uri: uri,
                className: className,
                providerID: providerID,
                title: "Transient Leaf",
                capabilities: [.open, .properties],
                handle: handle)
        case .fileSystem:
            throw ProviderError.unresolvable(identity.uri)
        }
    }

    func children(of container: WPObject & WPContainer) async throws -> [WPObject] {
        [
            TestTransientLeaf(
                uri: ObjectURI("wpstest://leaf/\(container.uri.rawValue.hashValue)"),
                className: TestClassName.transientLeaf,
                providerID: providerID,
                title: "Native Transient Child",
                capabilities: [.open, .properties]),
        ]
    }

    func open(_ object: WPObject) async throws -> OpenBehavior {
        object is any WPContainer ? .container : .notebook
    }

    func createObject(_ request: WPObjectCreationRequest) async throws
        -> WPObjectCreationResult
    {
        // A template class that fully handles the gesture itself and produces no
        // placeable object — the IMAP "New Mail" contract (apiVersion 5).
        if request.className == TestClassName.handled { return .handled }
        guard request.className == TestClassName.leaf,
              let template = request.template as? TestAbstractLeaf
        else { throw ProviderError.unsupportedOperation("test creation") }
        let state = try await host.abstractState(for: template.recordID)
        return .abstract(WPAbstractDraft(
            title: request.proposedName ?? state.title,
            providerPayload: state.providerPayload))
    }

    func dropProposal(
        for source: WPObject, into container: WPObject & WPContainer
    ) async -> DropOperation {
        source.className == TestClassName.leaf && source.capabilities.contains(.template)
            ? .createFromTemplate : .notAllowed
    }

    func cloneAbstractPayload(
        _ payload: Data, forClass className: String
    ) async throws -> Data { payload + Data("-copy".utf8) }

    func preflightDestroyAbstract(
        recordID: String, className: String, payload: Data
    ) async throws { try await lifecycle.preflight() }

    func cleanupDestroyedAbstract(
        recordID: String, className: String, payload: Data
    ) async throws { await lifecycle.cleaned(recordID) }
}

@MainActor
final class AbstractInfrastructureTests: XCTestCase {
    private struct Harness {
        let store: WPINIStore
        let handles: WPHandleRegistry
        let active: WPActiveObjectTable
        let classes: WPClassManager
        let abstracts: WPAbstractObjectService
        let host: TestProviderHost
        let provider: TestProductProvider
        let lifecycle: TestLifecycleRecorder
        let runtime: WPSRuntime
        let creation: WPObjectCreationService
    }

    private func harness(store: WPINIStore) async -> Harness {
        let handles = WPHandleRegistry(store: store)
        let active = WPActiveObjectTable()
        let classes = WPClassManager(
            handleRegistry: handles, activeObjects: active, store: store)
        let abstracts = WPAbstractObjectService(
            store: store, handleRegistry: handles, classManager: classes)
        let lifecycle = TestLifecycleRecorder()
        let host = TestProviderHost(handles: handles, abstractObjects: abstracts)
        let provider = TestProductProvider(host: host, lifecycle: lifecycle)
        for descriptor in provider.providerClasses() {
            await classes.register(descriptor)
        }
        let runtime = WPSRuntime(
            store: store,
            handleRegistry: handles,
            classManager: classes,
            activeObjects: active,
            uriProviderResolver: { _ in provider },
            objectProviderResolver: { _ in provider })
        let creation = WPObjectCreationService(
            classManager: classes,
            handleRegistry: handles,
            abstractObjects: abstracts,
            providerResolver: { id in id == provider.providerID ? provider : nil })
        return Harness(
            store: store, handles: handles, active: active, classes: classes,
            abstracts: abstracts, host: host, provider: provider, lifecycle: lifecycle,
            runtime: runtime, creation: creation)
    }

    func testLifecycleUnionRefreshUnavailableAndDestroyContract() async throws {
        let harness = await harness(store: try WPINIStore(inMemory: true))
        let containerHandle = try await harness.handles.mint(for: .transient(
            uri: ObjectURI("wpstest://folder/native")))
        let container = TestTransientContainer(
            uri: ObjectURI("wpstest://folder/native"),
            className: TestClassName.transientFolder,
            providerID: harness.provider.providerID,
            title: "Container",
            capabilities: [.open, .container, .properties],
            handle: containerHandle)
        let created = try await harness.abstracts.create(
            className: TestClassName.leaf,
            locationHandle: containerHandle,
            state: WPAbstractStateEnvelope(
                title: "Leaf", providerPayload: Data("v1".utf8)))
        let abstract = try XCTUnwrap(created as? TestAbstractLeaf)
        let handle = try XCTUnwrap(abstract.handle)

        let firstContents = try await harness.runtime.contents(of: container)
        let secondContents = try await harness.runtime.contents(of: container)
        XCTAssertEqual(firstContents.count, 2)
        XCTAssertEqual(Set(firstContents.map(\.uri)).count, 2)
        let firstAbstract = try XCTUnwrap(firstContents.first { $0.uri == abstract.uri })
        let secondAbstract = try XCTUnwrap(secondContents.first { $0.uri == abstract.uri })
        XCTAssertTrue(firstAbstract === secondAbstract)
        XCTAssertEqual(firstAbstract.handle, handle)

        let oldSnapshot = firstAbstract
        let replaced = try await harness.abstracts.replacePayload(
            recordID: abstract.recordID, with: Data("v2".utf8))
        XCTAssertFalse(oldSnapshot === replaced)
        XCTAssertEqual(replaced.uri, oldSnapshot.uri)
        XCTAssertEqual(replaced.handle, oldSnapshot.handle)
        let renamed = try await harness.abstracts.rename(
            recordID: abstract.recordID, to: "Renamed")
        XCTAssertEqual(renamed.title, "Renamed")
        XCTAssertEqual(renamed.uri, abstract.uri)

        let relocatedHandle = try await harness.handles.mint(for: .transient(
            uri: ObjectURI("wpstest://folder/relocated")))
        _ = try await harness.abstracts.relocate(
            recordID: abstract.recordID, to: relocatedHandle)
        let relocatedRecord = try await harness.store.abstractRecord(
            withID: abstract.recordID)
        XCTAssertEqual(relocatedRecord?.locationHandle, relocatedHandle)
        let copiedObject = try await harness.abstracts.copy(
            recordID: abstract.recordID,
            to: containerHandle,
            clonePayload: { payload in
                try await harness.provider.cloneAbstractPayload(
                    payload, forClass: TestClassName.leaf)
            })
        let copied = try XCTUnwrap(copiedObject as? TestAbstractLeaf)
        XCTAssertNotEqual(copied.recordID, abstract.recordID)
        XCTAssertNotEqual(copied.handle, abstract.handle)
        let copiedState = try await harness.abstracts.state(for: copied.recordID)
        XCTAssertEqual(copiedState.providerPayload, Data("v2-copy".utf8))

        await harness.classes.makeDormant(abstract.uri)
        let reawakened = try await harness.classes.awaken(handle)
        XCTAssertEqual(reawakened.title, "Renamed")
        let reawakenedState = try await harness.abstracts.state(for: abstract.recordID)
        XCTAssertEqual(reawakenedState.providerPayload, Data("v2".utf8))

        await harness.classes.unregister(className: TestClassName.leaf)
        let unavailable = try await harness.classes.awaken(handle)
        XCTAssertTrue(unavailable is WPUnavailableAbstract)
        XCTAssertEqual(unavailable.uri, abstract.uri)
        XCTAssertEqual(unavailable.handle, handle)
        let preservedUnavailableRecord = try await harness.store.abstractRecord(
            withID: abstract.recordID)
        XCTAssertNotNil(preservedUnavailableRecord)

        for descriptor in harness.provider.providerClasses()
        where descriptor.className == TestClassName.leaf {
            await harness.classes.register(descriptor)
        }
        let restored = try await harness.classes.awaken(handle)
        XCTAssertTrue(restored is TestAbstractLeaf)
        XCTAssertEqual(restored.title, "Renamed")

        await harness.lifecycle.setRejectDestroy(true)
        do {
            try await harness.abstracts.destroy(
                recordID: abstract.recordID,
                preflight: { className, payload in
                    try await harness.provider.preflightDestroyAbstract(
                        recordID: abstract.recordID, className: className, payload: payload)
                },
                cleanup: { _, _ in })
            XCTFail("destroy preflight should reject")
        } catch {}
        let recordAfterFailedPreflight = try await harness.store.abstractRecord(
            withID: abstract.recordID)
        let handleAfterFailedPreflight = try await harness.handles.handle(
            for: .abstract(recordID: abstract.recordID))
        XCTAssertNotNil(recordAfterFailedPreflight)
        XCTAssertEqual(handleAfterFailedPreflight, handle)

        await harness.lifecycle.setRejectDestroy(false)
        try await harness.abstracts.destroy(
            recordID: abstract.recordID,
            preflight: { className, payload in
                try await harness.provider.preflightDestroyAbstract(
                    recordID: abstract.recordID, className: className, payload: payload)
            },
            cleanup: { className, payload in
                try await harness.provider.cleanupDestroyedAbstract(
                    recordID: abstract.recordID, className: className, payload: payload)
            })
        let recordAfterDestroy = try await harness.store.abstractRecord(
            withID: abstract.recordID)
        let handleAfterDestroy = try await harness.handles.handle(
            for: .abstract(recordID: abstract.recordID))
        let cleanupRecordIDs = await harness.lifecycle.cleanupRecordIDs
        XCTAssertNil(recordAfterDestroy)
        XCTAssertNil(handleAfterDestroy)
        XCTAssertEqual(cleanupRecordIDs, [abstract.recordID])
    }

    func testDefaultTemplateInstallsOnceAndCreationRoutesToProductProvider() async throws {
        let harness = await harness(store: try WPINIStore(inMemory: true))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-template-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let templatesURL = root.appendingPathComponent("Templates")
        let destinationURL = root.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: templatesURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        let templatesHandle = try await harness.handles.mint(for: .fileSystem(
            bookmark: nil, path: templatesURL.path))

        try await harness.abstracts.ensureDefaultTemplates(
            from: harness.provider.providerClasses(), in: templatesHandle)
        try await harness.abstracts.ensureDefaultTemplates(
            from: harness.provider.providerClasses(), in: templatesHandle)
        let installedCount = try await harness.store.abstractRecordCount()
        XCTAssertEqual(installedCount, 1)
        let records = try await harness.store.abstractRecords(locatedIn: templatesHandle)
        let templateRecord = try XCTUnwrap(records.first)
        let storedTemplateHandle = try await harness.handles.handle(
            for: .abstract(recordID: templateRecord.recordID))
        let templateHandle = try XCTUnwrap(storedTemplateHandle)
        let template = try await harness.classes.awaken(templateHandle)
        XCTAssertTrue(template.capabilities.contains(.template))

        let destination = WPFolder(
            fileURL: destinationURL,
            className: "org.wps.tests.destination",
            providerID: "org.wps.tests.destination-provider",
            title: "Destination",
            capabilities: [.open, .container, .properties])
        let created = try await harness.creation.create(
            from: template, in: destination, proposedName: "Created Leaf")
        let productAbstract = try XCTUnwrap(created as? TestAbstractLeaf)
        XCTAssertNotEqual(productAbstract.recordID, templateRecord.recordID)
        XCTAssertFalse(productAbstract.capabilities.contains(.template))
        XCTAssertEqual(productAbstract.title, "Created Leaf")
        let productState = try await harness.abstracts.state(for: productAbstract.recordID)
        let productCount = try await harness.store.abstractRecordCount()
        XCTAssertEqual(productState.providerPayload, Data("template-payload".utf8))
        XCTAssertEqual(productCount, 2)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(
            atPath: destinationURL.path).isEmpty)
        let destinationInfo = try ExtendedAttributeStore.classInfo(at: destinationURL)
        XCTAssertNotNil(destinationInfo.handle)
        XCTAssertEqual(destinationInfo.className, destination.className)
    }

    /// The apiVersion-5 `WPObjectCreationResult.handled` contract (ADR-0062,
    /// IMAP "New Mail"): a template whose provider fully handles the gesture
    /// itself yields `create(...) == nil` and persists **no** new abstract
    /// record — the runtime places/selects/renames nothing.
    func testHandledCreationResultYieldsNoObjectAndPersistsNothing() async throws {
        let harness = await harness(store: try WPINIStore(inMemory: true))
        let templatesHandle = try await harness.handles.mint(for: .transient(
            uri: ObjectURI("wpstest://folder/templates")))
        let templateObject = try await harness.abstracts.create(
            className: TestClassName.handled,
            locationHandle: templatesHandle,
            state: WPAbstractStateEnvelope(
                title: "New Handled", style: [.template], providerPayload: Data()))
        XCTAssertTrue(templateObject.capabilities.contains(.template))
        let countBefore = try await harness.store.abstractRecordCount()

        let destination = TestTransientContainer(
            uri: ObjectURI("wpstest://folder/handled-destination"),
            className: TestClassName.transientFolder,
            providerID: harness.provider.providerID,
            title: "Destination",
            capabilities: [.open, .container, .properties])
        let product = try await harness.creation.create(
            from: templateObject, in: destination, proposedName: "Ignored")
        XCTAssertNil(product)
        let countAfter = try await harness.store.abstractRecordCount()
        XCTAssertEqual(countAfter, countBefore)
    }

    /// The `AbstractRecordEnumeratingHost` seam offers a provider its
    /// **configured** objects only (`37 §16.1`, `44 §13`, ADR-0135). A template
    /// is the stationery a configured object is torn off from, and the summary
    /// carries no style, so the filter has to live here — a Slack archive
    /// template whose default payload happens to be a *working* one otherwise
    /// duplicated every workspace the real archive offered as a search scope.
    func testConfiguredRecordSummariesExcludeTemplates() async throws {
        let harness = await harness(store: try WPINIStore(inMemory: true))
        let templatesHandle = try await harness.handles.mint(for: .transient(
            uri: ObjectURI("wpstest://folder/templates")))
        let desktopHandle = try await harness.handles.mint(for: .transient(
            uri: ObjectURI("wpstest://folder/desktop")))
        // Same class, same *usable* payload — only the style bit differs, which
        // is exactly the shape that shipped the duplicate.
        let payload = Data("objectsDirectory".utf8)
        _ = try await harness.abstracts.create(
            className: TestClassName.leaf,
            locationHandle: templatesHandle,
            state: WPAbstractStateEnvelope(
                title: "Slack Archive", style: [.template], providerPayload: payload))
        _ = try await harness.abstracts.create(
            className: TestClassName.leaf,
            locationHandle: desktopHandle,
            state: WPAbstractStateEnvelope(title: "Slack", providerPayload: payload))

        let summaries = try await harness.abstracts.configuredRecordSummaries(
            ofClass: TestClassName.leaf)
        XCTAssertEqual(summaries.map(\.title), ["Slack"])
        XCTAssertEqual(summaries.map(\.providerPayload), [payload])
        XCTAssertEqual(summaries.map(\.className), [TestClassName.leaf])
        // The store itself still sees both — the filter is the seam's, not a
        // narrowing of what the shell can read.
        let all = try await harness.store.abstractRecords(ofClass: TestClassName.leaf)
        XCTAssertEqual(all.count, 2)
    }

    func testDetailsSortCriteriaRoundTripAndPromoteLegacySingleSort() throws {
        struct LegacyDetailsViewEA: Encodable {
            let sortColumnID = "notion.prop.Priority"
            let sortAscending = false
        }

        let legacyData = try PropertyListEncoder().encode(LegacyDetailsViewEA())
        let legacy = try PropertyListDecoder().decode(DetailsViewEA.self, from: legacyData)
        XCTAssertNil(legacy.sortCriteria)
        XCTAssertEqual(legacy.resolvedSortCriteria, [
            .init(columnID: "notion.prop.Priority", ascending: false)
        ])

        let expected: [DetailsViewEA.SortCriterion] = [
            .init(columnID: "notion.prop.Priority", ascending: false),
            .init(columnID: "notion.prop.State", ascending: true),
        ]
        let encoded = try PropertyListEncoder().encode(DetailsViewEA(sortCriteria: expected))
        let decoded = try PropertyListDecoder().decode(DetailsViewEA.self, from: encoded)
        XCTAssertEqual(decoded.resolvedSortCriteria, expected)

        var mirrored = DetailsViewEA()
        mirrored.setSortCriteria(expected)
        XCTAssertEqual(mirrored.sortColumnID, "notion.prop.Priority")
        XCTAssertFalse(mirrored.sortAscending)

        let explicitEmpty = try PropertyListEncoder().encode(
            DetailsViewEA(sortCriteria: []))
        let decodedEmpty = try PropertyListDecoder().decode(
            DetailsViewEA.self, from: explicitEmpty)
        XCTAssertEqual(decodedEmpty.resolvedSortCriteria, [])
    }

    func testTransientEnumerationAndPresentationStorageClasses() async throws {
        let harness = await harness(store: try WPINIStore(inMemory: true))
        struct LegacyFolderEA: Encodable {
            let viewMode = "icon"
            let iconSize = 48
            let childPositions = ["Native": EAPoint(CGPoint(x: 1, y: 2))]
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let legacyData = try encoder.encode(LegacyFolderEA())
        let legacyDecoded = try PropertyListDecoder().decode(FolderEA.self, from: legacyData)
        XCTAssertTrue(legacyDecoded.abstractPositions.isEmpty)
        // Plan 53: an EA with no sort at all decodes **nil**, not "manual" —
        // nil is what lets the class's declared sort apply to a container
        // nobody has configured. The legacy-key rules are pinned in
        // `ObjectSortRulesTests.testLegacySortKeyIsAdoptedOnlyWhenItWasUnambiguous`.
        XCTAssertNil(legacyDecoded.sortKey)

        let abstractContainerObject = try await harness.abstracts.create(
            className: TestClassName.container,
            locationHandle: nil,
            state: WPAbstractStateEnvelope(title: "Abstract Container"))
        let abstractContainer = try XCTUnwrap(
            abstractContainerObject as? TestAbstractContainer)
        let recordsBefore = try await harness.store.abstractRecordCount()
        let abstractChildren = try await harness.runtime.contents(of: abstractContainer)
        XCTAssertEqual(abstractChildren.count, 1)
        XCTAssertTrue(abstractChildren[0] is TestTransientLeaf)
        let recordsAfterAbstractEnumeration = try await harness.store.abstractRecordCount()
        XCTAssertEqual(recordsAfterAbstractEnumeration, recordsBefore)

        let transientContainer = TestTransientContainer(
            uri: ObjectURI("wpstest://folder/session"),
            className: TestClassName.transientFolder,
            providerID: harness.provider.providerID,
            title: "Transient Container",
            capabilities: [.open, .container, .properties])
        let transientChildren = try await harness.runtime.contents(of: transientContainer)
        XCTAssertEqual(transientChildren.count, 1)
        let recordsAfterTransientEnumeration = try await harness.store.abstractRecordCount()
        XCTAssertEqual(recordsAfterTransientEnumeration, recordsBefore)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-presentation-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeURL = root.appendingPathComponent("Native")
        FileManager.default.createFile(atPath: nativeURL.path, contents: Data())
        let fileContainer = WPFolder(
            fileURL: root,
            className: "org.wps.tests.folder",
            providerID: harness.provider.providerID,
            title: "Folder",
            capabilities: [.open, .container, .properties])
        let native = WPDataFile(
            fileURL: nativeURL,
            className: "org.wps.tests.file",
            providerID: harness.provider.providerID,
            title: "Native",
            capabilities: [.open])
        let transient = transientChildren[0]
        let presentation = ContainerPresentationService(abstractObjects: harness.abstracts)
        try await presentation.recordPositions(
            [(native, CGPoint(x: 10, y: 20)),
             (abstractContainer, CGPoint(x: 30, y: 40)),
             (transient, CGPoint(x: 50, y: 60))],
            in: fileContainer)
        let persisted = try ExtendedAttributeStore.folder(at: root)
        XCTAssertEqual(persisted.childPositions["Native"]?.cgPoint, CGPoint(x: 10, y: 20))
        let abstractHandle = try XCTUnwrap(abstractContainer.handle)
        XCTAssertEqual(
            persisted.abstractPositions[String(abstractHandle.rawValue)]?.cgPoint,
            CGPoint(x: 30, y: 40))
        XCTAssertFalse(persisted.childPositions.keys.contains(transient.uri.rawValue))
        XCTAssertEqual(
            presentation.positions(
                in: fileContainer, for: [native, abstractContainer, transient])[transient.uri],
            CGPoint(x: 50, y: 60))

        let restartedPresentation = ContainerPresentationService(
            abstractObjects: harness.abstracts)
        XCTAssertNil(restartedPresentation.positions(
            in: fileContainer, for: [transient])[transient.uri])
        _ = try await presentation.update(abstractContainer) { $0.iconSize = 64 }
        let abstractState = try await harness.abstracts.state(for: abstractContainer.recordID)
        XCTAssertEqual(abstractState.containerPresentation?.iconSize, 64)

        // Browsing a transient container never mints a handle or writes a
        // FolderPos row; that only happens when the user customizes it (§4).
        let handleBeforeCustomization = try await harness.handles.handle(
            for: .transient(uri: transientContainer.uri))
        XCTAssertNil(handleBeforeCustomization)
        _ = try await presentation.update(transientContainer) {
            $0.iconSize = 32
            $0.details = DetailsViewEA(splitX: 240, sortColumnID: "wps.title")
        }
        XCTAssertEqual(presentation.settings(for: transientContainer).iconSize, 32)
        let mintedHandle = try await harness.handles.handle(
            for: .transient(uri: transientContainer.uri))
        XCTAssertNotNil(mintedHandle)

        // A brand-new session (cold cache) reads the durable FolderPos analog
        // on its async preload/refresh, not the synchronous class default —
        // this is exactly the Details-layout-survives-relaunch fix (ADR-0066).
        let newSession = ContainerPresentationService(abstractObjects: harness.abstracts)
        XCTAssertEqual(newSession.settings(for: transientContainer).iconSize, 48)
        await newSession.preload(transientContainer)
        XCTAssertEqual(newSession.settings(for: transientContainer).iconSize, 32)
        let refreshed = try await newSession.refresh(transientContainer)
        XCTAssertEqual(refreshed.iconSize, 32)
        XCTAssertEqual(refreshed.details?.splitX, 240)
        XCTAssertEqual(refreshed.details?.resolvedSortCriteria?.first?.columnID, "wps.title")

        // Clearing removes the row; a later session falls back to defaults.
        try await harness.abstracts.replaceTransientPresentation(
            for: transientContainer.uri, with: nil)
        let clearedSession = ContainerPresentationService(abstractObjects: harness.abstracts)
        let cleared = try await clearedSession.refresh(transientContainer)
        XCTAssertEqual(cleared.iconSize, 48)
        XCTAssertNil(cleared.details)
    }

    /// A properties notebook's frame is saved per object on every storage
    /// class, through the same presentation gateway a container window uses
    /// (`09-properties-notebook.md §12`, ADR-0140) — including on *leaves*,
    /// which have no folder window and therefore never write `windowFrame`.
    func testNotebookFramePersistsPerObjectOnEveryStorageClass() async throws {
        let harness = await harness(store: try WPINIStore(inMemory: true))

        // An EA written before the field existed decodes with no notebook
        // frame, so such an object simply opens at the default position.
        struct PreNotebookFolderEA: Encodable {
            let viewMode = "icon"
            let iconSize = 48
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let legacy = try PropertyListDecoder().decode(
            FolderEA.self, from: try encoder.encode(PreNotebookFolderEA()))
        XCTAssertNil(legacy.notebookFrame)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-notebook-frame-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("Note.txt")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data())

        let leafFile = WPDataFile(
            fileURL: fileURL,
            className: "org.wps.tests.file",
            providerID: harness.provider.providerID,
            title: "Note",
            capabilities: [.properties])
        let abstractLeafObject = try await harness.abstracts.create(
            className: TestClassName.leaf,
            locationHandle: nil,
            state: WPAbstractStateEnvelope(title: "Abstract Leaf"))
        let abstractLeaf = try XCTUnwrap(abstractLeafObject as? WPAbstract)
        let transientLeaf = TestTransientLeaf(
            uri: ObjectURI("wpstest://message/42"),
            className: TestClassName.transientLeaf,
            providerID: harness.provider.providerID,
            title: "Transient Leaf",
            capabilities: [.properties])

        let presentation = ContainerPresentationService(abstractObjects: harness.abstracts)
        let notebook = CGRect(x: 812, y: 96, width: 900, height: 640)
        for object in [leafFile, abstractLeaf, transientLeaf] as [WPObject] {
            _ = try await presentation.update(object) { $0.notebookFrame = EARect(notebook) }
        }

        // The filesystem leaf carries its own presentation EA — the same key a
        // folder uses, now on a file that will never have a folder window.
        let persistedFile = try ExtendedAttributeStore.folder(at: fileURL)
        XCTAssertEqual(persistedFile.notebookFrame?.cgRect, notebook)
        XCTAssertNil(persistedFile.windowFrame)

        let abstractState = try await harness.abstracts.state(for: abstractLeaf.recordID)
        XCTAssertEqual(abstractState.containerPresentation?.notebookFrame?.cgRect, notebook)

        // The transient leaf uses the durable FolderPos analog, so opening a
        // properties notebook and moving it is exactly what mints its handle.
        let mintedHandle = try await harness.handles.handle(
            for: .transient(uri: transientLeaf.uri))
        XCTAssertNotNil(mintedHandle)

        // A cold session restores all three — the transient only after the
        // async preload the notebook open path performs (ADR-0066's lesson).
        let newSession = ContainerPresentationService(abstractObjects: harness.abstracts)
        XCTAssertEqual(newSession.settings(for: leafFile).notebookFrame?.cgRect, notebook)
        XCTAssertNil(newSession.settings(for: transientLeaf).notebookFrame)
        await newSession.preload(transientLeaf)
        XCTAssertEqual(newSession.settings(for: transientLeaf).notebookFrame?.cgRect, notebook)
        let refreshedAbstract = try await newSession.refresh(abstractLeaf)
        XCTAssertEqual(refreshedAbstract.notebookFrame?.cgRect, notebook)

        // On a container the two frames are independent: the folder window and
        // its properties notebook each keep their own place.
        let folder = WPFolder(
            fileURL: root,
            className: "org.wps.tests.folder",
            providerID: harness.provider.providerID,
            title: "Folder",
            capabilities: [.open, .container, .properties])
        let window = CGRect(x: 40, y: 60, width: 720, height: 500)
        _ = try await presentation.update(folder) { $0.windowFrame = EARect(window) }
        _ = try await presentation.update(folder) { $0.notebookFrame = EARect(notebook) }
        let persistedFolder = try ExtendedAttributeStore.folder(at: root)
        XCTAssertEqual(persistedFolder.windowFrame?.cgRect, window)
        XCTAssertEqual(persistedFolder.notebookFrame?.cgRect, notebook)
    }

    func testFileSystemNewFolderStillReturnsNativeResult() async throws {
        let harness = await harness(store: try WPINIStore(inMemory: true))
        let provider = FileSystemObjectProvider(host: harness.host)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wps-native-create-test-\(UUID().uuidString)")
        let templatesURL = root.appendingPathComponent("Templates/New Folder")
        let destinationURL = root.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(
            at: templatesURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: destinationURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let template = FSFolder(
            url: templatesURL, title: "New Folder", isTemplate: true)
        let destination = FSFolder(url: destinationURL, title: "Destination")
        let before = try await harness.store.abstractRecordCount()
        let result = try await provider.createObject(WPObjectCreationRequest(
            className: FileSystemClassName.folder,
            template: template,
            destination: destination,
            proposedName: nil))
        guard case .native(let created) = result else {
            return XCTFail("filesystem creation must return .native")
        }
        let createdFolder = try XCTUnwrap(created as? FSFolder)
        XCTAssertEqual(createdFolder.title, "New Folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: createdFolder.fileURL.path))
        let after = try await harness.store.abstractRecordCount()
        XCTAssertEqual(after, before)
    }
}
