import AppKit
import Foundation
import XCTest
@testable import WPSKit

/// Slices 1 and 3 of `34-mail-view-in-tag-groups.md`: routing a homogeneous
/// group's panes to the member class's provider, and feeding a split pane from
/// a selection whose rows are shadows.
///
/// `WorkspaceController`/`ContainerWindowController` live in the app target and
/// are not compiled into this bundle, so the rules they now apply live in
/// `ContainerPaneRouting` and are exercised directly here.
final class ContainerPaneRoutingTests: XCTestCase {
    private func pane(_ id: String) -> ProviderContainerPane {
        ProviderContainerPane(
            descriptor: ContainerPaneDescriptor(id: id, title: id, presentation: .split),
            makeController: { NullPaneController() })
    }

    // MARK: - Routing (§3)

    func testForeignProviderIsConsultedOnlyForAHomogeneousRegisteredMemberClass() {
        // A tag's Messages group: shell-owned container, IMAP member class.
        XCTAssertEqual(
            ContainerPaneRouting.memberProviderID(
                memberClassName: "org.wps.imap.message",
                memberClassProviderID: "org.wps.provider.imap",
                ownProviderID: "org.wps.shell"),
            "org.wps.provider.imap")

        // The Unresolved group carries no member class (`§2` Out).
        XCTAssertNil(
            ContainerPaneRouting.memberProviderID(
                memberClassName: nil,
                memberClassProviderID: nil,
                ownProviderID: "org.wps.shell"))

        // A member class no registered provider claims routes nowhere.
        XCTAssertNil(
            ContainerPaneRouting.memberProviderID(
                memberClassName: "org.wps.gone.thing",
                memberClassProviderID: nil,
                ownProviderID: "org.wps.shell"))

        // The container's own provider was already asked; never ask twice.
        XCTAssertNil(
            ContainerPaneRouting.memberProviderID(
                memberClassName: "org.wps.imap.message",
                memberClassProviderID: "org.wps.provider.imap",
                ownProviderID: "org.wps.provider.imap"))
    }

    func testOwnPanesKeepPriorityOverForeignPanesOnIDCollisions() {
        let merged = ContainerPaneRouting.merge(
            own: [pane("own.table"), pane("imap.mail")],
            foreign: [pane("imap.mail"), pane("foreign.extra")])
        XCTAssertEqual(
            merged.map(\.descriptor.id), ["own.table", "imap.mail", "foreign.extra"])
        // The surviving "imap.mail" is the container's own declaration.
        XCTAssertEqual(merged[1].descriptor.title, "imap.mail")
    }

    func testOrdinaryContainersAreUnaffected() {
        XCTAssertEqual(
            ContainerPaneRouting.merge(own: [pane("galerie.lighttable")], foreign: [])
                .map(\.descriptor.id),
            ["galerie.lighttable"])
        XCTAssertTrue(ContainerPaneRouting.merge(own: [], foreign: []).isEmpty)
    }

    // MARK: - The shadow bridge (§6)

    func testNonShadowSelectionPassesThroughUnchanged() {
        let message = TestObject(uri: ObjectURI("imap://a/mailbox/INBOX/1"))
        XCTAssertEqual(
            ContainerPaneRouting.showPlan(for: [message]), .direct(message.uri))
    }

    func testEmptyAndMultipleSelectionsShowThePlaceholder() {
        XCTAssertEqual(ContainerPaneRouting.showPlan(for: []), .placeholder)
        XCTAssertEqual(
            ContainerPaneRouting.showPlan(for: [
                TestObject(uri: ObjectURI("wps://a")), TestObject(uri: ObjectURI("wps://b")),
            ]),
            .placeholder)
    }

    func testResolvedShadowTakesTheSynchronousFastPathOnItsTarget() {
        let target = TestObject(uri: ObjectURI("imap://a/mailbox/INBOX/1"))
        let shadow = makeShadow(uri: ObjectURI("wps://shadow/1"), target: target)
        XCTAssertEqual(ContainerPaneRouting.showPlan(for: [shadow]), .direct(target.uri))
    }

    func testUnresolvedShadowAsksForOneResolution() {
        let shadow = makeShadow(uri: ObjectURI("wps://shadow/2"), target: nil)
        XCTAssertEqual(ContainerPaneRouting.showPlan(for: [shadow]), .resolve(shadow.uri))
    }

    func testStaleResolutionsAreDroppedByGenerationAndBySelection() {
        let shadow = makeShadow(uri: ObjectURI("wps://shadow/3"), target: nil)
        let other = TestObject(uri: ObjectURI("wps://shadow/4"))

        XCTAssertTrue(
            ContainerPaneRouting.resolutionIsCurrent(
                startedGeneration: 7, currentGeneration: 7,
                shadowURI: shadow.uri, selection: [shadow]))
        // A newer show was requested while this resolve was in flight — the
        // reload-driven re-show ordering of `§11`.
        XCTAssertFalse(
            ContainerPaneRouting.resolutionIsCurrent(
                startedGeneration: 7, currentGeneration: 8,
                shadowURI: shadow.uri, selection: [shadow]))
        // Same generation, but the user has since selected a different row.
        XCTAssertFalse(
            ContainerPaneRouting.resolutionIsCurrent(
                startedGeneration: 7, currentGeneration: 7,
                shadowURI: shadow.uri, selection: [other]))
        XCTAssertFalse(
            ContainerPaneRouting.resolutionIsCurrent(
                startedGeneration: 7, currentGeneration: 7,
                shadowURI: shadow.uri, selection: [shadow, other]))
    }

    // MARK: - Helpers

    private func makeShadow(uri: ObjectURI, target: WPObject?) -> WPShadow {
        WPShadow(
            recordID: "shadow-record", uri: uri, title: "Shadowed",
            targetHandle: WPHandle(rawValue: 77),
            targetState: target.map { .resolved($0) } ?? .pending(snapshot: nil))
    }
}

private final class TestObject: WPObject, @unchecked Sendable {
    init(uri: ObjectURI) {
        super.init(
            uri: uri, className: "test.object", providerID: "test.provider", title: "Test",
            capabilities: [.properties])
    }
}

@MainActor
private final class NullPaneController: ContainerPaneController {
    let view = NSView()
    func show(_ object: WPObject?) {}
}
