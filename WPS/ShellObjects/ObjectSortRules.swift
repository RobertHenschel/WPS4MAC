import Foundation
import WPSKit

/// How a container's children are ordered, for every surface that lists them
/// (`53-folder-sort-attributes.md`).
///
/// This is the OS/2 sort-attribute mechanism: the attributes a folder can sort
/// by **are its class's details columns**, and a class declares its own default
/// order through one of them. V2 already had every ingredient — the aggregated
/// `detailsColumns(for:children:)` universe, `DetailsColumnDescriptor.defaultSort`
/// (IMAP has declared Date ↓ since plan 20), the I/O-free `detailsValue(for:)`
/// snapshot contract, and `DetailsValue.isOrderedBefore` — but only the Details
/// view consumed them. So an IMAP mailbox was date-sorted in Details view,
/// enumeration-ordered in icon view, and **alphabetical by subject** in the
/// WarpCenter. This file is the one rule all three now read.
///
/// Pure and dependency-free (the `ObjectDropRules`/`WPTagGrouping` shape) so it
/// compiles into the test bundle: the container's *kind* arrives as two `Bool`
/// parameters rather than as a type check, and nothing here touches a
/// `WorkspaceController`, a provider, or a store.
///
/// **Comparison matches the Details view's `sortItemsInPlace` exactly** — same
/// valueless-last rule, same title-then-URI tie-break — so the two surfaces can
/// never disagree about the same key.
enum ObjectSortRules {
    /// What a container is ordered by. `name`/`objectClass` are the two
    /// universal attributes the Sort page has always offered; `column` is any
    /// details column, which is what makes the attribute list class-driven.
    enum Attribute: Equatable {
        case name
        case objectClass
        case column(String)
    }

    struct SortKey: Equatable {
        var attribute: Attribute
        var ascending: Bool

        init(_ attribute: Attribute, ascending: Bool) {
            self.attribute = attribute
            self.ascending = ascending
        }
    }

    /// The answer every surface acts on. `.manual` means "leave the listing
    /// alone and honour saved icon positions"; a menu, which has neither,
    /// converts it through `menuSort`.
    enum ResolvedSort: Equatable {
        case manual
        case key(SortKey)
    }

    // MARK: - The persisted spelling

    static let manualKey = "manual"
    static let nameKey = "name"
    static let typeKey = "type"
    static let columnKeyPrefix = "column:"

    static func persistedKey(for attribute: Attribute) -> String {
        switch attribute {
        case .name: return nameKey
        case .objectClass: return typeKey
        case .column(let id): return columnKeyPrefix + id
        }
    }

    /// What a stored `FolderEA.sortKey` says, before any judgement about
    /// whether it still applies. Nil means absent **or** unrecognized — both
    /// resolve to the class default, so parsing is total and never throws.
    enum ParsedKey: Equatable {
        case manual
        case attribute(Attribute)
    }

    static func parse(_ raw: String?) -> ParsedKey? {
        guard let raw else { return nil }
        switch raw {
        case manualKey: return .manual
        case nameKey: return .attribute(.name)
        case typeKey: return .attribute(.objectClass)
        default:
            guard raw.hasPrefix(columnKeyPrefix), raw.count > columnKeyPrefix.count else {
                return nil
            }
            return .attribute(.column(String(raw.dropFirst(columnKeyPrefix.count))))
        }
    }

    // MARK: - Resolution

    /// The container's effective order (`53 §5`).
    ///
    /// - `isLiveResultContainer`: a Search Folder or one of its result groups,
    ///   which sorts Updated-descending (`48 §6` parity) rather than honouring
    ///   one member class's declaration and re-clumping every row it misses.
    ///
    /// Every persisted key is honoured, `"manual"` included — the ambiguity
    /// that used to make that unsafe is gone, because plan 53 writes the value
    /// under a **new** EA key (`FolderEA.sortKey`, ADR-0173). Anything reaching
    /// this function is therefore a real choice; a container nobody configured
    /// arrives here as nil and gets its class's declaration.
    static func resolve(
        sortKey: String?,
        ascending: Bool,
        columns: [DetailsColumnDescriptor],
        isLiveResultContainer: Bool
    ) -> ResolvedSort {
        switch parse(sortKey) {
        case .manual:
            return .manual
        case .attribute(let attribute):
            if isResolvable(attribute, columns: columns) {
                return .key(SortKey(attribute, ascending: ascending))
            }
        case nil:
            break
        }
        return classDefault(
            columns: columns, isLiveResultContainer: isLiveResultContainer)
    }

    /// What the class says, used whenever nothing usable is persisted. The
    /// provider-column rule is `DetailsListColumns.defaultSort`'s, deliberately
    /// including its "first declaration wins" tie-break for a heterogeneous
    /// listing.
    static func classDefault(
        columns: [DetailsColumnDescriptor], isLiveResultContainer: Bool
    ) -> ResolvedSort {
        if isLiveResultContainer {
            return .key(SortKey(.column(DetailsUniversalColumn.updated.id), ascending: false))
        }
        if let declared = columns.first(where: { $0.defaultSort != nil }) {
            return .key(
                SortKey(.column(declared.id), ascending: declared.defaultSort == .ascending))
        }
        return .manual
    }

