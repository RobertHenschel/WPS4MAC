import AppKit
import XCTest
@testable import WPSKit

/// `32-tag-suggestion-rules.md §9`. Three things carry the feature and are
/// covered here: the matching semantics (criteria and cross-class affinity),
/// the service pass's suppression rules (already tagged, dismissed, class
/// gate, unresolved shadow), and the two compatibility invariants the plan
/// calls out — evaluation never mints a handle, and adding the descriptor
/// flags does not break decoding of already-written snapshots.
@MainActor
final class TagSuggestionTests: XCTestCase {

    // MARK: - Test doubles

    /// A subject with exactly the two synchronous accessors the evaluator
    /// reads. Nothing else about an object matters to it.
    private final class StubObject: WPObject, @unchecked Sendable {
        private let values: [String: DetailsValue]
        private let pills: [String: [AddressPillInput]]

        init(
            uri: String, className: String,
            values: [String: DetailsValue] = [:],
            pills: [String: [AddressPillInput]] = [:]
        ) {
            self.values = values
            self.pills = pills
            super.init(
                uri: ObjectURI(uri), className: className, providerID: "test.provider",
                title: uri, capabilities: [.properties])
        }

        override func detailsValue(for columnID: String) -> DetailsValue {
            values[columnID] ?? .none
        }

        override func addressPills(for columnID: String) -> [AddressPillInput]? {
            pills[columnID]
        }
    }

    private let messageClass = "test.message"
    private let personClass = "test.person"

    private let kinds: [String: DetailsValueKind] = [
        "imap.from": .addressPills,
        "imap.to": .addressPills,
        "imap.subject": .text,
        "imap.thread": .text,
        "people.emails": .text,
    ]

    private func message(
        _ uri: String, from: [String] = [], to: [String] = [],
        subject: String = "", thread: String? = nil
    ) -> StubObject {
        var values: [String: DetailsValue] = [
            "imap.from": .text(from.joined(separator: ", ")),
            "imap.to": .text(to.joined(separator: ", ")),
            "imap.subject": .text(subject),
        ]
        if let thread { values["imap.thread"] = .text(thread) }
        return StubObject(
            uri: uri, className: messageClass, values: values,
            pills: [
                "imap.from": from.map { AddressPillInput(name: nil, address: $0) },
                "imap.to": to.map { AddressPillInput(name: nil, address: $0) },
            ])
    }

    // MARK: - Criteria semantics

    func testCriteriaAreAndedAndMatchAddressPillsByRealAddress() {
        let rule = WPTagSuggestionRule(
            className: messageClass,
            kind: .criteria([
                WPTagRuleCriterion(
                    columnID: "imap.from", comparison: .endsWith, value: "@purdue.edu"),
                WPTagRuleCriterion(
                    columnID: "imap.subject", comparison: .contains, value: "Invoice"),
            ]))
        let match = message(
            "m/1", from: ["Sam@Purdue.EDU"], subject: "Re: invoice 42")
        let wrongDomain = message("m/2", from: ["sam@iu.edu"], subject: "invoice 42")
        let wrongSubject = message("m/3", from: ["sam@purdue.edu"], subject: "lunch")

        for (subject, expected) in [(match, true), (wrongDomain, false), (wrongSubject, false)] {
            XCTAssertEqual(
                WPTagRuleEvaluator.matches(
                    rule: rule, subject: subject, columnKinds: kinds, memberValues: []),
                expected, subject.uri.rawValue)
        }
    }

