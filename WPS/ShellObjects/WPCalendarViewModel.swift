import Foundation
import WPSKit

/// The pure, dependency-free half of the Calendar View (`49-calendar-view.md`):
/// the stored payload, the colour palette, and the label-contrast rule. Like
/// `WPSavedSearchModel` and `WPTagGrouping` it is free of AppKit and of every
/// shell service, so the test bundle can compile and cover it directly.

/// How much of the calendar the agenda shows at once (`49 §20`).
///
/// The mode is **remembered on the object** — a Calendar View reopens in the mode
/// it was last left in. The *anchor date* deliberately is not: a view always opens
/// on today, which is also what keeps the overnight rollover honest (`49 §8.3`).
enum CalendarViewMode: String, Codable, Sendable, Hashable, CaseIterable {
    case day
    case threeDay
    case workWeek
    case week

    /// The segmented control's label, and the one used in any message.
    var title: String {
        switch self {
        case .day: return "Day"
        case .threeDay: return "3 Days"
        case .workWeek: return "Work Week"
        case .week: return "Week"
        }
    }

    /// How many day columns the grid draws.
    var dayCount: Int {
        switch self {
        case .day: return 1
        case .threeDay: return 3
        case .workWeek: return 5
        case .week: return 7
        }
    }

    /// How far one press of an arrow moves, in days — a **page**, not a day, for
    /// every mode but Day itself. Paging by a day in Week view would slide the
    /// week by one column and leave the owner's mental "which week am I in?"
    /// answer permanently between two weeks.
    var strideDays: Int {
        switch self {
        case .day: return 1
        case .threeDay: return 3
        case .workWeek, .week: return 7
        }
    }

    /// The range starts on the anchor's own day (Day, 3 Days) or on the Monday of
    /// the anchor's week (Work Week, Week).
    var startsOnWeekBoundary: Bool {
        switch self {
        case .day, .threeDay: return false
        case .workWeek, .week: return true
        }
    }

    /// Tolerant of anything: a payload written by a future build, or by hand,
    /// falls back to Day rather than refusing to decode. The selection is the
    /// valuable part of this payload and must never be lost over a view setting.
    static func named(_ raw: String?) -> CalendarViewMode {
        guard let raw, let mode = CalendarViewMode(rawValue: raw) else { return .day }
        return mode
    }
}

