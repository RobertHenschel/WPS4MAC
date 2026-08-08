import Foundation
import WPSKit

// `FindPattern`, `FindDateBounds`, and `FindNumberBounds` moved into
// `WPSKit/SearchMatching.swift` (`37 §7.3`) so Search Folder criteria evaluate
// through the same primitives ⌘F does — one folding rule, one date parser, one
// numeric parser, shared with provider bundles that cannot link the app target.
// They are used unqualified here because `WPSKit` is imported; the semantics
// are unchanged, which `FindFilterTests` is the proof of.

/// What the find bar's value editor should start out holding when it is first
/// shown or retargeted at another column. The controller computes it from the
/// current listing so a freshly targeted range column opens matching
/// everything (`36 §7`/`§8`).
enum FindSeed: Equatable {
    case pattern(String)
    /// `YYYY/MM/DD` strings for the two date bounds.
    case dateRange(lower: String, upper: String)
    case numberRange(lower: String, upper: String)
}

/// One entry in the find bar's field popup: Title plus the columns currently
/// visible in this window's Details view (`36 §5`).
///
/// The popup is built from the listing's columns **by kind**, which is why a
/// newly visible `.date` column — the universal Created/Updated of `48 §6`
/// included — is immediately date-filterable with no find-bar code at all.
struct FindField: Equatable {
    let columnID: String
    let title: String
    /// Nil is impossible in practice — the value-less Icon column is filtered
    /// out — but the type mirrors `DetailsListColumn.kind`.
    let kind: DetailsValueKind?

    /// Whether this field filters with a two-bound range rather than a pattern.
    var usesRange: Bool {
        switch kind {
        case .date, .number, .byteSize: return true
        default: return false
        }
    }
}

/// The one active find criterion of a container window (`36 §3`/`§5`). One
/// column, one predicate: choosing Find on a heading retargets this rather than
/// stacking a second criterion.
struct FindFilter: Equatable {
    enum Predicate: Equatable {
        /// Text/address-pill/tag columns.
        case pattern(FindPattern)
        /// A `.date` column: inclusive lower day, exclusive next-day upper
        /// bound, so a range whose two bounds are the same date selects that
        /// whole day (`36 §7`).
        case dateRange(from: Date, until: Date)
        /// A `.number` or `.byteSize` column; inclusive on both ends.
        case numberRange(from: Double, through: Double)
    }

    /// The column being searched; `DetailsUniversalColumn.title.id` by default.
    var columnID: String
    /// The column's display title, for the bar's field popup.
    var columnTitle: String
    var predicate: Predicate

    init(columnID: String, columnTitle: String, predicate: Predicate) {
        self.columnID = columnID
        self.columnTitle = columnTitle
        self.predicate = predicate
    }

    /// The bar is open but constrains nothing: the window shows everything.
    var isInert: Bool {
        if case .pattern(let pattern) = predicate { return pattern.matchesEverything }
        return false
    }

    /// `displayText` is what the cell shows (`DetailsListView.displayString`),
    /// so a pattern matches exactly the text the owner can see — including an
    /// address-pill column's summary and the universal Tags column's joined
    /// names. Ranges read the typed `DetailsValue` instead, and a value of the
    /// wrong case never matches: a provider returning `.text` for a column it
    /// declared `.date` filters to nothing rather than mis-comparing.
    func matches(_ value: DetailsValue, displayText: String) -> Bool {
        switch predicate {
        case .pattern(let pattern):
            if pattern.matchesEverything { return true }
            // A row with no value for the searched column disappears, which is
            // the intuitive reading of "show me the ones where this says X".
            if value.isNone { return false }
            return pattern.matches(displayText)
        case .dateRange(let from, let until):
            guard case .date(let date) = value else { return false }
            return date >= from && date < until
        case .numberRange(let from, let through):
            switch value {
            case .number(let number, _): return number >= from && number <= through
            case .byteSize(let bytes): return Double(bytes) >= from && Double(bytes) <= through
            default: return false
            }
        }
    }
}
