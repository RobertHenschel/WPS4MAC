import XCTest
@testable import WPSKit

/// The pure half of Mail View's thread scope (`38-thread-scope-in-mail-view.md
/// §5`): what is in scope, whether a settled selection establishes one, how the
/// container's own rows and the members fetched from elsewhere combine, and
/// what the bar says.
final class RelationScopeTests: XCTestCase {
    private let threadRelation = ObjectRelation(
        name: "Thread", keyColumnID: "imap.thread",
        secondaryKeyColumnID: "imap.thread.subject",
        corroborationColumnID: "imap.thread.participants",
        contextColumnID: "imap.folder")

    /// The pre-`§20` shape — a fallback with no corroboration gate — kept
    /// because a provider may declare exactly that, and the ungated behavior
    /// must survive unchanged.
    private let ungatedRelation = ObjectRelation(
        name: "Thread", keyColumnID: "imap.thread",
        secondaryKeyColumnID: "imap.thread.subject",
        contextColumnID: "imap.folder")

    private func scope(
        key: String = "root@example.com", secondaryKey: String? = nil,
        corroboration: Set<String>? = nil
    ) -> RelationScope {
        RelationScope(
            relationName: "Thread", keyColumnID: "imap.thread", key: key,
            secondaryKeyColumnID: secondaryKey != nil ? "imap.thread.subject" : nil,
            secondaryKey: secondaryKey,
            corroborationColumnID:
                corroboration != nil ? "imap.thread.participants" : nil,
            corroborationTokens: corroboration ?? [],
            anchorURI: ObjectURI("imap://a/mailbox/INBOX/message/1"),
            contextColumnID: "imap.folder")
    }

    // MARK: - Membership

    func testScopeContainsExactlyTheSameKey() {
        let scope = scope()
        XCTAssertTrue(scope.contains(.text("root@example.com")))
        XCTAssertFalse(scope.contains(.text("other@example.com")))
    }

    /// A Message-ID is an identifier, not a search term: unlike `FindFilter`
    /// this never does substring or glob matching, so a key that merely
    /// contains another cannot drag an unrelated thread in.
    func testScopeIsExactNotSubstring() {
        let scope = scope(key: "abc@example.com")
        XCTAssertFalse(scope.contains(.text("xabc@example.com")))
        XCTAssertFalse(scope.contains(.text("abc@example.co")))
    }

    /// The same reading `FindFilter` gives "show me the ones where this says X"
    /// — and the reason messages with *no* key do not collapse into one bogus
    /// thread together.
    func testKeylessRowsAreOutOfScope() {
        let scope = scope()
        XCTAssertFalse(scope.contains(.none))
        XCTAssertFalse(scope.contains(.text("")))
        XCTAssertFalse(scope.contains(.text("   ")))
    }

    /// A value of the wrong case is not mis-compared into the thread.
    func testNonTextValuesAreOutOfScope() {
        let scope = scope(key: "5")
        XCTAssertFalse(scope.contains(.number(5, display: "5")))
        XCTAssertFalse(scope.contains(.byteSize(5)))
        XCTAssertFalse(scope.contains(.date(Date(timeIntervalSince1970: 5))))
    }

    func testKeyIsWhitespaceTrimmed() {
        XCTAssertEqual(RelationScoping.key(from: .text("  root@x  ")), "root@x")
        XCTAssertNil(RelationScoping.key(from: .text("   ")))
        XCTAssertNil(RelationScoping.key(from: .none))
        XCTAssertTrue(scope(key: "root@x").contains(.text(" root@x ")))
    }

    /// The `38 §17` case, at the shell layer: a reply whose phone client wrote
    /// no threading headers keys to its own id, and joins the scope through the
    /// subject fallback alone. (Ungated — no corroboration column declared.)
    func testARowJoinsThroughTheSecondaryKeyWhenPrimaryDiffers() {
        let scope = scope(key: "root@gmail", secondaryKey: "2-3 slides?")
        XCTAssertTrue(scope.contains(
            .text("reply-own-id@android"), secondaryValue: .text("2-3 slides?")))
        XCTAssertFalse(scope.contains(
            .text("reply-own-id@android"), secondaryValue: .text("budget")))
        XCTAssertFalse(scope.contains(
            .text("reply-own-id@android"), secondaryValue: .none))
        // A scope with no fallback keeps the strict single-key behavior.
        XCTAssertFalse(self.scope(key: "root@gmail").contains(
            .text("reply-own-id@android"), secondaryValue: .text("2-3 slides?")))
    }

