import Foundation

/// The shared matching primitives behind **both** ⌘F Find (`36 §3`) and Search
/// Folder criteria (`37 §7.3`).
///
/// These began life inside the app target's `FindFilter.swift`, which provider
/// bundles cannot link. They live in the kit so a provider evaluating search
/// criteria and the shell filtering a listing use **one** implementation — one
/// folding rule, one date parser, one numeric parser — and can never drift
/// apart. `FindFilter` delegates here; nothing was reinterpreted in the move.

/// A folded glob matched *anywhere* in a value (`36 §3`).
///
/// The effective pattern is `*` + what the owner typed + `*`, matched anchored,
/// so a plain `rep` stays an ordinary substring search while `re*port` reaches
/// across a gap. `?` is exactly one character. There is no escape syntax, so a
/// literal `*` or `?` cannot be searched for (`36 §12`).
///
/// Both the pattern and the subject fold with the same two options
/// `TypeAheadMatcher` uses, so Find and type-ahead agree about what "the same
/// letter" means.
public struct FindPattern: Equatable, Sendable {
    /// The literal runs between the `*`s of the effective pattern. Because that
    /// pattern begins and ends with `*`, every run is unanchored and the whole
    /// match is "these runs appear in this order".
    private let runs: [[Character]]

    public init(_ typed: String) {
        runs = Self.folded(typed)
            .split(separator: "*", omittingEmptySubsequences: true)
            .map(Array.init)
    }

    /// True when the pattern constrains nothing — empty input, or only `*`s.
    public var matchesEverything: Bool { runs.isEmpty }

    public func matches(_ value: String) -> Bool {
        guard !runs.isEmpty else { return true }
        let subject = Array(Self.folded(value))
        var cursor = 0
        // Earliest-match, left to right. With `*` between every run and `?` of
        // fixed width, consuming each run as early as possible is optimal —
        // no backtracking is needed.
        for run in runs {
            guard let found = Self.firstIndex(of: run, in: subject, from: cursor) else {
                return false
            }
            cursor = found + run.count
        }
        return true
    }

    /// The longest wildcard-free run of the pattern, folded — the strongest
    /// literal a *server-side* prefilter can be built from when the backend
    /// cannot express globs (`37 §8.4`: IMAP `SUBJECT`/`FROM` take a substring).
    /// A run containing `?` is not usable as a literal, so those are excluded.
    /// Empty when the pattern offers no usable literal, which callers must read
    /// as "send no key and rely on the exact pass".
    public var longestLiteralRun: String {
        let usable = runs.filter { !$0.contains("?") }
        guard let longest = usable.max(by: { $0.count < $1.count }) else { return "" }
        return String(longest)
    }

    private static func firstIndex(
        of run: [Character], in subject: [Character], from start: Int
    ) -> Int? {
        guard !run.isEmpty else { return start }
        guard subject.count >= run.count else { return nil }
        var index = start
        while index + run.count <= subject.count {
            var matched = true
            for offset in 0..<run.count where run[offset] != "?" {
                if subject[index + offset] != run[offset] {
                    matched = false
                    break
                }
            }
            if matched { return index }
            index += 1
        }
        return nil
    }

    public static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

/// Strict `YYYY/MM/DD` parsing and whole-day range construction (`36 §7`).
/// Deliberately arithmetic rather than `DateFormatter`-based: this is reached
/// from `WPSTests` and from provider bundles, and must stay free of
/// non-`Sendable` shared state.
public enum FindDateBounds {
    /// Parses exactly `YYYY/MM/DD` (a one-digit month or day is accepted) into
    /// the start of that day. A rolled-over date such as `2026/02/31` is
    /// rejected rather than silently becoming March 3rd.
    public static func parseDay(_ text: String, calendar: Calendar = .current) -> Date? {
        let parts = text.trimmingCharacters(in: .whitespaces)
            .split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4,
            (1...2).contains(parts[1].count), (1...2).contains(parts[2].count),
            let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
            (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return nil }
        let round = calendar.dateComponents([.year, .month, .day], from: date)
        guard round.year == year, round.month == month, round.day == day else { return nil }
        return calendar.startOfDay(for: date)
    }

