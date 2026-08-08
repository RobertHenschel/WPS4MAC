import Foundation
import XCTest
@testable import WPSKit

/// The shell-owned half of the object-drop decision (`ObjectDropRules`,
/// ADR-0171). Every rule here used to live inline in
/// `WorkspaceController.dropProposal`, where the app target put it out of
/// reach of this bundle; the extraction is what makes it testable, and the
/// per-object re-check inside `performDrop` now reads the same function, so
/// the hover proposal and the executed drop cannot disagree.
final class ObjectDropRulesTests: XCTestCase {

    // MARK: - Fixtures

    private func folder(
        _ name: String = "Folder", className: String = "org.wps.fs.folder"
    ) -> WPFolder {
        WPFolder(
            fileURL: URL(fileURLWithPath: "/Users/tester/WPDesktop/\(name)"),
            className: className,
            providerID: "org.wps.provider.filesystem",
            title: name,
            capabilities: [.open, .container, .shadowable, .refresh, .properties])
    }

    private func tagsFolder() -> WPFolder {
        folder("Tags", className: ObjectDropRules.tagsFolderClassName)
    }

    /// A located provider account — the `WPSlurmCluster`/`WPRTAccount`/
    /// `WPIMAPAccount` shape, and the object the owner actually dragged.
    private func account(
        _ title: String = "Quartz", template: Bool = false,
        className: String = "org.wps.slurm.cluster"
    ) -> WPAbstract {
        var capabilities: ObjectCapabilities =
            [.open, .container, .refresh, .properties, .rename, .delete, .shadowable]
        if template {
            capabilities.insert(.template)
            capabilities.subtract([.rename, .delete])
        }
        return WPAbstractFolder(
            recordID: "rec-\(title)",
            uri: WPIdentity.abstract(recordID: "rec-\(title)").uri,
            className: className,
            providerID: "org.wps.provider.slurm",
            title: title,
            capabilities: capabilities,
            abstractStyle: template ? [.template] : [])
    }

    private func shadow() -> WPShadow {
        WPShadow(
            recordID: "shadow-1",
            uri: WPIdentity.abstract(recordID: "shadow-1").uri,
            title: "RT Slack",
            targetHandle: WPHandle(rawValue: 77))
    }

    private func transientFolder() -> WPTransientFolder {
        WPTransientFolder(
            uri: ObjectURI("imap://acct/INBOX"),
            className: "org.wps.imap.mailbox",
            providerID: "org.wps.provider.imap",
            title: "INBOX",
            capabilities: [.open, .container])
    }

    private func assertOperation(
        _ actual: DropOperation?, _ expected: DropOperation?,
        _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(
            describe(actual), describe(expected), message, file: file, line: line)
    }

    private func describe(_ operation: DropOperation?) -> String {
        guard let operation else { return "askProvider" }
        switch operation {
        case .createFromTemplate: return "createFromTemplate"
        case .createShadow: return "createShadow"
        case .moveShadow: return "moveShadow"
        case .moveObject: return "moveObject"
        case .tagObject: return "tagObject"
        case .acceptContent: return "acceptContent"
        case .notAllowed: return "notAllowed"
        }
    }

    // MARK: - The new rule: an abstract object moves between containers

    /// The reported bug: "IUU" took the Slack object (a shadow, hence
    /// `moveShadow`) but refused Quartz, RT, and RT Project, which are real
    /// located abstracts and had no operation at all.
    func testALocatedAbstractMovesIntoAnOrdinaryFolder() {
        assertOperation(
            ObjectDropRules.shellOperation(
                source: account("Quartz"), createShadow: false, into: folder("IUU")),
            .moveObject)
        assertOperation(
            ObjectDropRules.shellOperation(
                source: account("RT", className: "org.wps.rt.account"),
                createShadow: false, into: folder("IUU")),
            .moveObject)
    }

    /// A move is symmetric: the same gesture carries the object back out to the
    /// desktop, which is just another `WPFolder`.
    func testAnAbstractMovesBackOutToTheDesktop() {
        assertOperation(
            ObjectDropRules.shellOperation(
                source: account("Quartz"), createShadow: false,
                into: folder("WPDesktop", className: "org.wps.fs.desktop")),
            .moveObject)
    }

    /// A record's location is a handle in the INI store, and a remote listing
    /// has nothing durable to be located in — the rule that already refused a
    /// shadow there.
    func testAnAbstractIsRefusedByATransientContainer() {
        assertOperation(
            ObjectDropRules.shellOperation(
                source: account("Quartz"), createShadow: false, into: transientFolder()),
            .notAllowed)
        assertOperation(
            ObjectDropRules.shellOperation(
                source: shadow(), createShadow: false, into: transientFolder()),
            .notAllowed)
    }

    /// Dragging a template is a **tear-off** — it creates a product and leaves
    /// the template where it is — so it must still reach the provider rather
    /// than being swallowed as a move.
    func testATemplateStillTearsOffInsteadOfMoving() {
        assertOperation(
            ObjectDropRules.shellOperation(
                source: account("Slack Archive", template: true),
                createShadow: false, into: folder("IUU")),
            nil,
            "a template gesture is the provider's to rule on")
    }

    /// A tag is an abstract too, but its membership of the protected Tags
    /// folder is what puts it in every right-click Tag submenu; relocating one
    /// would quietly empty that folder.
    func testATagDoesNotMove() {
        let tag = WPTag(
            recordID: "tag-1", title: "Purdue", handle: nil, style: [], presentation: nil,
            payload: WPTagPayload())
        assertOperation(
            ObjectDropRules.shellOperation(
                source: tag, createShadow: false, into: folder("IUU")),
            nil,
            "falls through to the provider, which refuses a non-template")
    }

