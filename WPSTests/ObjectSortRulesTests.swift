import Foundation
import XCTest
@testable import WPSKit

/// How a container's children are ordered (`53-folder-sort-attributes.md`).
///
/// The whole point of extracting `ObjectSortRules` is that this rule set used
/// to live inline in `ContainerWindowController.displayLoadedObjects` and in
/// `WarpCenterHostingRules.sorted` — one in an app-target `@MainActor`
/// controller this bundle cannot compile, the other pinned only for the
/// alphabetical behaviour plan 53 replaces. Every resolution and comparison
/// rule is covered here directly.
final class ObjectSortRulesTests: XCTestCase {

    // MARK: - Fixtures

    /// A transient message-ish object answering one date column and one text
    /// column, so a column sort has something real to read.
    private final class TestMessage: WPTransient, @unchecked Sendable {
        let date: Date?
        let from: String?

        init(
            _ title: String, date: Date? = nil, from: String? = nil,
            className: String = "org.wps.imap.message",
            uri: String? = nil
        ) {
            self.date = date
            self.from = from
            super.init(
                uri: ObjectURI(uri ?? "imap://acct/INBOX/\(title)"),
                className: className,
                providerID: "org.wps.provider.imap",
                title: title,
                capabilities: [.open])
        }

        override func detailsValue(for columnID: String) -> DetailsValue {
            switch columnID {
            case Column.date: return date.map { .date($0) } ?? .none
            case Column.from: return from.map { .text($0) } ?? .none
            default: return .none
            }
        }
    }

    private enum Column {
        static let date = "imap.date"
        static let from = "imap.from"
        static let subject = "imap.subject"
        static let thread = "imap.thread"
    }

    /// IMAP's real declaration shape: Date carries `defaultSort: .descending`,
    /// and the thread key is `internalOnly`.
    private func imapColumns() -> [DetailsColumnDescriptor] {
        [
            DetailsColumnDescriptor(
                id: Column.from, title: "From", kind: .text,
                defaultWidth: 180, visibleByDefault: true),
            DetailsColumnDescriptor(
                id: Column.date, title: "Date", kind: .date,
                defaultWidth: 150, visibleByDefault: true, defaultSort: .descending),
            DetailsColumnDescriptor(
                id: Column.subject, title: "Subject", kind: .text,
                defaultWidth: 240, visibleByDefault: true),
            DetailsColumnDescriptor(
                id: Column.thread, title: "Thread", kind: .text,
                defaultWidth: 10, visibleByDefault: false, internalOnly: true),
        ]
    }

    /// A filesystem folder's shape: columns, but none declaring a default sort.
    private func fileSystemColumns() -> [DetailsColumnDescriptor] {
        [
            DetailsColumnDescriptor(
                id: "fs.size", title: "Size", kind: .byteSize,
                defaultWidth: 90, visibleByDefault: true),
            DetailsColumnDescriptor(
                id: "fs.modified", title: "Date Modified", kind: .date,
                defaultWidth: 150, visibleByDefault: true),
        ]
    }