    /// Whether a persisted attribute still has something to read. A `column:`
    /// id whose provider no longer declares it resolves to the class default
    /// instead of silently sorting every row `.none`.
    private static func isResolvable(
        _ attribute: Attribute, columns: [DetailsColumnDescriptor]
    ) -> Bool {
        switch attribute {
        case .name, .objectClass:
            return true
        case .column(let id):
            if columns.contains(where: { $0.id == id }) { return true }
            // Universal columns resolve straight off `WPObject`, so they are
            // valid in any container regardless of what providers declare.
            // Icon is the one that is never sortable — it has no kind.
            return DetailsUniversalColumn(rawValue: id)?.kind != nil
        }
    }

    /// A menu has one dimension and no saved positions, so `.manual` has no
    /// meaning in one and becomes Name ascending — the rule the WarpCenter's
    /// unconditional title sort used to hardcode for every level.
    static func menuSort(_ resolved: ResolvedSort) -> SortKey {
        switch resolved {
        case .manual: return SortKey(.name, ascending: true)
        case .key(let key): return key
        }
    }

    // MARK: - Ordering

    static func ordered(_ objects: [WPObject], by key: SortKey) -> [WPObject] {
        objects.sorted { isOrderedBefore($0, $1, by: key) }
    }

    static func isOrderedBefore(_ lhs: WPObject, _ rhs: WPObject, by key: SortKey) -> Bool {
        switch key.attribute {
        case .name:
            return decide(
                lhs.title.localizedStandardCompare(rhs.title), ascending: key.ascending)
                ?? finalTieBreak(lhs, rhs)
        case .objectClass:
            if let decided = decide(
                lhs.className.localizedStandardCompare(rhs.className),
                ascending: key.ascending)
            {
                return decided
            }
            return titleTieBreak(lhs, rhs)
        case .column(let id):
            let a = DetailsListColumn.value(for: lhs, columnID: id)
            let b = DetailsListColumn.value(for: rhs, columnID: id)
            // Valueless rows sort last in **either** direction — a mailbox's
            // dateless sub-folders do not float to the top when you reverse the
            // date column. Same rule the Details view applies.
            if a.isNone != b.isNone { return b.isNone }
            if !a.isNone {
                if DetailsValue.isOrderedBefore(a, b) { return key.ascending }
                if DetailsValue.isOrderedBefore(b, a) { return !key.ascending }
            }
            return titleTieBreak(lhs, rhs)
        }
    }

    private static func decide(_ result: ComparisonResult, ascending: Bool) -> Bool? {
        guard result != .orderedSame else { return nil }
        return ascending ? result == .orderedAscending : result == .orderedDescending
    }

    /// The tie-break is **always ascending by title**, never inverted with the
    /// primary direction — the Details view's rule, adopted here so a
    /// class-sorted icon view and a class-sorted Details view agree.
    private static func titleTieBreak(_ lhs: WPObject, _ rhs: WPObject) -> Bool {
        decide(lhs.title.localizedStandardCompare(rhs.title), ascending: true)
            ?? finalTieBreak(lhs, rhs)
    }

    /// `sorted(by:)` is not a stable sort, so the order must be total or a
    /// listing can shuffle between reloads.
    private static func finalTieBreak(_ lhs: WPObject, _ rhs: WPObject) -> Bool {
        lhs.uri.rawValue < rhs.uri.rawValue
    }

    // MARK: - The Sort page's attribute list

    /// One radio on the Sort page.
    struct SortOption: Equatable {
        /// The value written to `FolderEA.sortKey`; nil is never stored here —
        /// "back to the class default" is the notebook's Default button.
        let key: String
        let title: String
        /// The direction adopted when this option is *first* chosen, taken from
        /// the column's own `defaultSort` declaration so picking Date gives you
        /// newest-first rather than 1970-first.
        let initialAscending: Bool
        /// Manual has no direction; every attribute does.
        let hasDirection: Bool
    }

    /// The attributes this container can be sorted by (`53 §8`): Manual, the
    /// two universal attributes, every non-internal details column its listing
    /// declares, and the two universal date columns plan 48 made every object
    /// answer.
    ///
    /// Manual is offered everywhere. In a container whose child positions are
    /// session-only (a `WPTransient` listing) it still means what it says —
    /// leave the provider's order alone — it simply does not survive a
    /// relaunch, which was already true of those positions themselves.
    static func options(columns: [DetailsColumnDescriptor]) -> [SortOption] {
        var options: [SortOption] = [
            SortOption(
                key: manualKey, title: "Manual",
                initialAscending: true, hasDirection: false)
        ]
        options.append(
            SortOption(
                key: nameKey, title: "Name", initialAscending: true, hasDirection: true))
        options.append(
            SortOption(
                key: typeKey, title: "Type", initialAscending: true, hasDirection: true))

        var seen = Set(options.map(\.key))
        for descriptor in columns where !descriptor.internalOnly {
            let key = persistedKey(for: .column(descriptor.id))
            guard seen.insert(key).inserted else { continue }
            options.append(
                SortOption(
                    key: key, title: descriptor.title,
                    initialAscending: descriptor.defaultSort != .descending,
                    hasDirection: true))
        }
        // Created/Updated are answered by every object of every class (`48 §3`),
        // so they are offered everywhere — "sort the desktop by Updated" needs
        // no provider to declare anything.
        for universal in [DetailsUniversalColumn.created, .updated] {
            let key = persistedKey(for: .column(universal.id))
            guard seen.insert(key).inserted else { continue }
            options.append(
                SortOption(
                    key: key, title: universal.title,
                    initialAscending: false, hasDirection: true))
        }
        return options
    }
}