    public static func text(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d/%02d/%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The inclusive whole-day range both bounds describe: `from` is the start
    /// of the lower day, `until` the start of the day *after* the upper day.
    /// Nil when the bounds are inverted.
    public static func range(
        lowerDay: Date, upperDay: Date, calendar: Calendar = .current
    ) -> (from: Date, until: Date)? {
        let from = calendar.startOfDay(for: lowerDay)
        let upperStart = calendar.startOfDay(for: upperDay)
        guard from <= upperStart,
            let until = calendar.date(byAdding: .day, value: 1, to: upperStart)
        else { return nil }
        return (from, until)
    }

    /// The exclusive upper bound one day *after* `upperDay` — the open-ended
    /// counterpart of `range`, for a criterion that names only an upper bound
    /// (`37 §5.2`: either end of a search range may be left empty).
    public static func exclusiveUpper(
        ofDay upperDay: Date, calendar: Calendar = .current
    ) -> Date? {
        calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: upperDay))
    }
}

/// One object's value for one searchable field, as the provider sees it.
///
/// Mirrors `FindFilter.matches(_:displayText:)`'s discipline: a range operator
/// reads a *typed* value and a value of the wrong case simply never matches, so
/// a mis-declared field filters to nothing rather than mis-comparing.
public enum SearchFieldValue: Sendable, Equatable {
    /// The field applies to this object but carries no value. A positive
    /// criterion fails — the intuitive reading of "show me the ones where this
    /// says X" (the `FindFilter` rule).
    case none
    /// The criterion has **already been applied authoritatively elsewhere**, so
    /// this pass must treat it as met rather than re-check it. IMAP's Message
    /// Text is the motivating case: the server ran `BODY` and no body exists
    /// client-side, so re-evaluating would fail every match (`37 §8.4`).
    ///
    /// Distinct from an unknown field (`nil` from the value closure), which
    /// fails a Match-All group, and from `.none`, which fails a positive
    /// criterion.
    case satisfied
    case text(String)
    /// A multi-valued field: address pills, a `multi_select`, a people list.
    /// Positive comparisons are any-of; negative comparisons are all-of.
    case texts([String])
    case date(Date)
    case number(Double)
    case boolean(Bool)
}

/// Evaluates `SearchCriterion`s through the same primitives ⌘F uses, so a
/// provider's exact pass and the find bar agree by construction (`37 §7.3`).
/// Every adopting provider evaluates here rather than writing its own
/// comparisons.
public enum SearchCriterionEvaluator {
    /// `isByteSize` picks the byte-size bound parser for a size field, matching
    /// how `.byteSize` columns parse their range in the find bar.
    /// `now` is injectable so `withinLast` is testable.
    public static func matches(
        _ criterion: SearchCriterion,
        value: SearchFieldValue,
        isByteSize: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        // Applied authoritatively elsewhere; this pass must not re-judge it.
        if case .satisfied = value { return true }
        switch criterion.op {
        case .matches, .notMatches:
            let pattern = FindPattern(criterion.value)
            if pattern.matchesEverything { return true }
            let positive = anyText(of: value) { pattern.matches($0) }
            // A negative comparison is satisfied by the *absence* of a match,
            // so a multi-valued field must be all-of rather than any-of: "From
            // does not match purdue.edu" has to fail when any one recipient
            // does match (the plan-32 rule).
            return criterion.op.isNegative ? !positive : positive

        case .dateRange:
            guard case .date(let date) = value else { return false }
            let lower = FindDateBounds.parseDay(criterion.value, calendar: calendar)
            let upperDay = FindDateBounds.parseDay(
                criterion.secondValue ?? "", calendar: calendar)
            // An unparsable bound is treated as open rather than as a match-
            // nothing, so a half-typed date narrows instead of blanking.
            if let lower, date < lower { return false }
            if let upperDay,
                let until = FindDateBounds.exclusiveUpper(ofDay: upperDay, calendar: calendar),
                date >= until
            { return false }
            return true

        case .withinLast:
            guard case .date(let date) = value,
                let hours = Double(criterion.value.trimmingCharacters(in: .whitespaces)),
                hours > 0
            else { return false }
            return date >= now.addingTimeInterval(-hours * 3600)

        case .numberRange:
            let number: Double
            switch value {
            case .number(let raw): number = raw
            default: return false
            }
            // Not a ternary between two unapplied static function references —
            // that is ambiguous in Swift 6 (the plan-36 implementation lesson).
            func parse(_ text: String) -> Double? {
                isByteSize
                    ? FindNumberBounds.parseByteSize(text) : FindNumberBounds.parseNumber(text)
            }
            if let lower = parse(criterion.value), number < lower { return false }
            if let upper = parse(criterion.secondValue ?? ""), number > upper { return false }
            return true

        case .isTrue, .isFalse:
            guard case .boolean(let flag) = value else { return false }
            return flag == (criterion.op == .isTrue)
        }
    }

