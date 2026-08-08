import AppKit
import XCTest
@testable import WPSKit

/// `27-tags.md §16` — the right-click **Tag** submenu (ADR-0125).
///
/// Two halves are covered, and they are the two that can silently do the wrong
/// thing: the pure multi-selection rules (what checkmark a tag wears across a
/// selection, and whether clicking it applies or removes), and the service walk
/// that feeds the menu synchronously (every tag, recently used first, plus the
/// membership the checkmarks read). The menu building itself is view code and is
/// owner-verified.
@MainActor
final class TagMenuTests: XCTestCase {

    // MARK: - Ordering

    private func entry(_ name: String, _ recordID: String? = nil) -> WPTagMenuEntry {
        WPTagMenuEntry(recordID: recordID ?? name, label: WPSTagLabel(name: name))
    }

    /// `27` decision 5, now shared by the notebook checklist and the submenu.
    func testRecencyOrderPutsRecentlyUsedFirstThenNeverUsedAlphabetically() {
        let old = Date(timeIntervalSinceReferenceDate: 1_000)
        let recent = Date(timeIntervalSinceReferenceDate: 2_000)

        XCTAssertTrue(WPTagRecencyOrder.precedes(
            lastUsedAt: recent, title: "Zebra", before: old, title: "Aardvark"))
        XCTAssertFalse(WPTagRecencyOrder.precedes(
            lastUsedAt: old, title: "Aardvark", before: recent, title: "Zebra"))
        // A used tag always outranks a never-used one, whatever the names say.
        XCTAssertTrue(WPTagRecencyOrder.precedes(
            lastUsedAt: old, title: "Zebra", before: nil, title: "Aardvark"))
        XCTAssertFalse(WPTagRecencyOrder.precedes(
            lastUsedAt: nil, title: "Aardvark", before: old, title: "Zebra"))
        // Ties — including the whole never-used tail — are alphabetical.
        XCTAssertTrue(WPTagRecencyOrder.precedes(
            lastUsedAt: recent, title: "Aardvark", before: recent, title: "Zebra"))
        XCTAssertTrue(WPTagRecencyOrder.precedes(
            lastUsedAt: nil, title: "aardvark", before: nil, title: "Zebra"))
    }

    // MARK: - Checkmarks and the apply/remove decision

    func testItemStatesAndTheApplyDecisionAcrossAMultiSelection() {
        let entries = [entry("Work"), entry("Purdue"), entry("Archive")]
        let items = TagMenuModel.items(
            entries: entries,
            appliedRecordIDs: [["Work", "Purdue"], ["Work"], ["Work"]])

        // Entry order is the menu's order and is never re-sorted here: the
        // recently-used ordering is decided by the walk that produced it.
        XCTAssertEqual(items.map(\.entry.label.name), ["Work", "Purdue", "Archive"])
        XCTAssertEqual(items.map(\.state), [.on, .mixed, .off])
        // Only a fully-tagged selection is untagged by a click; a partial one
        // is completed. Getting this backwards would make "tag the rest"
        // silently untag the messages that were already right.
        XCTAssertEqual(items.map(\.applies), [false, true, true])
    }

    func testASingleObjectStillGetsOnOrOffAndNeverMixed() {
        let items = TagMenuModel.items(
            entries: [entry("Work"), entry("Archive")], appliedRecordIDs: [["Work"]])
        XCTAssertEqual(items.map(\.state), [.on, .off])
        XCTAssertEqual(items.map(\.applies), [false, true])
    }

    /// A submenu whose every row is a no-op is worse than no submenu, so a
    /// selection with nothing taggable in it produces no items at all — which is
    /// how `ObjectContextMenu` decides to omit the whole thing.
    func testASelectionWithNothingTaggableOffersNoItems() {
        XCTAssertTrue(
            TagMenuModel.items(entries: [entry("Work")], appliedRecordIDs: []).isEmpty)
    }

    /// The menu must never offer a tagging the drop path would refuse
    /// (`WorkspaceController.performDrop`'s per-object re-check).
    func testTaggabilityMatchesTheDropPathsRule() {
        func taggable(template: Bool, shadowable: Bool, shadow: Bool) -> Bool {
            TagMenuModel.isTaggable(TagMenuModel.Candidate(
                isTemplate: template, isShadowable: shadowable, isShadow: shadow))
        }
        XCTAssertTrue(taggable(template: false, shadowable: true, shadow: false))
        // Tagging a shadow tags its target (`27` decision 8), and a shadow's own
        // capabilities need not include `.shadowable`.
        XCTAssertTrue(taggable(template: false, shadowable: false, shadow: true))
        // A template that rode along in the selection must never become tag
        // membership, however shadowable it is.
        XCTAssertFalse(taggable(template: true, shadowable: true, shadow: false))
        XCTAssertFalse(taggable(template: false, shadowable: false, shadow: false))
    }

    // MARK: - The service walk that feeds the menu

    private struct Harness {
        let ini: WPINIStore
        let handles: WPHandleRegistry
        let abstracts: WPAbstractObjectService
        let shadows: WPShadowService
        let service: WPTagService
    }