    /// The pill's *address* is what matches, not its display name — otherwise
    /// "ends with @purdue.edu" would be defeated by a display name.
    func testAddressPillMatchingIgnoresDisplayNamesAndFallsBackToTextSummary() {
        let withPills = StubObject(
            uri: "m/pills", className: messageClass,
            values: ["imap.from": .text("Purdue Person <sam@iu.edu>")],
            pills: ["imap.from": [AddressPillInput(name: "Purdue Person", address: "sam@iu.edu")]])
        let criterion = WPTagRuleCriterion(
            columnID: "imap.from", comparison: .endsWith, value: "@purdue.edu")
        XCTAssertFalse(
            WPTagRuleEvaluator.matches(
                criterion: criterion, subject: withPills, columnKinds: kinds))

        // No structured pills: the text summary is the documented fallback.
        let textOnly = StubObject(
            uri: "m/text", className: messageClass,
            values: ["imap.from": .text("sam@purdue.edu")])
        XCTAssertTrue(
            WPTagRuleEvaluator.matches(
                criterion: criterion, subject: textOnly, columnKinds: kinds))
    }

    func testEmptyCriteriaMatchNothing() {
        let rule = WPTagSuggestionRule(className: messageClass, kind: .criteria([]))
        XCTAssertFalse(
            WPTagRuleEvaluator.matches(
                rule: rule, subject: message("m/1", from: ["a@b.c"]),
                columnKinds: kinds, memberValues: []))
    }

    /// A negative comparison over a multi-valued column is all-of: one
    /// matching recipient must defeat "does not contain".
    func testNegativeComparisonRequiresEveryAddressToFail() {
        let criterion = WPTagRuleCriterion(
            columnID: "imap.to", comparison: .notContains, value: "purdue.edu")
        XCTAssertFalse(
            WPTagRuleEvaluator.matches(
                criterion: criterion,
                subject: message("m/1", to: ["a@iu.edu", "b@purdue.edu"]),
                columnKinds: kinds))
        XCTAssertTrue(
            WPTagRuleEvaluator.matches(
                criterion: criterion, subject: message("m/2", to: ["a@iu.edu"]),
                columnKinds: kinds))
    }

    func testDateAndSizeColumnsNeverMatch() {
        let subject = StubObject(
            uri: "m/1", className: messageClass,
            values: ["imap.date": .date(Date()), "imap.size": .byteSize(1024)])
        for columnID in ["imap.date", "imap.size"] {
            XCTAssertTrue(
                WPTagRuleEvaluator.subjectValues(
                    of: subject, columnID: columnID, kind: .text).isEmpty)
        }
    }

    func testClassGateRejectsAMatchingObjectOfAnotherClass() {
        let rule = WPTagSuggestionRule(
            className: messageClass,
            kind: .criteria([
                WPTagRuleCriterion(
                    columnID: "imap.subject", comparison: .contains, value: "x")
            ]))
        let other = StubObject(
            uri: "p/1", className: personClass, values: ["imap.subject": .text("x")])
        XCTAssertFalse(
            WPTagRuleEvaluator.matches(
                rule: rule, subject: other, columnKinds: kinds, memberValues: []))
    }

    // MARK: - Affinity semantics

    func testAffinityMatchesAnySubjectColumnAgainstTheMemberValueSet() {
        let rule = WPTagSuggestionRule(
            className: messageClass,
            kind: .memberAffinity(
                subjectColumnIDs: ["imap.from", "imap.to"],
                memberClassName: personClass, memberColumnID: "people.emails"))
        let members: Set<String> = ["sam@purdue.edu", "sam.alt@gmail.com"]

        XCTAssertTrue(
            WPTagRuleEvaluator.matches(
                rule: rule, subject: message("m/1", from: ["SAM@purdue.edu"]),
                columnKinds: kinds, memberValues: members))
        // The second of the person's addresses, reached through the *other*
        // subject column — the cross-class scenario in full.
        XCTAssertTrue(
            WPTagRuleEvaluator.matches(
                rule: rule, subject: message("m/2", to: ["sam.alt@gmail.com"]),
                columnKinds: kinds, memberValues: members))
        XCTAssertFalse(
            WPTagRuleEvaluator.matches(
                rule: rule, subject: message("m/3", from: ["other@iu.edu"]),
                columnKinds: kinds, memberValues: members))
        // No members carrying the column yet ⇒ nothing to be affine to.
        XCTAssertFalse(
            WPTagRuleEvaluator.matches(
                rule: rule, subject: message("m/1", from: ["sam@purdue.edu"]),
                columnKinds: kinds, memberValues: []))
    }