/// What a Calendar View stores: which calendars it shows, and in what colour.
///
/// **The selection is an INCLUSION list**, deliberately inverting `43 §2`
/// decision 3's exclusion philosophy (`49 §4.1`). Scheduling stores *exclusions*
/// so a calendar created later is considered by default — a filter must reveal
/// new arrivals rather than swallow them. A Calendar View is the opposite kind of
/// object: it is a *curated* view, it starts empty, and defaulting a fresh
/// tear-off to "every calendar of every account" would open a wall of
/// overlapping noise on first use.
///
/// The consequence is stated rather than hidden: **a calendar created after
/// configuration arrives unchecked.** The Calendars page lists it unchecked
/// among the rest, which is the one place the owner would look.
struct WPCalendarViewPayload: Codable, Sendable, Hashable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int
    /// One entry per *selected* calendar, in selection order — which is also the
    /// order the default palette walks.
    var calendars: [SelectedCalendar]
    /// The last view mode this object was left in (`49 §20`). Persisted so a
    /// Calendar View reopens the way the owner left it; the *anchor date* is
    /// deliberately not persisted, so it always reopens on today.
    var viewMode: CalendarViewMode
    /// The colour a calendar was last shown in, keyed by
    /// `CalendarSelectionKey.storageKey` and **surviving deselection**.
    ///
    /// Without this, unchecking a calendar drops its colour with its entry, and
    /// re-checking hands it whatever the palette has free — so a check → uncheck →
    /// check cycle silently repaints it (owner report, 2026-08-04). A colour is a
    /// property of the calendar, not of the current selection.
    var colorMemory: [String: String]

    struct SelectedCalendar: Codable, Sendable, Hashable {
        /// e.g. `org.wps.provider.gcal`.
        var providerID: String
        /// The configured account's abstract record.
        var accountRecordID: String
        /// Provider-native calendar id — what `ProviderCalendarEvent.calendarID`
        /// pairs with, and what a colour is keyed by.
        var calendarID: String
        /// Last-known display name. Stored, not derived, precisely so a
        /// **signed-out** account still renders an attributable row in the
        /// picker: a network failure must never silently deselect a calendar
        /// (`49 §7.1`).
        var name: String
        /// `#RRGGBB`, or nil to fall back to the deterministic palette (`§7.2`).
        var colorHex: String?

        init(
            providerID: String, accountRecordID: String, calendarID: String,
            name: String, colorHex: String? = nil
        ) {
            self.providerID = providerID
            self.accountRecordID = accountRecordID
            self.calendarID = calendarID
            self.name = name
            self.colorHex = colorHex
        }

        /// Hand-written for the same ADR-0089 reason the payload's is: this is
        /// reached through a lenient decode, so it gets tolerant decoding
        /// *before* it ever grows a field. Identity keys default to empty rather
        /// than throwing — `WPCalendarViewPayload` drops such a row on decode, so
        /// one corrupt entry cannot poison the whole selection.
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            providerID = try values.decodeIfPresent(String.self, forKey: .providerID) ?? ""
            accountRecordID = try values.decodeIfPresent(
                String.self, forKey: .accountRecordID) ?? ""
            calendarID = try values.decodeIfPresent(String.self, forKey: .calendarID) ?? ""
            name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
            colorHex = try values.decodeIfPresent(String.self, forKey: .colorHex)
        }

        /// A row that cannot name an account *and* a calendar addresses nothing.
        var isAddressable: Bool { !accountRecordID.isEmpty && !calendarID.isEmpty }

        /// The identity a colour and a cache entry are both keyed by. `providerID`
        /// is deliberately absent: an abstract record id is already unique across
        /// providers, and including it would break the key the moment a provider
        /// is renamed.
        var key: CalendarSelectionKey {
            CalendarSelectionKey(accountRecordID: accountRecordID, calendarID: calendarID)
        }
    }

    init(
        schemaVersion: Int = currentSchemaVersion,
        calendars: [SelectedCalendar] = [],
        viewMode: CalendarViewMode = .day,
        colorMemory: [String: String] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.calendars = calendars
        self.viewMode = viewMode
        self.colorMemory = colorMemory
    }

    /// Hand-written because a synthesized `Codable` fails outright on a missing
    /// key for a non-optional property, and because this payload is reached
    /// through a lenient decode: ADR-0089's rule is that any such `Codable` gets
    /// hand-written decoding *before* it ever grows a field. Every key after
    /// `schemaVersion` is optional-with-default, so a payload written by an older
    /// build keeps decoding and an older build ignores extra keys.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        calendars = (try values.decodeIfPresent([SelectedCalendar].self, forKey: .calendars) ?? [])
            .filter(\.isAddressable)
        colorMemory = try values.decodeIfPresent(
            [String: String].self, forKey: .colorMemory) ?? [:]
        // Decoded through the tolerant `named(_:)` rather than as a raw
        // `CalendarViewMode`: an unrecognised spelling must cost the owner a view
        // setting, never the whole selection.
        viewMode = CalendarViewMode.named(
            try values.decodeIfPresent(String.self, forKey: .viewMode))
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> Self {
        let payload = try PropertyListDecoder().decode(Self.self, from: data)
        guard payload.schemaVersion > 0, payload.schemaVersion <= currentSchemaVersion else {
            throw WPSRuntimeError.unsupportedAbstractStateVersion(payload.schemaVersion)
        }
        return payload
    }

    // MARK: Read-modify-write helpers

    /// The selected calendars of one account, in stored order.
    func calendars(ofAccount accountRecordID: String) -> [SelectedCalendar] {
        calendars.filter { $0.accountRecordID == accountRecordID }
    }

    func isSelected(_ key: CalendarSelectionKey) -> Bool {
        calendars.contains { $0.key == key }
    }

    /// The colour this calendar already has: the one its selection paints, else
    /// the one remembered from an earlier selection. `nil` means it has never had
    /// one and is free to take a palette entry.
    ///
    /// A *selected* calendar answers with what the grid actually paints — its
    /// stored hex when that parses, else the deterministic fallback — so the
    /// picker's well and the block can never disagree.
    func knownColorHex(for key: CalendarSelectionKey) -> String? {
        if let selection = calendars.first(where: { $0.key == key }) {
            return CalendarViewPalette.hex(CalendarViewPalette.color(for: selection))
        }
        guard let remembered = colorMemory[key.storageKey],
              CalendarViewPalette.parse(remembered) != nil
        else { return nil }
        return remembered
    }

    /// Checking a calendar **assigns it a colour immediately** if it has none, so
    /// the well is never empty and two calendars checked in a row never collide
    /// (`49 §7`). Selecting an already-selected calendar refreshes its remembered
    /// name and keeps its colour.
    ///
    /// `colorHex` is what the caller is already *showing* for this calendar (the
    /// picker's stable assignment, §7.2). Passing it is what makes checking a
    /// visual no-op; `nil` falls back to the remembered colour, then to the next
    /// free palette entry.
    mutating func select(
        providerID: String, accountRecordID: String, calendarID: String, name: String,
        colorHex: String? = nil
    ) {
        let key = CalendarSelectionKey(accountRecordID: accountRecordID, calendarID: calendarID)
        if let index = calendars.firstIndex(where: { $0.key == key }) {
            calendars[index].name = name
            calendars[index].providerID = providerID
            if let colorHex {
                calendars[index].colorHex = colorHex
                remember(colorHex, for: key)
            }
            return
        }
        let assigned = colorHex
            ?? knownColorHex(for: key)
            ?? CalendarViewPalette.nextColorHex(after: calendars.map(\.colorHex))
        calendars.append(SelectedCalendar(
            providerID: providerID, accountRecordID: accountRecordID, calendarID: calendarID,
            name: name, colorHex: assigned))
        remember(assigned, for: key)
    }

    /// Drops the entry but **keeps the colour**, so re-checking restores exactly
    /// what was on screen rather than re-rolling the palette.
    ///
    /// The colour is captured here rather than trusted to have been recorded at
    /// selection time, so a payload written before `colorMemory` existed keeps its
    /// colours through their first uncheck too.
    mutating func deselect(_ key: CalendarSelectionKey) {
        if let hex = knownColorHex(for: key) { remember(hex, for: key) }
        calendars.removeAll { $0.key == key }
    }

    mutating func setColorHex(_ hex: String?, for key: CalendarSelectionKey) {
        guard let index = calendars.firstIndex(where: { $0.key == key }) else { return }
        calendars[index].colorHex = hex
        if let hex { remember(hex, for: key) }
    }

    private mutating func remember(_ hex: String, for key: CalendarSelectionKey) {
        colorMemory[key.storageKey] = hex
    }
}