    /// Evaluates a whole group against one object. `value` returns `nil` for a
    /// field the provider does not recognize — a field belonging to another
    /// scope, e.g. a Notion property this database lacks (`37 §9`). Such a
    /// criterion **fails** a Match-All group and is **skipped** in a Match-Any
    /// group, which is the honest reading of "that field came from elsewhere".
    ///
    /// The closure is handed the whole `SearchCriterion`, not just the field id,
    /// because a provider may need the operator to know which shape is wanted:
    /// Notion renders a checkbox as the text "Yes"/"No", which is only
    /// distinguishable from a select option of the same name by the fact that the
    /// criterion asks a boolean question.
    ///
    /// An **empty** criteria list matches nothing, never everything: a
    /// half-edited group must not spray every object in the scope into the
    /// results (the plan-32 rule, and V1's own `hasSearchableWork` intent).
    public static func matches(
        group: SearchCriteriaGroup,
        isByteSize: (String) -> Bool = { _ in false },
        now: Date = Date(),
        calendar: Calendar = .current,
        value: (SearchCriterion) -> SearchFieldValue?
    ) -> Bool {
        guard !group.criteria.isEmpty else { return false }
        switch group.conjunction {
        case .all:
            for criterion in group.criteria {
                guard let fieldValue = value(criterion) else { return false }
                guard matches(
                    criterion, value: fieldValue,
                    isByteSize: isByteSize(criterion.fieldID), now: now, calendar: calendar)
                else { return false }
            }
            return true
        case .any:
            for criterion in group.criteria {
                guard let fieldValue = value(criterion) else { continue }
                if matches(
                    criterion, value: fieldValue,
                    isByteSize: isByteSize(criterion.fieldID), now: now, calendar: calendar)
                { return true }
            }
            return false
        }
    }

    /// Any-of over a possibly multi-valued field; `.none` never matches a
    /// positive predicate.
    private static func anyText(
        of value: SearchFieldValue, _ predicate: (String) -> Bool
    ) -> Bool {
        switch value {
        case .none: return false
        // Handled by the caller before it gets here; listed for exhaustiveness.
        case .satisfied: return true
        case .text(let text): return predicate(text)
        case .texts(let texts): return texts.contains(where: predicate)
        case .date, .number, .boolean: return false
        }
    }
}

/// The class-independent "Any Object" criteria of `48 §7`, evaluated through the
/// same primitives everything else uses.
///
/// Pure and in the kit so the planner, the shell's post-filter, and any provider
/// that pushes a bound down all read one implementation. The universal criteria
/// are an **AND on top of** the per-class group union — never members of a group,
/// where a Match-Any conjunction would OR them and widen the very search they
/// exist to narrow.
public enum WPUniversalCriteria {
    /// Whether these criteria constrain anything at all.
    ///
    /// A criterion with no usable value is inert rather than matching nothing: a
    /// half-typed date must narrow progressively, not blank the window — the same
    /// rule `dateRange` already applies to a single unparsable bound.
    public static func isEffective(
        _ criteria: [SearchCriterion], calendar: Calendar = .current
    ) -> Bool {
        criteria.contains { constrains($0, calendar: calendar) }
    }

    private static func constrains(
        _ criterion: SearchCriterion, calendar: Calendar
    ) -> Bool {
        guard WPUniversalDateField.field(forID: criterion.fieldID) != nil else { return false }
        switch criterion.op {
        case .dateRange:
            return FindDateBounds.parseDay(criterion.value, calendar: calendar) != nil
                || FindDateBounds.parseDay(criterion.secondValue ?? "", calendar: calendar) != nil
        case .withinLast:
            let hours = Double(criterion.value.trimmingCharacters(in: .whitespaces))
            return (hours ?? 0) > 0
        // A non-date operator on a date field cannot be authored through the page;
        // if one ever appears in a stored payload it constrains nothing rather
        // than silently matching nothing.
        default:
            return false
        }
    }