    func testMultiValueSplittingAndEmptyValuesNeverMatch() {
        XCTAssertEqual(
            WPTagRuleEvaluator.memberValues(
                from: .text("A@B.com, , c@d.com"), multiValue: true),
            ["a@b.com", "c@d.com"])
        // Without the flag the whole string is one value, which is exactly why
        // `multiValue` has to survive the snapshot round-trip (`32 §4.1`).
        XCTAssertEqual(
            WPTagRuleEvaluator.memberValues(from: .text("a@b.com, c@d.com"), multiValue: false),
            ["a@b.com, c@d.com"])
        XCTAssertTrue(
            WPTagRuleEvaluator.memberValues(from: .text("   "), multiValue: true).isEmpty)
        XCTAssertTrue(WPTagRuleEvaluator.memberValues(from: .none, multiValue: true).isEmpty)
    }

    /// A keyless message must not be "in the same thread" as another keyless
    /// message — the empty-value rule stated as the scenario it protects.
    func testTwoThreadlessMessagesAreNotAffine() {
        let rule = WPTagSuggestionRule(
            className: messageClass,
            kind: .memberAffinity(
                subjectColumnIDs: ["imap.thread"], memberClassName: nil, memberColumnID: nil))
        let memberValues = Set(
            WPTagRuleEvaluator.memberValues(from: .text(""), multiValue: false))
        XCTAssertTrue(memberValues.isEmpty)
        XCTAssertFalse(
            WPTagRuleEvaluator.matches(
                rule: rule, subject: message("m/1"), columnKinds: kinds,
                memberValues: memberValues))
    }

    func testRulesAreOredAcrossTheTag() {
        let rules = [
            WPTagSuggestionRule(
                className: messageClass,
                kind: .criteria([
                    WPTagRuleCriterion(
                        columnID: "imap.subject", comparison: .contains, value: "zzz")
                ])),
            WPTagSuggestionRule(
                className: messageClass,
                kind: .criteria([
                    WPTagRuleCriterion(
                        columnID: "imap.from", comparison: .endsWith, value: "@purdue.edu")
                ])),
        ]
        XCTAssertTrue(
            WPTagRuleEvaluator.matchesAnyRule(
                rules, subject: message("m/1", from: ["a@purdue.edu"], subject: "hi"),
                columnKinds: kinds, memberValuesByRuleIndex: [:]))
    }

    // MARK: - Rules-editor menus

    /// The bug this pins cost a silently-corrupted stored rule: a popup that
    /// resolved the selection by *index* saved `org.wps.imap.mailbox` for a
    /// row displaying "Message", because `NSPopUpButton.addItem(withTitle:)`
    /// removes an existing item of the same title and class display names are
    /// not unique ("Notion Row" and "Calendar Event" are each declared twice).
    func testMenuItemsCarryTheirValueAndDisambiguateDuplicateTitles() {
        let items = WPTagRuleMenu.items(
            titles: ["Message", "Notion Row", "Person", "Notion Row"],
            values: ["org.wps.imap.message", "org.wps.notion.row",
                     "org.wps.people.person", "org.wps.notion.row.other"])

        // Order preserved, one item per input — nothing collapsed away.
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(
            items.map(\.value),
            ["org.wps.imap.message", "org.wps.notion.row",
             "org.wps.people.person", "org.wps.notion.row.other"])
        // Unique titles are left alone; duplicates are told apart.
        XCTAssertEqual(items[0].title, "Message")
        XCTAssertEqual(items[2].title, "Person")
        XCTAssertEqual(items[1].title, "Notion Row (org.wps.notion.row)")
        XCTAssertEqual(items[3].title, "Notion Row (org.wps.notion.row.other)")
        XCTAssertEqual(Set(items.map(\.title)).count, 4, "titles must stay distinct")
    }