    /// **The `38 §20` case:** a corroborated scope subject-joins only rows that
    /// share a token — for IMAP, a correspondent. The report behind this: 136
    /// account-wide messages titled "ThinLinc Evaluation" from unrelated
    /// organizations, welded into one pseudo-thread by the subject alone.
    func testAGatedFallbackAlsoNeedsASharedCorroborationToken() {
        let scope = scope(
            key: "root@deloitte", secondaryKey: "thinlinc evaluation",
            corroboration: ["andlarue@deloitte.com", "mrpetrillo@deloitte.com"])
        // Same normalized subject, shared correspondent → in the thread.
        XCTAssertTrue(scope.contains(
            .text("other@deloitte"), secondaryValue: .text("thinlinc evaluation"),
            corroborationValue: .text("andlarue@deloitte.com akshitij@deloitte.com")))
        // Same normalized subject, disjoint correspondents — a *different*
        // evaluation — stays out.
        XCTAssertFalse(scope.contains(
            .text("other@cendio"), secondaryValue: .text("thinlinc evaluation"),
            corroborationValue: .text("contact@cendio.com raimondo@cendio.com")))
        // A row with no tokens corroborates nothing (the missing-value rule).
        XCTAssertFalse(scope.contains(
            .text("other@nowhere"), secondaryValue: .text("thinlinc evaluation"),
            corroborationValue: .none))
        // The primary key is never gated: a message that names the thread's
        // ids is in the thread, whoever it is from.
        XCTAssertTrue(scope.contains(
            .text("root@deloitte"), secondaryValue: .none, corroborationValue: .none))
    }

    // MARK: - Establishing a scope