/// The `(account, calendar)` pair that identifies one calendar across every
/// provider — the colour key, the cache key, and what an event's
/// `accountRecordID` + `calendarID` resolve to.
struct CalendarSelectionKey: Sendable, Hashable {
    let accountRecordID: String
    let calendarID: String

    init(accountRecordID: String, calendarID: String) {
        self.accountRecordID = accountRecordID
        self.calendarID = calendarID
    }

    /// The pair flattened into one string, for a dictionary that has to survive a
    /// plist round trip (`WPCalendarViewPayload.colorMemory`) and for the
    /// fallback hash. The NUL separator is load-bearing: without it
    /// (`"a"` + `"bc"`) and (`"ab"` + `"c"`) are the same calendar.
    var storageKey: String { accountRecordID + "\u{0}" + calendarID }
}

/// The Calendar View colour vocabulary (`49 §7.2`).
///
/// Colour is the **owner's** choice here, not the provider's (owner decision 7),
/// which is what keeps both calendar APIs' own colour fields out of the picture
/// entirely. This supplies the defaults so the owner never has to pick before
/// seeing anything.
enum CalendarViewPalette {
    /// Ten distinguishable hues, walked in order of first selection. Beyond ten
    /// it wraps — visibly, which is the honest failure for a view with twelve
    /// calendars checked.
    static let hexes: [String] = [
        "#2869C8",  // blue
        "#D63A30",  // red
        "#4A963A",  // green
        "#844AB6",  // purple
        "#1E8C8E",  // teal
        "#E09E20",  // amber
        "#C2559A",  // magenta
        "#7A5C3E",  // brown
        "#4F5D75",  // slate
        "#8FBF3F",  // lime
    ]