    /// Pins the AppKit behaviour the design works around, so nobody
    /// "simplifies" the popup back to `addItem(withTitle:)`.
    func testNSPopUpButtonAddItemWithTitleCollapsesDuplicates() {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: ["Message", "Notion Row", "Person", "Notion Row"])
        XCTAssertEqual(
            popup.numberOfItems, 3,
            "addItem(withTitle:) drops the earlier duplicate — index mapping is unsafe")

        // Menu items added directly keep every entry and their own values.
        let safe = NSPopUpButton(frame: .zero, pullsDown: false)
        for (title, value) in WPTagRuleMenu.items(
            titles: ["Message", "Notion Row", "Person", "Notion Row"],
            values: ["a", "b", "c", "d"])
        {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = value
            safe.menu?.addItem(item)
        }
        XCTAssertEqual(safe.numberOfItems, 4)
        safe.selectItem(at: 3)
        XCTAssertEqual(safe.selectedItem?.representedObject as? String, "d")
    }

    // MARK: - Persistence

    func testPayloadDecodesWithoutTheNewFieldsAndRoundTripsRuleKinds() throws {
        // A tag written by plans 27/30/31 has neither key.
        let legacy: [String: Any] = ["schemaVersion": 1, "groupByType": false]
        let data = try PropertyListSerialization.data(
            fromPropertyList: legacy, format: .binary, options: 0)
        let decoded = try WPTagPayload.decode(data)
        XCTAssertTrue(decoded.suggestionRules.isEmpty)
        XCTAssertTrue(decoded.dismissedTargets.isEmpty)
        XCTAssertFalse(decoded.groupByType)

        // The `Kind` enum's synthesized Codable form is now a persistence
        // format: this pins it (`32 §11`).
        var payload = WPTagPayload()
        payload.suggestionRules = [
            WPTagSuggestionRule(
                className: "a",
                kind: .criteria([
                    WPTagRuleCriterion(columnID: "c", comparison: .beginsWith, value: "v")
                ])),
            WPTagSuggestionRule(
                className: "b",
                kind: .memberAffinity(
                    subjectColumnIDs: ["x", "y"], memberClassName: "m", memberColumnID: "n")),
        ]
        payload.dismissedTargets = [WPHandle(rawValue: 7)]
        let round = try WPTagPayload.decode(try payload.encoded())
        XCTAssertEqual(round.suggestionRules, payload.suggestionRules)
        XCTAssertEqual(round.dismissedTargets, payload.dismissedTargets)
        XCTAssertEqual(round.schemaVersion, 1)
    }

    /// The one genuine latent bug the plan's pre-implementation review found
    /// (`32 §4.1`): a snapshot column blob written before the flags existed
    /// must still decode, or `decodedDetails` silently degrades every stored
    /// snapshot to "no cached details".
    func testSnapshotColumnDecodesBlobsWrittenBeforeTheFlagsExisted() throws {
        let legacy: [[String: Any]] = [[
            "id": "imap.from", "title": "From", "kind": "addressPills",
            "defaultWidth": 160.0, "visibleByDefault": true,
        ]]
        let data = try PropertyListSerialization.data(
            fromPropertyList: legacy, format: .binary, options: 0)
        let columns = try PropertyListDecoder().decode([WPSnapshotColumn].self, from: data)
        XCTAssertEqual(columns.count, 1)
        XCTAssertFalse(columns[0].internalOnly)
        XCTAssertFalse(columns[0].multiValue)

        let flagged = WPSnapshotColumn(DetailsColumnDescriptor(
            id: "people.emails", title: "Addresses", kind: .text, defaultWidth: 260,
            visibleByDefault: false, internalOnly: true, multiValue: true))
        let round = try PropertyListDecoder().decode(
            [WPSnapshotColumn].self,
            from: try PropertyListEncoder().encode([flagged]))
        XCTAssertTrue(round[0].internalOnly)
        XCTAssertTrue(round[0].multiValue)
        // The flags must survive the descriptor round-trip too: that is the
        // path the cross-provider column aggregation rebuilds from.
        XCTAssertTrue(round[0].descriptor.internalOnly)
        XCTAssertTrue(round[0].descriptor.multiValue)
    }

    func testProviderColumnRegistryPersistsAndReloads() async throws {
        let ini = try WPINIStore(inMemory: true)
        let store = WPSnapshotStore(store: ini)
        await store.register(
            [
                DetailsColumnDescriptor(
                    id: "imap.from", title: "From", kind: .addressPills,
                    defaultWidth: 160, visibleByDefault: true),
                DetailsColumnDescriptor(
                    id: "imap.thread", title: "Thread", kind: .text, defaultWidth: 200,
                    visibleByDefault: false, internalOnly: true),
            ],
            for: "org.wps.imap")

        // A fresh store over the same database sees them without any
        // enumeration having happened in its own lifetime.
        let reopened = WPSnapshotStore(store: ini)
        let columns = await reopened.columns(for: "org.wps.imap")
        XCTAssertEqual(columns.map(\.id), ["imap.from", "imap.thread"])
        XCTAssertTrue(columns[1].internalOnly)
        let unknown = await reopened.columns(for: "org.wps.notion")
        XCTAssertTrue(unknown.isEmpty)
    }

    /// Internal columns must reach snapshot capture — that is the whole point
    /// of registering them — while never reaching a Details view. This covers
    /// the capture half; the exclusion half lives in
    /// `WorkspaceController.detailsColumns`, an app-target function the test
    /// bundle does not compile, and is pinned by the descriptor flag above.
    func testInternalColumnsAreCapturedIntoSnapshots() async throws {
        let ini = try WPINIStore(inMemory: true)
        let handles = WPHandleRegistry(store: ini)
        let store = WPSnapshotStore(store: ini)
        let handle = try await handles.mint(for: .transient(uri: ObjectURI("test://m/1")))
        let object = StubObject(
            uri: "test://m/1", className: messageClass,
            values: ["imap.subject": .text("Hello"), "imap.thread": .text("root@host")])

        await store.register(
            [
                DetailsColumnDescriptor(
                    id: "imap.subject", title: "Subject", kind: .text,
                    defaultWidth: 260, visibleByDefault: true),
                DetailsColumnDescriptor(
                    id: "imap.thread", title: "Thread", kind: .text, defaultWidth: 200,
                    visibleByDefault: false, internalOnly: true),
            ],
            for: object.providerID)
        try await store.capture(object, handle: handle, columnIDs: ["imap.subject"])

        let stored = try await store.snapshot(for: handle)
        let snapshot = try XCTUnwrap(stored)
        XCTAssertEqual(snapshot.details["imap.thread"], .text("root@host"))
        XCTAssertTrue(
            snapshot.columns.first { $0.id == "imap.thread" }?.internalOnly == true)
    }

    // MARK: - The service pass

    private struct Harness {
        let ini: WPINIStore
        let handles: WPHandleRegistry
        let abstracts: WPAbstractObjectService
        let snapshots: WPSnapshotStore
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
            ini: ini, handles: handles, abstracts: abstracts, snapshots: snapshots,
            shadows: shadows,
            service: WPTagService(
                shadows: shadows, abstractObjects: abstracts, store: ini,
                handles: handles, runtime: runtime, classManager: manager,
                snapshots: snapshots))
    }

    private func makeTag(
        _ harness: Harness, title: String, in location: WPHandle?,
        rules: [WPTagSuggestionRule] = []
    ) async throws -> WPTag {
        let created = try await harness.abstracts.create(
            className: ShellClassName.tag,
            locationHandle: location,
            state: WPAbstractStateEnvelope(
                title: title,
                providerPayload: try WPTagPayload(suggestionRules: rules).encoded()))
        return try XCTUnwrap(created as? WPTag)
    }

    private func makeTagsFolder(_ harness: Harness) async throws -> WPHandle {
        let folder = try await harness.handles.mint(for: .abstract(recordID: "tags-folder"))
        try await harness.handles.bindWellKnown(.tags, to: folder)
        return folder
    }

    private func registerMessageColumns(_ harness: Harness) async {
        await harness.snapshots.register(
            [
                DetailsColumnDescriptor(
                    id: "imap.from", title: "From", kind: .addressPills,
                    defaultWidth: 160, visibleByDefault: true),
                DetailsColumnDescriptor(
                    id: "imap.subject", title: "Subject", kind: .text,
                    defaultWidth: 260, visibleByDefault: true),
            ],
            for: "test.provider")
    }

    func testSuggestionPassEmitsPillsAndNeverMintsAHandle() async throws {
        let harness = try await makeHarness()
        let folder = try await makeTagsFolder(harness)
        await registerMessageColumns(harness)
        _ = try await makeTag(
            harness, title: "Purdue", in: folder,
            rules: [WPTagSuggestionRule(
                className: messageClass,
                kind: .criteria([
                    WPTagRuleCriterion(
                        columnID: "imap.from", comparison: .endsWith, value: "@purdue.edu")
                ]))])

        let before = try await harness.ini.handleCount()
        let match = message("test://m/1", from: ["sam@purdue.edu"])
        let miss = message("test://m/2", from: ["sam@iu.edu"])
        let data = try await harness.service.tagColumnData(forDisplayIn: [match, miss])

        XCTAssertEqual(data.suggestions[match.uri]?.map(\.label.name), ["Purdue"])
        XCTAssertNil(data.suggestions[miss.uri])
        // The bloat guard: listing hundreds of messages must not create
        // hundreds of registry rows (`32 §11`).
        let after = try await harness.ini.handleCount()
        XCTAssertEqual(after, before)
    }

    func testAnAlreadyTaggedObjectIsNotAlsoSuggested() async throws {
        let harness = try await makeHarness()
        let folder = try await makeTagsFolder(harness)
        await registerMessageColumns(harness)
        let tag = try await makeTag(
            harness, title: "Purdue", in: folder,
            rules: [WPTagSuggestionRule(
                className: messageClass,
                kind: .criteria([
                    WPTagRuleCriterion(
                        columnID: "imap.from", comparison: .endsWith, value: "@purdue.edu")
                ]))])
        // Any abstract with a durable handle stands in for the tagged object;
        // membership is what is under test, not the object's provider.
        let tagged = try await makeTag(harness, title: "Tagged", in: nil)
        _ = try await harness.shadows.createShadow(of: tagged, in: tag)

        let subject = message("test://m/1", from: ["sam@purdue.edu"])
        let data = try await harness.service.tagColumnData(forDisplayIn: [tagged, subject])
        XCTAssertEqual(data.labels[tagged.uri]?.map(\.name), ["Purdue"])
        XCTAssertNil(data.suggestions[tagged.uri], "an applied tag is never also suggested")
        XCTAssertEqual(data.suggestions[subject.uri]?.count, 1)
    }

    func testDismissalSurvivesARuleEditAndMintsExactlyOneHandle() async throws {
        let harness = try await makeHarness()
        let folder = try await makeTagsFolder(harness)
        await registerMessageColumns(harness)
        let purdueRule = WPTagSuggestionRule(
            className: messageClass,
            kind: .criteria([
                WPTagRuleCriterion(
                    columnID: "imap.from", comparison: .endsWith, value: "@purdue.edu")
            ]))
        let tag = try await makeTag(
            harness, title: "Purdue", in: folder, rules: [purdueRule])
        let subject = message("test://m/1", from: ["sam@purdue.edu"])

        let before = try await harness.ini.handleCount()
        try await harness.service.dismissSuggestion(of: tag, for: subject)
        let minted = try await harness.ini.handleCount()
        XCTAssertEqual(minted, before + 1, "dismissal is the one path that mints")

        let after = try await harness.service.tagColumnData(forDisplayIn: [subject])
        XCTAssertNil(after.suggestions[subject.uri])

        // Editing the rules must not resurrect it: dismissals are permanent
        // per object + tag (`32 §1.6`).
        let resolved = try await harness.service.tag(withRecordID: tag.recordID)
        let fresh = try XCTUnwrap(resolved)
        try await harness.service.setSuggestionRules(
            [purdueRule, WPTagSuggestionRule(
                className: messageClass,
                kind: .criteria([
                    WPTagRuleCriterion(
                        columnID: "imap.subject", comparison: .contains, value: "")
                ]))],
            on: fresh)
        let reEvaluated = try await harness.service.tagColumnData(forDisplayIn: [subject])
        XCTAssertNil(reEvaluated.suggestions[subject.uri])
        let storedRules = try await harness.service.suggestionRules(recordID: tag.recordID)
        XCTAssertEqual(storedRules.count, 2)
    }

    /// The cross-class scenario end to end through the service: a tagged
    /// person's snapshot supplies the member values, and mail addressed to any
    /// of their addresses is suggested.
    func testCrossClassAffinityReadsMemberSnapshots() async throws {
        let harness = try await makeHarness()
        let folder = try await makeTagsFolder(harness)
        await registerMessageColumns(harness)
        await harness.snapshots.register(
            [DetailsColumnDescriptor(
                id: "people.emails", title: "Addresses", kind: .text, defaultWidth: 260,
                visibleByDefault: false, internalOnly: true, multiValue: true)],
            for: "test.people")

        let tag = try await makeTag(
            harness, title: "Sam", in: folder,
            rules: [WPTagSuggestionRule(
                className: messageClass,
                kind: .memberAffinity(
                    subjectColumnIDs: ["imap.from", "imap.to"],
                    memberClassName: personClass, memberColumnID: "people.emails"))])

        // A member with a snapshot carrying the internal multi-value column.
        let person = try await makeTag(harness, title: "Sam Person", in: nil)
        _ = try await harness.shadows.createShadow(of: person, in: tag)
        let personHandle = try XCTUnwrap(person.handle)
        try await harness.ini.upsertObjectSnapshot(
            WPStoredObjectSnapshot(
                handle: personHandle,
                className: personClass,
                providerID: "test.people",
                title: "Sam Person",
                details: try PropertyListEncoder().encode(
                    TestDetailsPayload(
                        values: ["people.emails": .text("sam@purdue.edu, sam.alt@gmail.com")],
                        columns: [WPSnapshotColumn(DetailsColumnDescriptor(
                            id: "people.emails", title: "Addresses", kind: .text,
                            defaultWidth: 260, visibleByDefault: false,
                            internalOnly: true, multiValue: true))])),
                iconPNG: nil,
                capturedAt: Date()))

        let first = message("test://m/1", from: ["SAM@Purdue.edu"])
        let second = message("test://m/2", to: ["sam.alt@gmail.com"])
        let unrelated = message("test://m/3", from: ["nobody@iu.edu"])
        let data = try await harness.service.tagColumnData(
            forDisplayIn: [first, second, unrelated])

        XCTAssertEqual(data.suggestions[first.uri]?.map(\.label.name), ["Sam"])
        XCTAssertEqual(
            data.suggestions[second.uri]?.map(\.label.name), ["Sam"],
            "the person's second address, through the other subject column")
        XCTAssertNil(data.suggestions[unrelated.uri])
    }

    func testTagsWithoutRulesCostNothingAndProduceNoSuggestions() async throws {
        let harness = try await makeHarness()
        let folder = try await makeTagsFolder(harness)
        _ = try await makeTag(harness, title: "Plain", in: folder)
        let data = try await harness.service.tagColumnData(
            forDisplayIn: [message("test://m/1", from: ["sam@purdue.edu"])])
        XCTAssertTrue(data.suggestions.isEmpty)
    }
}

/// Mirrors `WPSnapshotStore`'s private details payload shape so a test can
/// write a snapshot with a specific column set.
private struct TestDetailsPayload: Codable {
    let values: [String: DetailsValue]
    let columns: [WPSnapshotColumn]
}