    /// A filesystem object is out of scope for this cut: moving one is a real
    /// file move, not a location-handle rewrite.
    func testAFilesystemObjectIsNotMovedByThisRule() {
        assertOperation(
            ObjectDropRules.shellOperation(
                source: folder("Project Test"), createShadow: false, into: folder("IUU")),
            nil)
    }

    // MARK: - Pre-existing rules, pinned by the extraction

    func testAShadowStillMoves() {
        assertOperation(
            ObjectDropRules.shellOperation(
                source: shadow(), createShadow: false, into: folder("IUU")),
            .moveShadow)
    }

    /// Control+Shift drops a shadow rather than moving anything, and it wins
    /// over the move rule for both shadows and plain abstracts.
    func testShadowIntentWinsOverEveryMove() {
        assertOperation(
            ObjectDropRules.shellOperation(
                source: account("Quartz"), createShadow: true, into: folder("IUU")),
            .createShadow)
        assertOperation(
            ObjectDropRules.shellOperation(
                source: shadow(), createShadow: true, into: folder("IUU")),
            .createShadow)
    }

    /// The protected Tags folder takes exactly one thing — the New Tag
    /// template — and this guard must stay ahead of the move rule, or every
    /// dragged account would land in it.
    func testTheTagsFolderTakesOnlyATagTemplate() {
        let template = WPTag(
            recordID: "tag-template", title: "Tag", handle: nil, style: [.template],
            presentation: nil, payload: WPTagPayload())
        assertOperation(
            ObjectDropRules.shellOperation(
                source: template, createShadow: false, into: tagsFolder()),
            nil,
            "the shell defers to the tag provider, which creates the tag")
        assertOperation(
            ObjectDropRules.shellOperation(
                source: account("Quartz"), createShadow: false, into: tagsFolder()),
            .notAllowed)
        assertOperation(
            ObjectDropRules.shellOperation(
                source: shadow(), createShadow: false, into: tagsFolder()),
            .notAllowed)
        assertOperation(
            ObjectDropRules.shellOperation(
                source: template, createShadow: true, into: tagsFolder()),
            .notAllowed,
            "a shadow of the New Tag template is not a tag")
    }

    /// A drop into a tag — or into one of its by-type group windows — is
    /// tagging, whatever was dropped, and stays ahead of both the shadow-intent
    /// and the move rules.
    func testDroppingIntoATagOrAGroupStillTags() {
        let tag = WPTag(
            recordID: "tag-1", title: "Purdue", handle: nil, style: [], presentation: nil,
            payload: WPTagPayload())
        let group = WPTagGroup(
            tagRecordID: "tag-1", memberClassName: "WPIMAPMessage",
            displayName: "Messages", count: 3, tag: tag)
        for container in [tag as (WPObject & WPContainer), group] {
            assertOperation(
                ObjectDropRules.shellOperation(
                    source: account("Quartz"), createShadow: false, into: container),
                .tagObject)
            assertOperation(
                ObjectDropRules.shellOperation(
                    source: account("Quartz"), createShadow: true, into: container),
                .tagObject,
                "Control+Shift into a tag is still tagging (`30` owner decision 5)")
            assertOperation(
                ObjectDropRules.shellOperation(
                    source: account("Slack Archive", template: true),
                    createShadow: false, into: container),
                .notAllowed,
                "a template that rode along in the selection must not become membership")
        }
    }

    /// The rule matches `WPTag`/`WPTagGroup` by class name so the file stays
    /// dependency-free. That is only correct while the real objects carry those
    /// names, which is what this pins.
    func testTheClassNameMatchAgreesWithTheRealShellObjects() {
        let tag = WPTag(
            recordID: "tag-1", title: "Purdue", handle: nil, style: [], presentation: nil,
            payload: WPTagPayload())
        XCTAssertEqual(tag.className, ShellClassName.tag)
        XCTAssertEqual(
            WPTagGroup(
                tagRecordID: "tag-1", memberClassName: nil, displayName: "Unresolved",
                count: 1, tag: tag).className,
            ShellClassName.tagGroup)
    }

    // MARK: - What a drop produced

    /// Only a genuine single creation may open an inline rename. A relocated
    /// record keeps its URI, which is exactly how a move is recognized — the
    /// "it drops, then goes into rename state" wart the owner reported.
    func testOnlyASingleCreationOpensAnInlineRename() {
        let moved = account("Quartz")
        let fresh = account("New Search")

        XCTAssertFalse(
            ObjectDropOutcome(objects: [moved], relocated: [moved.uri]).isSingleCreation,
            "a move must not pop a rename editor")
        XCTAssertTrue(ObjectDropOutcome(objects: [fresh]).isSingleCreation)
        XCTAssertFalse(
            ObjectDropOutcome(objects: [fresh, moved], relocated: [moved.uri])
                .isSingleCreation,
            "a multi-object drop has no single object to name")
        XCTAssertFalse(ObjectDropOutcome().isSingleCreation)
    }

    func testOnlyTheTwoMoveOperationsRelocate() {
        XCTAssertTrue(ObjectDropRules.relocates(.moveObject))
        XCTAssertTrue(ObjectDropRules.relocates(.moveShadow))
        for operation: DropOperation in [
            .createFromTemplate, .createShadow, .tagObject, .acceptContent, .notAllowed,
        ] {
            XCTAssertFalse(ObjectDropRules.relocates(operation), describe(operation))
        }
    }

    /// Appending `moveObject` keeps every pre-existing case's tag, so built
    /// `.wpsprovider` bundles stay binary-compatible and the ADR-0062 lockstep
    /// bump is not triggered.
    func testAddingTheMoveOperationDidNotBumpTheProviderAPI() {
        XCTAssertEqual(WPSKitInfo.apiVersion, 9)
    }
}
