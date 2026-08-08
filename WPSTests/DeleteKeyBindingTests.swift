import AppKit
import Foundation
import XCTest
@testable import WPSKit

/// The Delete-key rule shared by the icon canvas and the Details list. The
/// views themselves live in the app target, so the decisions they now make —
/// which keystroke counts, and which command it performs over a selection —
/// are exercised here directly.
final class DeleteKeyBindingTests: XCTestCase {
    private let trash = ProviderObjectCommand(
        id: "imap.message.trash", title: "Move to Trash", isOpenVariant: false,
        isDeleteKeyDefault: true)
    private let archive = ProviderObjectCommand(
        id: "imap.message.archive", title: "Archive", isOpenVariant: false)

    // MARK: - Which keystroke

    func testOnlyUnmodifiedDeleteAndForwardDeleteCount() {
        XCTAssertTrue(DeleteKeyBinding.isDeleteKey(keyCode: 51, modifiers: []))
        XCTAssertTrue(DeleteKeyBinding.isDeleteKey(keyCode: 117, modifiers: []))
        // Caps lock / numeric-pad style flags are not chords and must not
        // disarm the key.
        XCTAssertTrue(DeleteKeyBinding.isDeleteKey(keyCode: 51, modifiers: [.capsLock]))

        // Any real chord belongs to whoever else claims it — ⌥⌫ is a text
        // gesture and must never throw mail away.
        for chord: NSEvent.ModifierFlags in [.command, .control, .option, .shift] {
            XCTAssertFalse(
                DeleteKeyBinding.isDeleteKey(keyCode: 51, modifiers: chord),
                "\(chord) must not trigger Delete")
        }
        // Ordinary typing stays type-ahead.
        XCTAssertFalse(DeleteKeyBinding.isDeleteKey(keyCode: 0, modifiers: []))
    }

    // MARK: - Which command

    func testSingleSelectionResolvesTheOptedInCommand() {
        let message = stub("imap://a/mailbox/INBOX/1")
        XCTAssertEqual(
            DeleteKeyBinding.command(
                for: [message], commands: [message.uri: [archive, trash]], busy: [])?.id,
            trash.id)
    }

    func testObjectWithoutAnOptedInCommandLeavesTheKeystrokeAlone() {
        let file = stub("file:///Users/me/notes.txt")
        // Archive alone never claims the key; nor does an empty command list.
        XCTAssertNil(DeleteKeyBinding.command(
            for: [file], commands: [file.uri: [archive]], busy: []))
        XCTAssertNil(DeleteKeyBinding.command(for: [file], commands: [:], busy: []))
        XCTAssertNil(DeleteKeyBinding.command(for: [], commands: [:], busy: []))
    }

    func testHomogeneousMultiSelectionResolvesOneCommandForAllRows() {
        let first = stub("imap://a/mailbox/INBOX/1")
        let second = stub("imap://a/mailbox/INBOX/2")
        XCTAssertEqual(
            DeleteKeyBinding.command(
                for: [first, second],
                commands: [first.uri: [trash], second.uri: [trash]], busy: [])?.id,
            trash.id)
    }

    /// One keystroke must never mean two different things, and must never be
    /// applied to only part of what is selected.
    func testMixedSelectionIsRefusedEntirely() {
        let message = stub("imap://a/mailbox/INBOX/1")
        let file = stub("file:///Users/me/notes.txt")
        let otherTrash = ProviderObjectCommand(
            id: "other.provider.trash", title: "Move to Trash", isOpenVariant: false,
            isDeleteKeyDefault: true)

        // A row that offers nothing kills the whole keystroke.
        XCTAssertNil(DeleteKeyBinding.command(
            for: [message, file], commands: [message.uri: [trash]], busy: []))
        // Two providers' delete-key commands are still two different verbs.
        XCTAssertNil(DeleteKeyBinding.command(
            for: [message, file],
            commands: [message.uri: [trash], file.uri: [otherTrash]], busy: []))
    }

    func testABusyRowSuppressesTheWholeKeystroke() {
        let first = stub("imap://a/mailbox/INBOX/1")
        let second = stub("imap://a/mailbox/INBOX/2")
        XCTAssertNil(DeleteKeyBinding.command(
            for: [first, second],
            commands: [first.uri: [trash], second.uri: [trash]], busy: [second.uri]))
    }

    /// The kit refuses the flag on an Open variant, so a provider cannot
    /// accidentally bind the Delete key to a navigation.
    func testOpenVariantsCannotClaimTheDeleteKey() {
        let openVariant = ProviderObjectCommand(
            id: "open.something", title: "Open in Viewer", isOpenVariant: true,
            isDeleteKeyDefault: true)
        XCTAssertFalse(openVariant.isDeleteKeyDefault)
        let object = stub("wps://thing/1")
        XCTAssertNil(DeleteKeyBinding.command(
            for: [object], commands: [object.uri: [openVariant]], busy: []))
    }

    private func stub(_ uri: String) -> WPObject {
        DeleteKeyTestObject(uri: ObjectURI(uri))
    }
}

private final class DeleteKeyTestObject: WPObject, @unchecked Sendable {
    init(uri: ObjectURI) {
        super.init(
            uri: uri, className: "test.object", providerID: "test.provider", title: "Test",
            capabilities: [.properties])
    }
}
