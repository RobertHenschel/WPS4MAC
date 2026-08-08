import Foundation

/// The views a container window can show, one at a time: the two shell views
/// plus provider-declared pane views (`containerPanes(for:)`). The default is
/// resolved per object (`view.default` setting), then per class
/// (`ContainerObject.defaultViewMode`), then `.icon`. Raw values are the
/// persisted `view.default` strings: `"icon"`, `"details"`, `"pane:<id>"`.
public enum ContainerViewMode: RawRepresentable, Equatable, Hashable, Sendable {
    case icon
    case details
    /// A provider-declared pane view, by its `ContainerPaneDescriptor.id`.
    case pane(String)

    public init?(rawValue: String) {
        switch rawValue {
        case "icon":
            self = .icon
        case "details":
            self = .details
        default:
            guard rawValue.hasPrefix("pane:"), rawValue.count > "pane:".count else {
                return nil
            }
            self = .pane(String(rawValue.dropFirst("pane:".count)))
        }
    }

    public var rawValue: String {
        switch self {
        case .icon: return "icon"
        case .details: return "details"
        case .pane(let id): return "pane:\(id)"
        }
    }
}

/// The direction of a column's provider-declared initial sort.
public enum DetailsSortDirection: Sendable {
    case ascending
    case descending
}

/// How a details column's values format, align, and sort.
public enum DetailsValueKind: String, Codable, Hashable, Sendable {
    /// Localized case-insensitive comparison; left aligned.
    case text
    /// Numeric comparison; right aligned; displays the provider-supplied string.
    case number
    /// Numeric comparison; right aligned; displays a localized byte count.
    case byteSize
    /// Chronological comparison; left aligned; displays a localized date.
    case date
    /// Rendered as address pills (e.g. an email's From/To/Cc). The object
    /// supplies the raw addresses through `WPObject.addressPills(for:)`; the
    /// shell resolves each against the people directory and draws it green
    /// (known person) or neutral. Sorts and aligns like `text` on the
    /// `detailsValue` summary string, so a provider still returns `.text(...)`
    /// there for sorting and for pre-structured cache rows.
    case addressPills
}

/// One address destined for an address-pill column, captured synchronously from
/// an object's snapshot (see `WPObject.addressPills(for:)`). The shell resolves
/// `address` against the people directory to choose the pill's text and color.
public struct AddressPillInput: Sendable, Hashable {
    /// The display name as it appeared in the message header, if any.
    public let name: String?
    public let address: String

    public init(name: String?, address: String) {
        self.name = name
        self.address = address
    }
}

/// A resolved address pill ready to draw. `text` is what to show; `resolved`
/// selects the green (known person) versus neutral styling.
public struct AddressColumnPill: Sendable, Hashable {
    public let text: String
    /// The concrete address the pill stands for (tooltip / future hit-testing).
    public let address: String
    public let resolved: Bool

    public init(text: String, address: String, resolved: Bool) {
        self.text = text
        self.address = address
        self.resolved = resolved
    }
}

/// The single text-to-show rule shared by the reading-pane header pills and the
/// details-view address columns, so the two never diverge. `resolvedName` is the
/// directory display name when the address is a known person; nil means
/// unresolved, which shows `"Name <address>"` (or the bare address) and styles
/// the pill neutral.
public enum AddressPillPresentation {
    public static func makePill(
        for input: AddressPillInput, resolvedName: String?
    ) -> AddressColumnPill {
        if let resolvedName, !resolvedName.isEmpty {
            return AddressColumnPill(text: resolvedName, address: input.address, resolved: true)
        }
        let name = input.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text: String
        if name.isEmpty || name.caseInsensitiveCompare(input.address) == .orderedSame {
            // A header whose display name *is* the address is common
            // (`wilsj@cendio.se <wilsj@cendio.se>`), and printing it twice is
            // pure noise — worse in a narrow chip, where the duplication is all
            // that survives truncation.
            text = input.address
        } else {
            text = "\(name) <\(input.address)>"
        }
        return AddressColumnPill(text: text, address: input.address, resolved: false)
    }
}

/// A column a provider exposes for objects inside one of its containers.
///
/// The full array returned by `detailsColumns(for:)` is the complete universe
/// the header "Add Column" submenus draw from; the subset marked
/// `visibleByDefault`, in declaration order, is what a container shows before
/// the user customizes columns. The shell prepends its own Name column (icon +
/// label); providers must not include it.
/// Column ids the **shell** declares but **providers** supply the value for,
/// through their ordinary `detailsValue(for:)` override.
public enum DetailsWellKnownColumn {
    /// "Source" — the root object this object came from: the IMAP account, the
    /// Notion database, the cluster, the archive (`37 §16.5`).
    ///
    /// Only a Search Folder shows it, because only there is the row's origin
    /// ambiguous; the shell synthesizes the column for a `WPLiveResultContainer`
    /// and providers answer this id with a name a person recognizes. Answering it
    /// costs one `case` and is what makes a heterogeneous result listing legible.
    public static let source = "wps.col.source"
}