    /// The colour to hand a newly checked calendar: the first palette entry no
    /// current selection is using, else wrap by how many are already assigned.
    /// Order of first selection, so two calendars checked in a row differ.
    static func nextColorHex(after used: [String?]) -> String {
        let taken = Set(used.compactMap { $0?.uppercased() })
        if let free = hexes.first(where: { !taken.contains($0.uppercased()) }) { return free }
        return hexes[taken.count % hexes.count]
    }

    /// The colour for a selection that stored none. Keyed by identity so it is
    /// **stable across relaunches by construction** (the `TimelineShapeAssignment`
    /// rule, `41 §7`).
    ///
    /// Deliberately a hand-rolled FNV-1a rather than `hashValue`: Swift seeds
    /// `Hasher` per process, so `hashValue` would hand the same calendar a
    /// different colour on every launch — the exact opposite of what "stable by
    /// construction" means.
    static func fallbackColorHex(for key: CalendarSelectionKey) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.storageKey.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hexes[Int(hash % UInt64(hexes.count))]
    }

    /// The colour every calendar in the picker shows — **checked or not** — so
    /// that checking or unchecking one never changes its colour.
    ///
    /// The rule the owner reported broken (2026-08-04): an unchecked row used to
    /// show `fallbackColorHex`, and checking it stored whatever
    /// `nextColorHex` had free, so the well visibly flipped on every toggle. Here
    /// a calendar that already has a colour — selected, or merely remembered from
    /// an earlier selection — keeps it, and only a calendar that has never had one
    /// draws from the palette. The caller then persists exactly the hex it was
    /// already showing, which makes the toggle a visual no-op in both directions.
    ///
    /// `keys` is the picker's own display order, so the assignment is stable for a
    /// stable listing; beyond ten calendars it wraps, visibly.
    static func assignedColors(
        for keys: [CalendarSelectionKey], payload: WPCalendarViewPayload
    ) -> [CalendarSelectionKey: String] {
        var assigned: [CalendarSelectionKey: String] = [:]
        var taken: Set<String> = []

        func take(_ hex: String) { taken.insert(hex.uppercased()) }

        for key in keys {
            guard let hex = payload.knownColorHex(for: key) else { continue }
            assigned[key] = hex
            take(hex)
        }
        // A selected calendar the listing never returned (signed-out account,
        // deleted server-side) still owns its colour, and must not have it handed
        // to a listed one behind its back.
        for selection in payload.calendars where assigned[selection.key] == nil {
            take(CalendarViewPalette.hex(CalendarViewPalette.color(for: selection)))
        }

        var wrap = 0
        for key in keys where assigned[key] == nil {
            if let free = hexes.first(where: { !taken.contains($0.uppercased()) }) {
                assigned[key] = free
                take(free)
            } else {
                assigned[key] = hexes[wrap % hexes.count]
                wrap += 1
            }
        }
        return assigned
    }

    /// The colour a block is actually painted: the stored one when it parses,
    /// else the deterministic fallback. A garbage `colorHex` is never fatal and
    /// never invisible — it simply falls back.
    static func color(for selection: WPCalendarViewPayload.SelectedCalendar) -> WPSColor {
        parse(selection.colorHex)
            ?? parse(fallbackColorHex(for: selection.key))
            ?? WPSColor(hex: 0x28_69_C8)
    }

    /// `#RRGGBB` (or bare `RRGGBB`) → a colour. nil for anything else, so the
    /// caller falls back rather than painting black.
    static func parse(_ hex: String?) -> WPSColor? {
        guard var text = hex?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return WPSColor(hex: value)
    }

    /// A colour → `#RRGGBB`, for storing what a colour well produced.
    static func hex(_ color: WPSColor) -> String {
        func channel(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(
            format: "#%02X%02X%02X",
            channel(color.red), channel(color.green), channel(color.blue))
    }

    /// Black or white on a block of this colour — **computed, never chosen**
    /// (`49 §7.2`). The owner's reference picture has white text on saturated
    /// blocks and dark text on pale ones, and getting this wrong makes events
    /// unreadable rather than merely ugly.
    ///
    /// The kit already owns this rule as `WPSColor.preferredForeground` (WCAG
    /// contrast ratio, not a naive luminance threshold — plan 31 measured that
    /// the threshold form fails on mid-tones like amber). Reused rather than
    /// re-derived, so a tag pill and a calendar block cannot disagree.
    static func labelColor(on fill: WPSColor) -> WPSColor { fill.preferredForeground }
}