    /// Whether `object` satisfies **every** universal criterion.
    ///
    /// An inert criterion is skipped, so a half-edited row never empties the
    /// window. A dated criterion is *not* satisfied by an undated object
    /// (`48 §3` rule 1): "things from May" does not include things of unknown
    /// date, and the alternative — nil matching everything — silently un-narrows
    /// a narrowed search (the `37 §16.4` lesson).
    public static func matches(
        _ object: WPObject,
        criteria: [SearchCriterion],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        for criterion in criteria where constrains(criterion, calendar: calendar) {
            guard let field = WPUniversalDateField.field(forID: criterion.fieldID) else {
                continue
            }
            guard SearchCriterionEvaluator.matches(
                criterion, value: field.value(for: object), now: now, calendar: calendar)
            else { return false }
        }
        return true
    }

    /// The criteria as a half-open instant range per field, for a provider that
    /// can prefilter (`48 §7.2`). Nil when nothing constrains.
    ///
    /// Several criteria on one field **intersect**, matching the Match-All
    /// semantics: the tightest lower bound and the tightest upper bound win.
    public static func bounds(
        _ criteria: [SearchCriterion],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> WPUniversalDateBounds? {
        var bounds = WPUniversalDateBounds()
        for criterion in criteria where constrains(criterion, calendar: calendar) {
            guard let field = WPUniversalDateField.field(forID: criterion.fieldID) else {
                continue
            }
            var from: Date?
            var until: Date?
            switch criterion.op {
            case .dateRange:
                from = FindDateBounds.parseDay(criterion.value, calendar: calendar)
                if let upperDay = FindDateBounds.parseDay(
                    criterion.secondValue ?? "", calendar: calendar)
                {
                    until = FindDateBounds.exclusiveUpper(ofDay: upperDay, calendar: calendar)
                }
            case .withinLast:
                guard let hours = Double(criterion.value.trimmingCharacters(in: .whitespaces)),
                      hours > 0
                else { continue }
                from = now.addingTimeInterval(-hours * 3600)
            default:
                continue
            }
            switch field {
            case .created:
                bounds.createdFrom = tightestLower(bounds.createdFrom, from)
                bounds.createdUntil = tightestUpper(bounds.createdUntil, until)
            case .updated:
                bounds.updatedFrom = tightestLower(bounds.updatedFrom, from)
                bounds.updatedUntil = tightestUpper(bounds.updatedUntil, until)
            }
        }
        return bounds.isEmpty ? nil : bounds
    }

    private static func tightestLower(_ existing: Date?, _ candidate: Date?) -> Date? {
        guard let candidate else { return existing }
        guard let existing else { return candidate }
        return max(existing, candidate)
    }

    private static func tightestUpper(_ existing: Date?, _ candidate: Date?) -> Date? {
        guard let candidate else { return existing }
        guard let existing else { return candidate }
        return min(existing, candidate)
    }
}

/// Numeric bound parsing and seeding for `.number` / `.byteSize` columns
/// (`36 §8`). Seed text always rounds *outward*, so the range a freshly
/// targeted column opens with can never exclude a row that is already showing.
public enum FindNumberBounds {
    private static let byteUnits: [(suffix: String, scale: Double)] = [
        ("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3), ("B", 1),
    ]

    public static func parseNumber(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces))
    }

    /// A bare byte count or a `12 MB`-style suffix, decimal 1000-based to agree
    /// with the `ByteCountFormatter(countStyle: .file)` the cells display.
    public static func parseByteSize(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).uppercased()
        guard !trimmed.isEmpty else { return nil }
        for unit in byteUnits where trimmed.hasSuffix(unit.suffix) {
            let value = trimmed.dropLast(unit.suffix.count).trimmingCharacters(in: .whitespaces)
            guard let number = Double(value) else { return nil }
            return number * unit.scale
        }
        return Double(trimmed)
    }

    /// Whole numbers, rounded outward (`36 §8`).
    public static func numberText(_ value: Double, roundingUp: Bool) -> String {
        String(format: "%.0f", roundingUp ? value.rounded(.up) : value.rounded(.down))
    }

    /// The largest unit that fits, to one decimal, rounded outward; plain bytes
    /// below 1 KB.
    public static func byteSizeText(_ bytes: Double, roundingUp: Bool) -> String {
        let magnitude = max(0, bytes)
        guard let unit = byteUnits.first(where: { magnitude >= $0.scale && $0.scale > 1 }) else {
            return numberText(magnitude, roundingUp: roundingUp)
        }
        let scaled = magnitude / unit.scale * 10
        let rounded = (roundingUp ? scaled.rounded(.up) : scaled.rounded(.down)) / 10
        return "\(String(format: "%.1f", rounded)) \(unit.suffix)"
    }
}