public struct DetailsColumnDescriptor: Sendable {
    /// Stable identifier, e.g. "fs.size", "ssh.permissions", "notion.prop.Status".
    public let id: String
    /// Header label, e.g. "Size".
    public let title: String
    public let kind: DetailsValueKind
    public let defaultWidth: CGFloat
    public let visibleByDefault: Bool
    /// When set, this column is the container's initial sort, used when no
    /// `details.sort` setting is persisted. At most one column per container
    /// should set it; the shell uses the first it finds. Header clicks keep
    /// their existing behavior and persist as before.
    public let defaultSort: DetailsSortDirection?
    /// A column that exists for machinery, not for display: it is excluded
    /// from every Details view's columns — the header Add Column universe and
    /// the View page's "Details to display" checklist alike — but still
    /// participates in snapshot capture and in the tag rules editor
    /// (`32-tag-suggestion-rules.md §4`). Thread identity and a person's full
    /// address list are the first two: provider-private knowledge published
    /// once so shell-side rules can match on it, with nothing to show a user.
    public let internalOnly: Bool
    /// The `.text` value is a `", "`-joined list of independent values rather
    /// than one value. Only the tag rules' affinity evaluator reads this, and
    /// it splits on that separator (`32 §3`). Display code never sees a
    /// multi-value column, because every one so far is also `internalOnly`.
    public let multiValue: Bool

    public init(
        id: String,
        title: String,
        kind: DetailsValueKind,
        defaultWidth: CGFloat,
        visibleByDefault: Bool,
        defaultSort: DetailsSortDirection? = nil,
        internalOnly: Bool = false,
        multiValue: Bool = false
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.defaultWidth = defaultWidth
        self.visibleByDefault = visibleByDefault
        self.defaultSort = defaultSort
        self.internalOnly = internalOnly
        self.multiValue = multiValue
    }

    /// Deprecated: subsumed by the shell-owned universal Object Class column
    /// (`15-details-view.md §4.2`), which every Details view shows for free
    /// with zero provider code. No provider ships `wps.type`; kept only for
    /// source compatibility.
    @available(*, deprecated, message: "Subsumed by the universal Object Class column (15-details-view.md §4.2); do not adopt.")
    public static let typeColumnID = "wps.type"
    /// Deprecated: superseded by the shell-owned universal Tags column
    /// (`28-tags-details-column.md §3`), which every Details view can enable
    /// without provider participation. Kept only for source compatibility.
    @available(*, deprecated, message: "Subsumed by the universal Tags column (28-tags-details-column.md §3); do not adopt.")
    public static let tagColumnID = "wps.tags"

    @available(*, deprecated, message: "Subsumed by the universal Object Class column (15-details-view.md §4.2); do not adopt.")
    public static func typeColumn(visibleByDefault: Bool = false) -> DetailsColumnDescriptor {
        DetailsColumnDescriptor(
            id: typeColumnID, title: "Type", kind: .text,
            defaultWidth: 140, visibleByDefault: visibleByDefault)
    }

    /// Deprecated: tags are now a shell-owned universal Details column, not a
    /// provider descriptor. Kept only so unshipped callers continue to compile.
    @available(*, deprecated, message: "Subsumed by the universal Tags column (28-tags-details-column.md §3); do not adopt.")
    public static func tagColumn(visibleByDefault: Bool = false) -> DetailsColumnDescriptor {
        DetailsColumnDescriptor(
            id: tagColumnID, title: "Tag", kind: .text,
            defaultWidth: 190, visibleByDefault: visibleByDefault)
    }
}

/// A sortable, displayable cell value; a snapshot taken at `children(of:)`
/// time. Producing one must never block on I/O.
public enum DetailsValue: Codable, Hashable, Sendable {
    case text(String)
    case number(Double, display: String)
    case byteSize(Int64)
    case date(Date)
    case none

    public var isNone: Bool {
        if case .none = self { return true }
        return false
    }

    /// Sort order between two values of the same column. `.none` is not handled
    /// here: the shell always sorts valueless rows last, in either direction.
    public static func isOrderedBefore(_ lhs: DetailsValue, _ rhs: DetailsValue) -> Bool {
        switch (lhs, rhs) {
        case (.text(let a), .text(let b)):
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        case (.number(let a, _), .number(let b, _)):
            return a < b
        case (.byteSize(let a), .byteSize(let b)):
            return a < b
        case (.date(let a), .date(let b)):
            return a < b
        default:
            // Mismatched payloads (a provider bug): fall back to display text.
            return lhs.sortFallbackText.localizedCaseInsensitiveCompare(rhs.sortFallbackText)
                == .orderedAscending
        }
    }

    private var sortFallbackText: String {
        switch self {
        case .text(let value): return value
        case .number(_, let display): return display
        case .byteSize(let value): return String(value)
        case .date(let value): return String(value.timeIntervalSinceReferenceDate)
        case .none: return ""
        }
    }
}