    private func makeHarness() async throws -> Harness {
        let ini = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: ini)
        let active = WPActiveObjectTable()
        let manager = WPClassManager(
            handleRegistry: handles, activeObjects: active, store: ini)
        let abstracts = WPAbstractObjectService(
            store: ini, handleRegistry: handles, classManager: manager)
        let snapshots = WPSnapshotStore(store: ini)
        let creation = WPObjectCreationService(
            classManager: manager, handleRegistry: handles,
            abstractObjects: abstracts, providerResolver: { _ in nil })
        let shadows = WPShadowService(
            classManager: manager, creation: creation,
            abstractObjects: abstracts, snapshots: snapshots)
        let runtime = WPSRuntime(
            store: ini, handleRegistry: handles, classManager: manager,
            activeObjects: active, uriProviderResolver: { _ in nil },
            objectProviderResolver: { _ in nil })
        await manager.registerBuiltInShellClasses(
            store: ini, snapshots: snapshots,
            shadowState: { [weak shadows] handle in await shadows?.state(for: handle) })
        await manager.register(WPClassDescriptor(
            className: ShellClassName.tag,
            parentClassName: "WPAbstractFolder",
            providerID: shellProviderID,
            defaultCapabilities: [.open, .container],
            awaken: { identity, handle in
                guard case .abstract(let recordID) = identity,
                      let record = try await ini.abstractRecord(withID: recordID)
                else { throw WPSRuntimeError.invalidStoredIdentity }
                let state = try WPAbstractStateEnvelope.decode(
                    properties: record.properties, className: record.className)
                return WPTag(
                    recordID: recordID, title: state.title, handle: handle,
                    style: state.style, presentation: state.containerPresentation,
                    payload: try WPTagPayload.decode(state.providerPayload))
            }))
        return Harness(
            ini: ini, handles: handles, abstracts: abstracts, shadows: shadows,
            service: WPTagService(
                shadows: shadows, abstractObjects: abstracts, store: ini,
                handles: handles, runtime: runtime, classManager: manager,
                snapshots: snapshots))
    }

    private func makeTag(
        _ harness: Harness, title: String, in location: WPHandle?, lastUsedAt: Date? = nil
    ) async throws -> WPTag {
        let created = try await harness.abstracts.create(
            className: ShellClassName.tag,
            locationHandle: location,
            state: WPAbstractStateEnvelope(
                title: title,
                providerPayload: try WPTagPayload(lastUsedAt: lastUsedAt).encoded()))
        return try XCTUnwrap(created as? WPTag)
    }

    private func makeTagsFolder(_ harness: Harness) async throws -> WPHandle {
        let folder = try await harness.handles.mint(for: .abstract(recordID: "tags-folder"))
        try await harness.handles.bindWellKnown(.tags, to: folder)
        return folder
    }

    /// The menu's two inputs come out of the walk the Tags column already runs,
    /// which is what lets a popping `NSMenu` — which cannot await — be complete.
    func testWalkOffersEveryTagRecentlyUsedFirstWithMembershipForCheckmarks() async throws {
        let harness = try await makeHarness()
        let folder = try await makeTagsFolder(harness)
        let older = try await makeTag(
            harness, title: "Purdue", in: folder,
            lastUsedAt: Date(timeIntervalSinceReferenceDate: 1_000))
        let newer = try await makeTag(
            harness, title: "T-Systems", in: folder,
            lastUsedAt: Date(timeIntervalSinceReferenceDate: 2_000))
        // Never used, and holding no members at all — it must still be offered,
        // or a freshly created tag could not be applied from the menu meant to
        // make tagging easy.
        let unused = try await makeTag(harness, title: "Archive", in: folder)
        // Any abstract with a durable handle stands in for the tagged object.
        let object = try await makeTag(harness, title: "Tagged", in: nil)
        _ = try await harness.shadows.createShadow(of: object, in: older)

        let data = try await harness.service.tagColumnData(forDisplayIn: [object])
        XCTAssertEqual(
            data.orderedTags.map(\.label.name), ["T-Systems", "Purdue", "Archive"])
        XCTAssertEqual(
            data.orderedTags.map(\.recordID),
            [newer.recordID, older.recordID, unused.recordID],
            "the menu applies tags by record ID, never by name")
        XCTAssertEqual(data.appliedRecordIDs[object.uri], [older.recordID])
        // The pills and the checkmarks must agree — they come from one pass.
        XCTAssertEqual(data.labels[object.uri]?.map(\.name), ["Purdue"])
    }

    /// Using a tag from the submenu goes through `applyTag`, so the ordering the
    /// next menu shows reflects it: the tag just used leads the list.
    func testApplyingATagMovesItToTheFrontOfTheOrder() async throws {
        let harness = try await makeHarness()
        let folder = try await makeTagsFolder(harness)
        _ = try await makeTag(
            harness, title: "Purdue", in: folder,
            lastUsedAt: Date(timeIntervalSinceReferenceDate: 2_000))
        let archive = try await makeTag(harness, title: "Archive", in: folder)
        let object = try await makeTag(harness, title: "Tagged", in: nil)

        var data = try await harness.service.tagColumnData(forDisplayIn: [object])
        XCTAssertEqual(data.orderedTags.map(\.label.name), ["Purdue", "Archive"])
        XCTAssertNil(data.appliedRecordIDs[object.uri])

        _ = try await harness.service.applyTag(archive, to: object)
        data = try await harness.service.tagColumnData(forDisplayIn: [object])
        XCTAssertEqual(data.orderedTags.map(\.label.name), ["Archive", "Purdue"])
        XCTAssertEqual(data.appliedRecordIDs[object.uri], [archive.recordID])

        // And the reverse gesture leaves the ordering alone: untagging is not
        // *using* a tag (`27` decision 5).
        try await harness.service.removeTag(archive, from: object)
        data = try await harness.service.tagColumnData(forDisplayIn: [object])
        XCTAssertEqual(data.orderedTags.map(\.label.name), ["Archive", "Purdue"])
        XCTAssertNil(data.appliedRecordIDs[object.uri])
    }
}