    private func date(_ day: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(day) * 86_400)
    }

    // MARK: - The persisted spelling

    func testParseCoversEveryKeySpellingAndRejectsGarbage() {
        XCTAssertEqual(ObjectSortRules.parse("manual"), .manual)
        XCTAssertEqual(ObjectSortRules.parse("name"), .attribute(.name))
        XCTAssertEqual(ObjectSortRules.parse("type"), .attribute(.objectClass))
        XCTAssertEqual(
            ObjectSortRules.parse("column:imap.date"), .attribute(.column("imap.date")))
        // A column id may itself contain a colon (`notion.prop.A:B`) — only the
        // first separator is consumed.
        XCTAssertEqual(
            ObjectSortRules.parse("column:notion.prop.A:B"),
            .attribute(.column("notion.prop.A:B")))
        XCTAssertNil(ObjectSortRules.parse(nil))
        XCTAssertNil(ObjectSortRules.parse(""))
        XCTAssertNil(ObjectSortRules.parse("column:"))
        XCTAssertNil(ObjectSortRules.parse("nonsense"))
    }

    func testPersistedKeyRoundTripsThroughParse() {
        for attribute: ObjectSortRules.Attribute in [
            .name, .objectClass, .column("imap.date"), .column("wps.col.updated"),
        ] {
            XCTAssertEqual(
                ObjectSortRules.parse(ObjectSortRules.persistedKey(for: attribute)),
                .attribute(attribute))
        }
    }

    // MARK: - Resolution

    /// The motivating case: an IMAP mailbox nobody has configured sorts by the
    /// column IMAP already declares, newest first — with no shell knowledge of
    /// IMAP and no provider edit.
    func testUnconfiguredContainerAdoptsTheClassDeclaredSort() {
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: nil, ascending: true, columns: imapColumns(),
                isLiveResultContainer: false),
            .key(.init(.column(Column.date), ascending: false)))
    }

    /// A real Manual choice is honoured everywhere. This is safe *only* because
    /// the value reaching here was written under plan 53's new EA key
    /// (ADR-0173): the pre-plan-53 key was written on every save, so a
    /// `"manual"` under **it** carries no information — that disambiguation
    /// happens in `FolderEA.init(from:)`, not here, which is why this function
    /// needs no notion of container kind at all.
    func testStoredManualIsAlwaysHonoured() {
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: "manual", ascending: true, columns: imapColumns(),
                isLiveResultContainer: false),
            .manual)
    }

    /// A plain folder is untouched by this plan: no declaration, so it stays
    /// manual exactly as before.
    func testPlainFolderWithNoDeclarationStaysManual() {
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: nil, ascending: true, columns: fileSystemColumns(),
                isLiveResultContainer: false),
            .manual)
    }

    func testExplicitKeyBeatsTheClassDefaultAndKeepsItsDirection() {
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: "column:\(Column.from)", ascending: true, columns: imapColumns(),
                isLiveResultContainer: false),
            .key(.init(.column(Column.from), ascending: true)))
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: "name", ascending: false, columns: imapColumns(),
                isLiveResultContainer: false),
            .key(.init(.name, ascending: false)))
    }

    /// A provider that stops declaring a column must not leave a container
    /// sorting every row `.none`; the resolution is total.
    func testUnknownColumnIDFallsBackToTheClassDefault() {
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: "column:imap.gone", ascending: true, columns: imapColumns(),
                isLiveResultContainer: false),
            .key(.init(.column(Column.date), ascending: false)))
        // …and to manual where there is no declaration either.
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: "column:fs.gone", ascending: true, columns: fileSystemColumns(),
                isLiveResultContainer: false),
            .manual)
    }

    /// Universal columns resolve off `WPObject` itself, so they are valid keys
    /// in any container regardless of what its providers declare — but Icon,
    /// which has no kind, is never sortable.
    func testUniversalColumnsAreValidKeysExceptIcon() {
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: "column:wps.col.updated", ascending: false,
                columns: fileSystemColumns(), isLiveResultContainer: false),
            .key(.init(.column("wps.col.updated"), ascending: false)))
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: "column:wps.col.icon", ascending: true,
                columns: fileSystemColumns(), isLiveResultContainer: false),
            .manual)
    }

    /// `48 §6` parity: a mixed result listing sorts Updated-descending rather
    /// than adopting one member class's declaration, which would re-clump every
    /// row that declaration does not cover.
    func testLiveResultContainerSortsUpdatedDescendingOverAnyDeclaration() {
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: nil, ascending: true, columns: imapColumns(),
                isLiveResultContainer: true),
            .key(.init(.column(DetailsUniversalColumn.updated.id), ascending: false)))
    }

    /// The first declaration wins in a heterogeneous listing — the existing
    /// `DetailsListColumns.defaultSort` rule, kept identical on purpose.
    func testFirstDeclaredDefaultSortWins() {
        let columns = fileSystemColumns() + imapColumns() + [
            DetailsColumnDescriptor(
                id: "slack.ts", title: "Sent", kind: .date,
                defaultWidth: 150, visibleByDefault: true, defaultSort: .ascending)
        ]
        XCTAssertEqual(
            ObjectSortRules.resolve(
                sortKey: nil, ascending: true, columns: columns,
                isLiveResultContainer: false),
            .key(.init(.column(Column.date), ascending: false)))
    }

    /// **The desktop must not start sorting by mail date.** A container's column
    /// universe includes columns contributed by its *children's* providers and,
    /// for a shadow, by the target's persisted snapshot — and the owner's
    /// desktop holds an INBOX shadow, so IMAP's columns really do appear there.
    ///
    /// Two independent things keep the desktop unsorted, and this pins the
    /// non-obvious one: `WPSnapshotColumn` does not round-trip `defaultSort`,
    /// so a snapshot-derived descriptor can never be a class default. (The
    /// other is that IMAP returns no columns at all when asked about a foreign
    /// container.) If snapshots ever learn to carry `defaultSort`, this test
    /// fails — which is the point, because the alternative is the owner's
    /// desktop silently reordering itself.
    func testSnapshotDerivedColumnsCannotBecomeAClassDefault() {
        let declared = DetailsColumnDescriptor(
            id: Column.date, title: "Date", kind: .date,
            defaultWidth: 150, visibleByDefault: true, defaultSort: .descending)
        let throughSnapshot = WPSnapshotColumn(declared).descriptor
        XCTAssertNil(
            throughSnapshot.defaultSort,
            "a snapshot column must not carry a sort declaration across")
        XCTAssertEqual(
            ObjectSortRules.classDefault(
                columns: fileSystemColumns() + [throughSnapshot],
                isLiveResultContainer: false),
            .manual)
    }

    /// The legacy-key disambiguation that replaces the plan's §4.1 heuristic
    /// (ADR-0173). A pre-plan-53 EA always carried a literal `sortKey`, so
    /// `"manual"` there must not suppress the class default — while `"name"`
    /// and `"type"`, which could only have come from the Sort page, survive.
    func testLegacySortKeyIsAdoptedOnlyWhenItWasUnambiguous() throws {
        func decode(legacy: String?, attribute: String? = nil) throws -> FolderEA {
            var plist: [String: Any] = ["iconSize": 48, "sortAscending": true]
            if let legacy { plist["sortKey"] = legacy }
            if let attribute { plist["sortAttribute"] = attribute }
            let data = try PropertyListSerialization.data(
                fromPropertyList: plist, format: .binary, options: 0)
            return try PropertyListDecoder().decode(FolderEA.self, from: data)
        }
        XCTAssertNil(try decode(legacy: "manual").sortKey)
        XCTAssertNil(try decode(legacy: nil).sortKey)
        XCTAssertEqual(try decode(legacy: "name").sortKey, "name")
        XCTAssertEqual(try decode(legacy: "type").sortKey, "type")
        // The new key always wins, including when it says "manual" — that is
        // the whole point of writing under a fresh key.
        XCTAssertEqual(
            try decode(legacy: "name", attribute: "manual").sortKey, "manual")
        XCTAssertEqual(
            try decode(legacy: "manual", attribute: "column:imap.date").sortKey,
            "column:imap.date")
    }

    /// A round-trip writes the new key and never the legacy one, so a value
    /// this build saves cannot be re-read through the ambiguous rule above.
    func testEncodingUsesTheNewKeyOnly() throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(FolderEA(sortKey: "manual"))
        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any])
        XCTAssertEqual(plist["sortAttribute"] as? String, "manual")
        XCTAssertNil(plist["sortKey"])
        XCTAssertEqual(
            try PropertyListDecoder().decode(FolderEA.self, from: data).sortKey, "manual")
    }

    // MARK: - Menus

    func testMenuSortConvertsManualToNameAscendingAndPassesKeysThrough() {
        XCTAssertEqual(
            ObjectSortRules.menuSort(.manual), .init(.name, ascending: true))
        XCTAssertEqual(
            ObjectSortRules.menuSort(.key(.init(.column(Column.date), ascending: false))),
            .init(.column(Column.date), ascending: false))
    }

    // MARK: - Ordering

    func testNameSortIsCaseInsensitiveAndNumericAware() {
        // Inherited from `WarpCenterHostingRules.sorted`, which plan 53 deletes:
        // `localizedStandardCompare` is the Finder-like rule, and these two
        // pins move here rather than being dropped.
        let objects = [
            TestMessage("Project 10"), TestMessage("templates"),
            TestMessage("Project 2"), TestMessage("Drives"),
            TestMessage("agent chats"), TestMessage("Project 1"),
        ]
        XCTAssertEqual(
            ObjectSortRules.ordered(objects, by: .init(.name, ascending: true))
                .map(\.title),
            ["agent chats", "Drives", "Project 1", "Project 2", "Project 10", "templates"])
    }

    func testNameSortDescendingReverses() {
        let objects = [TestMessage("b"), TestMessage("a"), TestMessage("c")]
        XCTAssertEqual(
            ObjectSortRules.ordered(objects, by: .init(.name, ascending: false))
                .map(\.title),
            ["c", "b", "a"])
    }

    /// The feature, mechanically: a date column sorts chronologically, not as
    /// localized strings, and descending means newest first.
    func testDateColumnSortsChronologicallyNewestFirst() {
        let objects = [
            TestMessage("Zebra", date: date(1)),
            TestMessage("Apple", date: date(3)),
            TestMessage("Mango", date: date(2)),
        ]
        XCTAssertEqual(
            ObjectSortRules.ordered(
                objects, by: .init(.column(Column.date), ascending: false))
                .map(\.title),
            ["Apple", "Mango", "Zebra"])
        XCTAssertEqual(
            ObjectSortRules.ordered(
                objects, by: .init(.column(Column.date), ascending: true))
                .map(\.title),
            ["Zebra", "Mango", "Apple"])
    }

    /// Valueless rows sort last in **either** direction — a mailbox's dateless
    /// sub-folders must not float to the top when the date column is reversed.
    func testValuelessRowsSortLastInBothDirections() {
        let objects = [
            TestMessage("No Date A"),
            TestMessage("Dated Old", date: date(1)),
            TestMessage("No Date B"),
            TestMessage("Dated New", date: date(5)),
        ]
        for ascending in [true, false] {
            let titles = ObjectSortRules.ordered(
                objects, by: .init(.column(Column.date), ascending: ascending))
                .map(\.title)
            XCTAssertEqual(
                Array(titles.suffix(2)), ["No Date A", "No Date B"],
                "undated rows must trail, ascending: \(ascending)")
        }
    }

    /// Ties break by title **ascending even when the sort is descending** —
    /// the Details view's rule, adopted so the two surfaces agree.
    func testTiesBreakByTitleAscendingRegardlessOfDirection() {
        let objects = [
            TestMessage("Charlie", date: date(1)),
            TestMessage("Alpha", date: date(1)),
            TestMessage("Bravo", date: date(1)),
        ]
        for ascending in [true, false] {
            XCTAssertEqual(
                ObjectSortRules.ordered(
                    objects, by: .init(.column(Column.date), ascending: ascending))
                    .map(\.title),
                ["Alpha", "Bravo", "Charlie"],
                "ascending: \(ascending)")
        }
    }

    /// `sorted(by:)` is not stable, so identical titles must still resolve to a
    /// total order or a listing shuffles between reloads.
    func testIdenticalTitlesResolveDeterministicallyByURI() {
        let objects = [
            TestMessage("Same", date: date(1), uri: "imap://acct/INBOX/9"),
            TestMessage("Same", date: date(1), uri: "imap://acct/INBOX/1"),
            TestMessage("Same", date: date(1), uri: "imap://acct/INBOX/5"),
        ]
        let once = ObjectSortRules.ordered(objects, by: .init(.name, ascending: true))
        let twice = ObjectSortRules.ordered(
            objects.reversed(), by: .init(.name, ascending: true))
        XCTAssertEqual(once.map(\.uri.rawValue), twice.map(\.uri.rawValue))
        XCTAssertEqual(
            once.map(\.uri.rawValue),
            ["imap://acct/INBOX/1", "imap://acct/INBOX/5", "imap://acct/INBOX/9"])
    }

    func testTypeSortComparesClassNameThenTitle() {
        let objects = [
            TestMessage("b", className: "org.wps.imap.message"),
            TestMessage("z", className: "org.wps.imap.mailbox"),
            TestMessage("a", className: "org.wps.imap.message"),
        ]
        XCTAssertEqual(
            ObjectSortRules.ordered(objects, by: .init(.objectClass, ascending: true))
                .map(\.title),
            ["z", "a", "b"])
        // Descending flips the class order but keeps titles ascending within it.
        XCTAssertEqual(
            ObjectSortRules.ordered(objects, by: .init(.objectClass, ascending: false))
                .map(\.title),
            ["a", "b", "z"])
    }

    /// A text column sorts case-insensitively, per `DetailsValue.isOrderedBefore`.
    func testTextColumnSortsCaseInsensitively() {
        let objects = [
            TestMessage("1", from: "zoe@x"), TestMessage("2", from: "Adam@x"),
            TestMessage("3", from: "mia@x"),
        ]
        XCTAssertEqual(
            ObjectSortRules.ordered(
                objects, by: .init(.column(Column.from), ascending: true))
                .map(\.title),
            ["2", "3", "1"])
    }

    /// Plan 48's universal dates are answered by the base class, so sorting by
    /// them needs no provider participation at all.
    func testUniversalUpdatedColumnSortsFromTheBaseClass() {
        let dated = [
            WPTransient(
                uri: ObjectURI("x://1"), className: "c", providerID: "p", title: "old",
                capabilities: [], createdAt: date(1)),
            WPTransient(
                uri: ObjectURI("x://2"), className: "c", providerID: "p", title: "new",
                capabilities: [], createdAt: date(9)),
        ]
        XCTAssertEqual(
            ObjectSortRules.ordered(
                dated, by: .init(.column(DetailsUniversalColumn.updated.id), ascending: false))
                .map(\.title),
            ["new", "old"])
    }

    // MARK: - The Sort page's attribute list

    /// The Sort page's radio list on an IMAP mailbox — the screenshot that
    /// motivated the plan offered only the first three of these.
    func testOptionsOfferTheClassColumnsAndHideInternalOnes() {
        let options = ObjectSortRules.options(columns: imapColumns())
        XCTAssertEqual(
            options.map(\.title),
            ["Manual", "Name", "Type", "From", "Date", "Subject", "Created", "Updated"])
        XCTAssertFalse(
            options.contains { $0.key.contains(Column.thread) },
            "an internalOnly column is machinery, never a sort attribute")
    }

    /// A container whose providers declare nothing still gets the universal
    /// attributes, so no Sort page is ever empty.
    func testOptionsAlwaysOfferTheUniversalAttributes() {
        XCTAssertEqual(
            ObjectSortRules.options(columns: []).map(\.title),
            ["Manual", "Name", "Type", "Created", "Updated"])
    }

    /// Picking Date gives newest-first, not 1970-first: the initial direction
    /// comes from the column's own declaration.
    func testOptionAdoptsTheColumnsDeclaredDirection() {
        let options = ObjectSortRules.options(columns: imapColumns())
        XCTAssertEqual(options.first { $0.title == "Date" }?.initialAscending, false)
        XCTAssertEqual(options.first { $0.title == "From" }?.initialAscending, true)
        XCTAssertEqual(options.first { $0.title == "Manual" }?.hasDirection, false)
        XCTAssertEqual(options.first { $0.title == "Name" }?.hasDirection, true)
    }

    func testOptionKeysAreTheKeysResolveUnderstands() {
        for option in ObjectSortRules.options(columns: imapColumns()) {
            let resolved = ObjectSortRules.resolve(
                sortKey: option.key, ascending: option.initialAscending,
                columns: imapColumns(), isLiveResultContainer: false)
            if option.key == ObjectSortRules.manualKey {
                XCTAssertEqual(resolved, .manual)
            } else {
                XCTAssertNotEqual(
                    resolved, .manual,
                    "\(option.key) must resolve to a real sort, not fall through")
            }
        }
    }
}