    func testSettledSingleSelectionEstablishesAScope() {
        let established = RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/1"),
            keyValue: .text("root@x"), secondaryKeyValue: .text("2-3 slides?"),
            corroborationValue: .text("chris@x pat@y"),
            selectionCount: 1, suppressed: nil)
        XCTAssertEqual(established?.key, "root@x")
        XCTAssertEqual(established?.relationName, "Thread")
        XCTAssertEqual(established?.keyColumnID, "imap.thread")
        XCTAssertEqual(established?.secondaryKeyColumnID, "imap.thread.subject")
        XCTAssertEqual(established?.secondaryKey, "2-3 slides?")
        XCTAssertEqual(established?.corroborationColumnID, "imap.thread.participants")
        XCTAssertEqual(established?.corroborationTokens, ["chris@x", "pat@y"])
        XCTAssertEqual(established?.contextColumnID, "imap.folder")
        XCTAssertEqual(established?.anchorURI, ObjectURI("imap://a/m/1"))
    }

    /// An anchor with no subject must not subject-join anything: the fallback
    /// key vanishes from the scope entirely, column and all.
    func testAnAnchorWithoutASecondaryValueDropsTheFallback() {
        let established = RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/1"),
            keyValue: .text("root@x"), secondaryKeyValue: .none,
            corroborationValue: .text("chris@x"),
            selectionCount: 1, suppressed: nil)
        XCTAssertEqual(established?.key, "root@x")
        XCTAssertNil(established?.secondaryKeyColumnID)
        XCTAssertNil(established?.secondaryKey)
        // Corroboration without a fallback to gate is meaningless carriage.
        XCTAssertNil(established?.corroborationColumnID)
        XCTAssertEqual(established?.corroborationTokens, [])
    }

    /// The `38 §20` complement: a gated relation whose anchor has nothing to
    /// corroborate *with* drops the fallback whole — a note-to-self (every
    /// correspondent an own address) must not subject-join anything, and every
    /// consumer degrades to the strict primary key together.
    func testAnAnchorWithoutCorroborationTokensDropsTheGatedFallback() {
        let established = RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/1"),
            keyValue: .text("root@x"), secondaryKeyValue: .text("2-3 slides?"),
            corroborationValue: .none,
            selectionCount: 1, suppressed: nil)
        XCTAssertEqual(established?.key, "root@x")
        XCTAssertNil(established?.secondaryKeyColumnID)
        XCTAssertNil(established?.secondaryKey)
        XCTAssertNil(established?.corroborationColumnID)
        XCTAssertEqual(established?.corroborationTokens, [])
        // An *ungated* relation keeps its fallback with no tokens anywhere —
        // the pre-`§20` behavior, unchanged.
        let ungated = RelationScoping.scope(
            relation: ungatedRelation, anchorURI: ObjectURI("imap://a/m/1"),
            keyValue: .text("root@x"), secondaryKeyValue: .text("2-3 slides?"),
            selectionCount: 1, suppressed: nil)
        XCTAssertEqual(ungated?.secondaryKey, "2-3 slides?")
        XCTAssertNil(ungated?.corroborationColumnID)
    }

    /// Selecting several rows to drag them onto a tag must not disturb what is
    /// on screen mid-gesture (`38 §9.1`) — nil means "leave the scope alone",
    /// not "clear it".
    func testMultiSelectionDoesNotEstablishAScope() {
        XCTAssertNil(RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/1"),
            keyValue: .text("root@x"), selectionCount: 3, suppressed: nil))
        XCTAssertNil(RelationScoping.scope(
            relation: threadRelation, anchorURI: nil,
            keyValue: .none, selectionCount: 0, suppressed: nil))
    }

    /// Every other provider's objects leave the window alone entirely.
    func testAClassWithNoRelationNeverScopes() {
        XCTAssertNil(RelationScoping.scope(
            relation: nil, anchorURI: ObjectURI("file:///tmp/x"),
            keyValue: .text("anything"), selectionCount: 1, suppressed: nil))
    }

    func testAKeylessObjectNeverScopes() {
        XCTAssertNil(RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/1"),
            keyValue: .none, selectionCount: 1, suppressed: nil))
    }

    /// The heart of Escape (`38 §3.6`): the anchor is still selected after the
    /// scope is dismissed, so without suppression it would re-scope instantly.
    func testTheDismissedScopeDoesNotReScope() {
        XCTAssertNil(RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/1"),
            keyValue: .text("root@x"), selectionCount: 1,
            suppressed: scope(key: "root@x")))
    }

    /// With the subject fallback, two members of one displayed thread can carry
    /// different primary keys (`38 §17`) — Escape must hold across all of them,
    /// or clicking the other member straight after Escape re-narrows. Under
    /// `§20` the members of one displayed group corroborate by construction —
    /// they shared a participant to be displayed together at all.
    func testSuppressionCoversTheWholeSubjectJoinedGroup() {
        XCTAssertNil(RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/2"),
            keyValue: .text("reply-own-id@android"),
            secondaryKeyValue: .text("2-3 slides?"),
            corroborationValue: .text("chris@x"),
            selectionCount: 1,
            suppressed: scope(
                key: "root@gmail", secondaryKey: "2-3 slides?",
                corroboration: ["chris@x"])))
    }

    /// …but suppression is per group, so moving to another thread scopes again
    /// — including a same-subject thread with *other people* in it, which
    /// `§20` makes a different group.
    func testADifferentGroupScopesDespiteSuppression() {
        let established = RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/2"),
            keyValue: .text("other@x"), secondaryKeyValue: .text("budget"),
            corroborationValue: .text("pat@y"),
            selectionCount: 1,
            suppressed: scope(
                key: "root@x", secondaryKey: "2-3 slides?",
                corroboration: ["chris@x"]))
        XCTAssertEqual(established?.key, "other@x")
        let sameSubjectOtherPeople = RelationScoping.scope(
            relation: threadRelation, anchorURI: ObjectURI("imap://a/m/3"),
            keyValue: .text("root@cendio"),
            secondaryKeyValue: .text("thinlinc evaluation"),
            corroborationValue: .text("contact@cendio.com"),
            selectionCount: 1,
            suppressed: scope(
                key: "root@deloitte", secondaryKey: "thinlinc evaluation",
                corroboration: ["andlarue@deloitte.com"]))
        XCTAssertEqual(sameSubjectOtherPeople?.key, "root@cendio")
    }

    // MARK: - Group identity (`sameGroup`)

    func testSameGroupByPrimaryOrSecondaryKey() {
        let anchor = scope(key: "root@gmail", secondaryKey: "2-3 slides?")
        XCTAssertTrue(RelationScoping.sameGroup(
            anchor, scope(key: "root@gmail", secondaryKey: nil)))
        XCTAssertTrue(RelationScoping.sameGroup(
            anchor, scope(key: "reply@android", secondaryKey: "2-3 slides?")))
        XCTAssertFalse(RelationScoping.sameGroup(
            anchor, scope(key: "reply@android", secondaryKey: "budget")))
        XCTAssertFalse(RelationScoping.sameGroup(nil, anchor))
        // Two scopes with no fallback at all compare by primary key only —
        // nil secondaries must never count as "equal".
        XCTAssertFalse(RelationScoping.sameGroup(
            scope(key: "a@x"), scope(key: "b@x")))
    }

    /// `38 §20`: two same-subject scopes are one group only when their anchors
    /// share a corroboration token — clicking from a Deloitte "ThinLinc
    /// Evaluation" to a Cendio one must re-scope, not sit on the old thread.
    func testSameGroupGatedByCorroboration() {
        let deloitte = scope(
            key: "root@deloitte", secondaryKey: "thinlinc evaluation",
            corroboration: ["andlarue@deloitte.com"])
        XCTAssertFalse(RelationScoping.sameGroup(
            deloitte,
            scope(
                key: "root@cendio", secondaryKey: "thinlinc evaluation",
                corroboration: ["contact@cendio.com"])))
        XCTAssertTrue(RelationScoping.sameGroup(
            deloitte,
            scope(
                key: "reply@deloitte", secondaryKey: "thinlinc evaluation",
                corroboration: ["andlarue@deloitte.com", "akshitij@deloitte.com"])))
        // Primary-key equality still needs no corroboration at all.
        XCTAssertTrue(RelationScoping.sameGroup(
            deloitte, scope(key: "root@deloitte")))
    }

    // MARK: - Union of local and foreign members

    private struct Row: Equatable {
        let uri: ObjectURI
    }

    func testUnionKeepsLocalRowsFirstAndDedupesByURI() {
        let local = [Row(uri: ObjectURI("imap://a/INBOX/1")), Row(uri: ObjectURI("imap://a/INBOX/2"))]
        let foreign = [
            // The anchor's own mailbox is searched too, so an overlap is
            // normal rather than exceptional.
            Row(uri: ObjectURI("imap://a/INBOX/2")),
            Row(uri: ObjectURI("imap://a/Sent/9")),
        ]
        XCTAssertEqual(
            RelationScoping.union(local: local, foreign: foreign) { $0.uri },
            local + [Row(uri: ObjectURI("imap://a/Sent/9"))])
    }

    func testUnionWithNoForeignMembersIsTheLocalRows() {
        let local = [Row(uri: ObjectURI("imap://a/INBOX/1"))]
        XCTAssertEqual(
            RelationScoping.union(local: local, foreign: []) { $0.uri }, local)
    }

    func testUnionDedupesWithinTheForeignBatchToo() {
        let duplicate = Row(uri: ObjectURI("imap://a/Sent/9"))
        XCTAssertEqual(
            RelationScoping.union(local: [], foreign: [duplicate, duplicate]) { $0.uri },
            [duplicate])
    }

    // MARK: - What a reload does to the scope (`38 §19`)

    private let anchorURI = ObjectURI("imap://a/mailbox/INBOX/message/1")
    private let siblingURI = ObjectURI("imap://a/mailbox/INBOX/message/2")
    private let trashedCopyURI = ObjectURI("imap://a/mailbox/INBOX.Trash/message/1")

    /// The anchor is still listed: a reload for any other reason — new mail,
    /// a tag change, ⌘R — must not disturb what is on screen.
    func testReloadKeepsAScopeWhoseAnchorIsStillListed() {
        XCTAssertEqual(
            RelationScoping.reloadOutcome(
                scope: scope(), listedBefore: [anchorURI, siblingURI],
                listedAfter: [anchorURI], survivingLocalURIs: [anchorURI]),
            .keep)
    }

    /// Move to Trash on the only message in the thread: the window widens back
    /// to the whole folder rather than sitting on a message it no longer lists.
    func testTrashingTheOnlyScopedMessageClearsTheScope() {
        XCTAssertEqual(
            RelationScoping.reloadOutcome(
                scope: scope(), listedBefore: [anchorURI], listedAfter: [],
                survivingLocalURIs: []),
            .clear)
    }

    /// **The reported case, precisely.** The member search had already found the
    /// message at its new Trash URI, so the group is *not* empty on screen — and
    /// the scope must clear anyway. A moved message keeps its thread key, so a
    /// survivor test that counted the overlay would hold the window narrowed to
    /// the very message that was just trashed. Hence the signature: survivors
    /// are the container's own rows, and the Trash copy, living only in the
    /// overlay, can appear in neither argument.
    func testTheTrashedCopyInTheOverlayIsNotASurvivor() {
        XCTAssertEqual(
            RelationScoping.reloadOutcome(
                scope: scope(), listedBefore: [anchorURI, siblingURI],
                listedAfter: [siblingURI], survivingLocalURIs: []),
            .clear)
    }

    /// A thread with another message still in this mailbox stays narrowed: only
    /// the anchor's stale overlay copy goes.
    func testTrashingTheAnchorOfALargerThreadOnlyDropsItsGhost() {
        XCTAssertEqual(
            RelationScoping.reloadOutcome(
                scope: scope(), listedBefore: [anchorURI, siblingURI],
                listedAfter: [siblingURI], survivingLocalURIs: [siblingURI]),
            .dropAnchorGhost)
    }

    /// A foreign member — a Sent reply on screen through the overlay — was
    /// never in this container's listing, so trashing *it* leaves the scope
    /// alone. Absence is not the signal; leaving is.
    func testTrashingAForeignMemberDoesNotTouchTheScope() {
        XCTAssertEqual(
            RelationScoping.reloadOutcome(
                scope: scope(), listedBefore: [siblingURI], listedAfter: [siblingURI],
                survivingLocalURIs: [siblingURI]),
            .keep)
    }

    /// The trashed copy surfacing in the listing of the Trash mailbox's own
    /// window is a different object entirely — no scope, nothing to reconcile.
    func testNoScopeMeansNothingToReconcile() {
        XCTAssertEqual(
            RelationScoping.reloadOutcome(
                scope: nil, listedBefore: [anchorURI], listedAfter: [trashedCopyURI],
                survivingLocalURIs: []),
            .keep)
    }

    // MARK: - The bar's count phrase

    func testCountPhraseNamesTheMemberClassAndTheForeignShare() {
        XCTAssertEqual(
            RelationScoping.countPhrase(total: 7, foreign: 3, noun: "Message"),
            "7 messages · 3 from other folders")
    }

    /// "0 from other folders" is noise; the clause is omitted entirely.
    func testCountPhraseOmitsTheForeignClauseWhenThereIsNone() {
        XCTAssertEqual(
            RelationScoping.countPhrase(total: 4, foreign: 0, noun: "Message"),
            "4 messages")
    }

    func testCountPhraseSingularAndFallbackNoun() {
        XCTAssertEqual(
            RelationScoping.countPhrase(total: 1, foreign: 0, noun: "Message"), "1 message")
        XCTAssertEqual(RelationScoping.countPhrase(total: 2, foreign: 0, noun: nil), "2 items")
        XCTAssertEqual(RelationScoping.countPhrase(total: 2, foreign: 0, noun: ""), "2 items")
    }
}
