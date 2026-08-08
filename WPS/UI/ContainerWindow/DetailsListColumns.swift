import AppKit
import WPSKit

/// The pure column model behind the Details view: the shell's universal column
/// vocabulary, the unified column type header/row drawing sees, and the rules
/// that resolve a pane's columns and default sort.
///
/// Extracted from `DetailsListView.swift` when plan 48 added the two universal
/// date columns, for the reason `WPTagGrouping`/`WPSavedSearchModel`/
/// `TimelineLayout` were: it is dependency-free enough to compile into the test
/// bundle, so the kind-per-case rule and the container-aware defaults are
/// covered directly instead of by hand. The view itself stays in
/// `DetailsListView.swift`.

/// Shell-owned universal Details-view columns (`15-details-view.md §4.1`).
/// Values are resolved directly from `WPObject`, never through
/// `detailsValue(for:)`, so they are correct for every object of every
/// provider with zero provider code. The Icon column carries no
/// `DetailsValueKind` — it is rendered specially and is never sortable.
enum DetailsUniversalColumn: String, CaseIterable {
    case icon = "wps.col.icon"
    case title = "wps.col.title"
    case objectClass = "wps.col.class"
    case provider = "wps.col.provider"
    case tags = "wps.col.tags"
    /// `WPObject.createdAt` / `.updatedAt` (`48-universal-created-updated.md
    /// §6`) — one date column every row of every class answers, so a
    /// heterogeneous listing sorts into a single true timeline instead of
    /// clumping every class the sorted provider column does not cover.
    case created = "wps.col.created"
    case updated = "wps.col.updated"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .icon: return "Icon"
        case .title: return "Title"
        case .objectClass: return "Object Class"
        case .provider: return "Provider"
        case .tags: return "Tags"
        case .created: return "Created"
        case .updated: return "Updated"
        }
    }

    /// How this column formats, aligns and sorts. **nil only for Icon**, which is
    /// drawn specially and is never sortable.
    ///
    /// The universal set used to be uniformly `.text`, hardcoded at both places a
    /// universal column becomes a `DetailsListColumn` — so a date column that
    /// forgot either one would compare its dates as localized *strings* and
    /// silently mis-sort a persisted left pane. Both read this now.
    var kind: DetailsValueKind? {
        switch self {
        case .icon: return nil
        case .title, .objectClass, .provider, .tags: return .text
        case .created, .updated: return .date
        }
    }

    var defaultWidth: CGFloat {
        switch self {
        case .icon: return 36
        case .title: return 200
        case .objectClass: return 150
        case .provider: return 110
        case .tags: return 190
        case .created, .updated: return 150
        }
    }

    /// Tags is available everywhere but opt-in per container; Created/Updated are
    /// too (`48 §6`) — a folder of files already shows Date Modified, and forcing
    /// two more date columns into every window in the app is noise. A live-result
    /// container overrides this, see `universalColumns(inLiveResultContainer:)`.
    /// The original four keep the always-visible default.
    var visibleByDefault: Bool {
        switch self {
        case .icon, .title, .objectClass, .provider: return true
        case .tags, .created, .updated: return false
        }
    }
}

/// One rendered Details-view column: either a shell universal column or a
/// provider `DetailsColumnDescriptor`, unified so header/row drawing does not
/// need to distinguish the two. `kind` is nil only for the Icon column.
struct DetailsListColumn {
    let id: String
    let title: String
    let kind: DetailsValueKind?
    var width: CGFloat

    static func universal(_ column: DetailsUniversalColumn) -> DetailsListColumn {
        DetailsListColumn(
            id: column.id, title: column.title,
            kind: column.kind, width: column.defaultWidth)
    }

    static func provider(_ descriptor: DetailsColumnDescriptor) -> DetailsListColumn {
        DetailsListColumn(
            id: descriptor.id, title: descriptor.title,
            kind: descriptor.kind, width: descriptor.defaultWidth)
    }

    /// The universal columns resolve straight from `WPObject`; everything
    /// else goes through the provider's `detailsValue(for:)`. Object Class
    /// prefers the registered `classDisplayName` (`15 §7`), falling back to
    /// the raw `className` when a provider hasn't supplied one.
    static func value(
        for object: WPObject, columnID: String, classDisplayNames: [String: String] = [:],
        providerDisplayNames: [String: String] = [:],
        tagLabels: [ObjectURI: [WPSTagLabel]] = [:]
    ) -> DetailsValue {
        switch columnID {
        case DetailsUniversalColumn.title.id: return .text(object.title)
        case DetailsUniversalColumn.objectClass.id:
            return .text(classDisplayNames[object.className] ?? object.className)
        case DetailsUniversalColumn.provider.id:
            // The provider's own display name ("IMAP Mail"), not its reverse-DNS
            // id, which is what this column showed until now.
            return .text(providerDisplayNames[object.providerID] ?? object.providerID)
        case DetailsUniversalColumn.tags.id:
            let targetURI = (object as? WPShadow)?.target?.uri ?? object.uri
            let labels = tagLabels[targetURI] ?? []
            // The sort/display value stays the joined *names*: colour is a
            // drawing concern only, so plan 28's sort chain is unchanged.
            return labels.isEmpty ? .none : .text(labels.map(\.name).joined(separator: ", "))
        // Straight off the base class, with **no fabrication**: an unknown date
        // is `.none`, which renders "—" and sorts last in either direction
        // (`48 §3` rule 1). `updatedAt` does its own coalescing to `createdAt`.
        case DetailsUniversalColumn.created.id:
            return object.createdAt.map { .date($0) } ?? .none
        case DetailsUniversalColumn.updated.id:
            return object.updatedAt.map { .date($0) } ?? .none
        default: return object.detailsValue(for: columnID)
        }
    }
}

/// The two panes' column lists, resolved from a persisted per-container
/// `DetailsViewEA` (`15 §6`) when one exists, else the class-wide defaults:
/// every `visibleByDefault` universal column, and the provider's
/// `visibleByDefault` columns.
enum DetailsListColumns {
    /// The left pane's default set.
    ///
    /// `inLiveResultContainer` is the one container-aware bit (`48 §6`): a Search
    /// Folder or one of its result groups (`WPLiveResultContainer`) opens with
    /// **Created and Updated visible**, because that is precisely the window
    /// whose rows come from several classes and whose per-class date columns are
    /// therefore all sparse. Ordinary containers are untouched — widening the
    /// global default set would put two more date columns in every Details
    /// window in the app.
    static func universalColumns(
        inLiveResultContainer: Bool = false
    ) -> [DetailsListColumn] {
        DetailsUniversalColumn.allCases.filter {
            $0.visibleByDefault
                || (inLiveResultContainer && ($0 == .created || $0 == .updated))
        }.map(DetailsListColumn.universal)
    }

    /// The complete left-pane universe used by Add Column. This intentionally
    /// includes the hidden-by-default Tags, Created and Updated cases.
    static func availableUniversalColumns() -> [DetailsListColumn] {
        DetailsUniversalColumn.allCases.map(DetailsListColumn.universal)
    }

    static func providerColumns(_ descriptors: [DetailsColumnDescriptor]) -> [DetailsListColumn] {
        descriptors.filter(\.visibleByDefault).map(DetailsListColumn.provider)
    }

    /// The owner-decided divider default: the natural width of the universal
    /// columns currently visible in the left pane (`15 §4.3`/`§14`).
    static func naturalSplitX(inLiveResultContainer: Bool = false) -> CGFloat {
        universalColumns(inLiveResultContainer: inLiveResultContainer)
            .reduce(0) { $0 + $1.width }
    }

    /// Resolves the left pane's persisted order/widths against the fixed
    /// universal column set. A persisted id no longer recognized (should not
    /// happen for universal columns, but kept defensive) is silently dropped.
    ///
    /// `inLiveResultContainer` only selects which **default** applies when
    /// nothing is persisted, so the View page's "Details to display" checklist
    /// and the window it describes agree about a virgin Search Folder.
    static func resolveLeftColumns(
        persisted: [DetailsViewEA.Column]?, inLiveResultContainer: Bool = false
    ) -> [DetailsListColumn] {
        guard let persisted, !persisted.isEmpty else {
            return universalColumns(inLiveResultContainer: inLiveResultContainer)
        }
        let byID = Dictionary(
            uniqueKeysWithValues: DetailsUniversalColumn.allCases.map { ($0.id, $0) })
        return persisted.compactMap { entry in
            byID[entry.id].map {
                DetailsListColumn(
                    id: $0.id, title: $0.title, kind: $0.kind,
                    width: CGFloat(entry.width))
            }
        }
    }

    /// Resolves the right pane's persisted order/widths against the
    /// provider's *current* column universe. A persisted id the provider no
    /// longer declares is silently dropped (graceful degradation).
    static func resolveRightColumns(
        persisted: [DetailsViewEA.Column]?, descriptors: [DetailsColumnDescriptor]
    ) -> [DetailsListColumn] {
        guard let persisted, !persisted.isEmpty else { return providerColumns(descriptors) }
        let byID = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0) })
        return persisted.compactMap { entry in
            byID[entry.id].map {
                DetailsListColumn(
                    id: $0.id, title: $0.title, kind: $0.kind, width: CGFloat(entry.width))
            }
        }
    }

    /// The default sort when nothing is persisted: the provider's declared
    /// `defaultSort` column if any, else Title ascending (`15 §4.4`).
    ///
    /// A **live-result container sorts Updated-descending** instead (`48 §6`) —
    /// the fix for the motivating screenshot, where a Date-descending sort left
    /// every tracker issue unsorted below the messages. It wins over a provider's
    /// declared `defaultSort` on purpose: in a mixed listing that declaration
    /// belongs to one of several classes present, so honoring it would re-clump
    /// the rows it does not cover.
    static func defaultSort(
        providerColumns: [DetailsColumnDescriptor], inLiveResultContainer: Bool = false
    ) -> (id: String, ascending: Bool) {
        if inLiveResultContainer {
            return (DetailsUniversalColumn.updated.id, false)
        }
        if let declared = providerColumns.first(where: { $0.defaultSort != nil }) {
            return (declared.id, declared.defaultSort == .ascending)
        }
        return (DetailsUniversalColumn.title.id, true)
    }
}
