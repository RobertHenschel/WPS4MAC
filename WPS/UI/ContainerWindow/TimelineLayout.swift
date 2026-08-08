import Foundation
import WPSKit

/// Everything the Tag Timeline view computes that is not drawing
/// (`41-tag-timeline-view.md §7`). Dependency-free on purpose — no AppKit, no
/// services, no `Date()` — so the axis mapping, the tick arithmetic, the
/// bucket stacking, the filter matrix, the chip identities and the shape
/// assignment are all testable without a window. `TimelinePane.swift` is a thin
/// canvas over the results.

// MARK: - The member

/// One member of a tag, reduced to what the timeline needs
/// (`41 §4`). Produced by `WPTagService.timelineMembers(of:)` in a single
/// snapshot-first pass, so class, date and participants can never come from
/// three different sources for the same member.
struct WPTimelineMember: Sendable {
    /// The member shadow — the selection identity and the open path, so
    /// switching Timeline ⇄ Details keeps the selection (both list shadows).
    let shadow: WPShadow
    /// nil = the member's class is not known yet (the plan-30 Unresolved case).
    let className: String?
    /// Pluralized, plan-30 rule; "Unresolved" for the nil class.
    let displayClassName: String
    let title: String
    /// nil = undated: no `.date` column, or nothing resolved to read one from.
    let date: Date?
    let participants: [WPParticipant]
    /// The persisted column descriptors behind this member's class, in
    /// declaration order — the preview card's label/value grid reads them.
    let columns: [WPSnapshotColumn]

    var shadowURI: ObjectURI { shadow.uri }
    var targetHandle: WPHandle { shadow.targetHandle }
    var classKey: String { TimelineClassKey.key(className) }
}

// MARK: - Routing (`41 §8`)

enum TimelinePaneRouting {
    /// Timeline is offered for a **`WPTag`** and nothing else: not the Tags
    /// folder (a `WPFolder`), not a tag's by-type group, not a search folder,
    /// and not the Templates folder's tag *template*, which has no members and
    /// could only ever show an empty axis. Widening this later is a one-line
    /// change, which is exactly why the rule lives on its own.
    static func offersTimeline(for container: WPObject & WPContainer) -> Bool {
        guard let tag = container as? WPTag else { return false }
        return !tag.capabilities.contains(.template)
    }
}

// MARK: - Class identity

enum TimelineClassKey {
    /// A sentinel rather than `nil` so the filter, the chips and the style map
    /// can all be keyed by `String`. Namespaced so it cannot collide with a
    /// real reverse-DNS class name.
    static let unresolved = "wps.timeline.unresolved"
    static let unresolvedDisplayName = "Unresolved"

    static func key(_ className: String?) -> String { className ?? unresolved }
}

// MARK: - The event date (`41 §5`)

enum TimelineDateRule {
    /// The member's moment in time: the value of the **first non-`internalOnly`
    /// `.date`-kind column, in declaration order, that actually carries a
    /// date**.
    ///
    /// The "actually carries a date" half matters more than it looks.
    /// `WPSnapshotColumn` lists are per *provider*, not per class — the union of
    /// everything that provider ever declared, in registration order — so a
    /// Slack message's column list contains the conversation's "Last Message"
    /// date ahead of its own. A message has no value for it, so skipping
    /// valueless columns is what makes one provider-wide list answer correctly
    /// for each of its classes.
    static func eventDate(
        columns: [WPSnapshotColumn], value: (String) -> DetailsValue
    ) -> Date? {
        for column in columns where column.kind == .date && !column.internalOnly {
            if case .date(let date) = value(column.id) { return date }
        }
        return nil
    }

    /// The member's moment in time as of `48 §8`: the object's (or snapshot's)
    /// **`updatedAt`** when it has one — which coalesces to `createdAt`, so an
    /// immutable object still answers — else the column heuristic above.
    ///
    /// The universal dates retire the heuristic's two documented wrongs going
    /// forward (`41 §5`): a Person was placed by their *Birthday*, because that
    /// was the first `.date` column their provider declares, and an RT ticket was
    /// undated entirely, because its Opened/Last Updated columns are `.number`
    /// relative phrases. The heuristic **stays** as the fallback: a snapshot
    /// written before plan 48 carries no dates, and it must keep its place on the
    /// timeline until the next resolution refreshes it (`41`'s own drain pattern).
    static func eventDate(
        universal: Date?, columns: [WPSnapshotColumn], value: (String) -> DetailsValue
    ) -> Date? {
        universal ?? eventDate(columns: columns, value: value)
    }

    /// The column ids whose values are address pills — the input to the
    /// shell-side participant derivation (`41 §6.1`).
    static func addressPillColumnIDs(in columns: [WPSnapshotColumn]) -> [String] {
        columns.filter { $0.kind == .addressPills }.map(\.id)
    }
}

// MARK: - The preview card's value grid (`41 §3.1`)

enum TimelinePreviewRows {
    struct Row: Equatable {
        let columnID: String
        let title: String
        let value: DetailsValue
    }

    /// Every non-`internalOnly` column that has something to show, in
    /// declaration order. Internal columns (a thread key, a person's address
    /// list) are machinery and never reach a human; a `.none` value would draw
    /// an empty row in a card whose whole job is to be scannable.
    static func rows(
        columns: [WPSnapshotColumn], value: (String) -> DetailsValue
    ) -> [Row] {
        var seen = Set<String>()
        var rows: [Row] = []
        for column in columns where !column.internalOnly {
            guard seen.insert(column.id).inserted else { continue }
            let resolved = value(column.id)
            guard !resolved.isNone else { continue }
            rows.append(Row(columnID: column.id, title: column.title, value: resolved))
        }
        return rows
    }
}

// MARK: - Participants and the People panel (`41 §6`)

enum TimelineParticipantIdentity {
    /// Chip identity, in the plan's priority order: a directory-resolved
    /// address keys by the **person**, so one person's two addresses are one
    /// chip; an unresolved address keys case-insensitively by address; a
    /// name-only participant (a Slack author) keys by its folded name and is
    /// therefore **never** merged with a directory person of the same name —
    /// plan 40's standing refusal to match people by name.
    static func key(for participant: WPParticipant, resolvedPersonURI: ObjectURI?) -> String? {
        if let resolvedPersonURI { return "person:" + resolvedPersonURI.rawValue }
        let address = participant.address?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !address.isEmpty { return "addr:" + address }
        let name = participant.name?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return name.isEmpty ? nil : "name:" + name
    }
}

struct TimelinePersonChip: Equatable {
    let key: String
    /// What the chip says: the directory display name for a known person, else
    /// the `AddressPillPresentation` text ("Name <address>" or the bare
    /// address), else the bare name.
    let text: String
    /// Green (a directory person) versus neutral — the Mail View rule.
    let resolved: Bool
    /// How many members this person participates in; the panel's sort key.
    let memberCount: Int
    /// The keys this chip absorbed: the raw `addr:`/`name:` keys of every
    /// address and declared identity a directory person answered to. Empty for
    /// an unresolved chip, which is its own only constituent. A directory edit
    /// can merge or split chips mid-view, and this is what lets the selected
    /// state survive it (`TimelineChipSelection`).
    let constituentKeys: [String]
    /// The resolved person's object URI, for "Open Person". Nil when unresolved.
    let personURI: ObjectURI?
    /// The raw addresses this chip stands for, for an **unresolved** chip: what
    /// "Add to Person" would write. Empty on a resolved chip, which has nothing
    /// left to declare.
    let unresolvedAddresses: [String]
    /// The raw display names this chip stands for, same purpose: what
    /// "Merge into Person" would declare as an identity (`42 §5`).
    let unresolvedNames: [String]
}

enum TimelinePeopleIndex {
    struct Result: Equatable {
        let chips: [TimelinePersonChip]
        /// The distinct chip keys of each member, index-aligned with the input.
        /// A member with none is immune to the people filter (`41 §2.5`).
        let keysByMember: [[String]]
    }

    /// One pass over every member's participants, producing both the panel's
    /// chips and the per-member keys the filter tests.
    ///
    /// `resolve` is the people directory (`40 §5`, widened by `42 §4`): the
    /// whole participant goes in, so an addressed one resolves by exact address
    /// and a name-only one by an exact **declared** identity. Passing the
    /// participant rather than a bare address is what keeps that precedence in
    /// one place instead of split across every caller.
    static func build(
        participantsByMember: [[WPParticipant]],
        resolve: (WPParticipant) -> (uri: ObjectURI, displayName: String)?
    ) -> Result {
        var order: [String] = []
        var texts: [String: String] = [:]
        var resolvedURIs: [String: ObjectURI] = [:]
        var counts: [String: Int] = [:]
        var constituents: [String: [String]] = [:]
        var addresses: [String: [String]] = [:]
        var names: [String: [String]] = [:]
        var keysByMember: [[String]] = []

        for participants in participantsByMember {
            var memberKeys: [String] = []
            var seenInMember = Set<String>()
            for participant in participants {
                let address = participant.address?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let name = participant.name?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolution = resolve(participant)
                guard let key = TimelineParticipantIdentity.key(
                    for: participant, resolvedPersonURI: resolution?.uri)
                else { continue }
                if texts[key] == nil {
                    order.append(key)
                    texts[key] = text(for: participant, resolvedName: resolution?.displayName)
                    if let resolution { resolvedURIs[key] = resolution.uri }
                } else if let name = resolution?.displayName, !name.isEmpty {
                    // A merged chip is named by the directory whichever of its
                    // constituents was seen first.
                    texts[key] = name
                }
                if resolution != nil {
                    // The key this participant *would* have had unresolved —
                    // which is exactly what a later directory edit could split
                    // this chip back into.
                    if let raw = TimelineParticipantIdentity.key(
                        for: participant, resolvedPersonURI: nil),
                       !(constituents[key]?.contains(raw) ?? false)
                    {
                        constituents[key, default: []].append(raw)
                    }
                } else {
                    // Kept only for an unresolved chip: this is the material the
                    // "merge into a person" gesture writes (`42 §5`).
                    if !address.isEmpty, !(addresses[key]?.contains(address) ?? false) {
                        addresses[key, default: []].append(address)
                    }
                    // A display name that merely repeats the address says
                    // nothing about who this is, and declaring it as an identity
                    // would be storing noise.
                    if !name.isEmpty,
                       name.caseInsensitiveCompare(address) != .orderedSame,
                       !(names[key]?.contains(name) ?? false)
                    {
                        names[key, default: []].append(name)
                    }
                }
                guard seenInMember.insert(key).inserted else { continue }
                memberKeys.append(key)
                counts[key, default: 0] += 1
            }
            keysByMember.append(memberKeys)
        }

        var chips: [TimelinePersonChip] = []
        chips.reserveCapacity(order.count)
        for key in order {
            chips.append(TimelinePersonChip(
                key: key,
                text: texts[key] ?? key,
                resolved: resolvedURIs[key] != nil,
                memberCount: counts[key] ?? 0,
                constituentKeys: constituents[key] ?? [],
                personURI: resolvedURIs[key],
                unresolvedAddresses: addresses[key] ?? [],
                unresolvedNames: names[key] ?? []))
        }
        // Most-involved first, then alphabetically — the people who explain the
        // tag are at the top of a panel that scrolls.
        chips.sort { lhs, rhs in
            if lhs.memberCount != rhs.memberCount { return lhs.memberCount > rhs.memberCount }
            return lhs.text.localizedCaseInsensitiveCompare(rhs.text) == .orderedAscending
        }
        return Result(chips: chips, keysByMember: keysByMember)
    }

    private static func text(for participant: WPParticipant, resolvedName: String?) -> String {
        let address = participant.address?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !address.isEmpty else {
            if let resolvedName, !resolvedName.isEmpty { return resolvedName }
            return participant.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        // The one text rule the Details columns and the reading pane already
        // share, so a person reads identically in all three (`40 §6.1`).
        return AddressPillPresentation.makePill(
            for: AddressPillInput(name: participant.name, address: address),
            resolvedName: resolvedName).text
    }
}

// MARK: - Collapsing an unresolved chip into a person (`42 §5`)

/// The pure half of the People panel's right-click gesture: what a merge would
/// write, and which people to offer.
///
/// Ranking runs over the directory service's **already-mirrored** entries, and
/// that is a requirement, not an optimization: a popping `NSMenu` cannot await,
/// so anything it needs must already be in memory (the ADR-0125 rule). It is
/// also why ranking is a suggestion order only — the write itself is exact, and
/// the user picks.
enum TimelinePersonMerge {
    struct Suggestion: Equatable {
        let uri: ObjectURI
        let displayName: String
        /// Higher is a better guess. Exposed so a test can pin the ordering
        /// rules rather than just the resulting sequence.
        let score: Int
    }

    /// What to write for this chip. Nil when there is nothing to declare — a
    /// resolved chip, or one whose only content folded away to nothing.
    static func candidate(for chip: TimelinePersonChip) -> DirectoryCandidate? {
        guard !chip.resolved else { return nil }
        let addresses = chip.unresolvedAddresses
        // A name-only chip's name becomes a declared **identity**; a chip that
        // has an address contributes the address, and its header name only as
        // the person's display name if one is being created.
        let identities = addresses.isEmpty ? chip.unresolvedNames : []
        guard !addresses.isEmpty || !identities.isEmpty else { return nil }
        return DirectoryCandidate(
            displayName: chip.unresolvedNames.first,
            emailAddresses: addresses,
            identities: identities)
    }

    static func suggestions(
        for chip: TimelinePersonChip, entries: [DirectoryEntry], limit: Int = 5
    ) -> [Suggestion] {
        guard !chip.resolved else { return [] }
        let chipNames = chip.unresolvedNames.map(DirectoryIdentity.normalized)
            .filter { !$0.isEmpty }
        let chipTokens = Set(chipNames.flatMap { $0.split(separator: " ").map(String.init) })
        let chipLocalParts = Set(chip.unresolvedAddresses.compactMap(localPart))

        var scored: [Suggestion] = []
        for entry in entries {
            var score = 0
            let entryName = DirectoryIdentity.normalized(entry.displayName)
            let entryIdentities = Set(
                entry.identities.map(DirectoryIdentity.normalized)).subtracting([""])
            // An exact name match is the single strongest hint, and the one that
            // makes the common case ("Robert Henschel" from Slack, Robert
            // Henschel in People) a two-click fix. It is still only a
            // suggestion: nothing resolves until the user confirms, which is
            // the whole difference from matching people by name automatically.
            if chipNames.contains(entryName)
                || chipNames.contains(where: { entryIdentities.contains($0) })
            {
                score += 100
            }
            // Same mailbox at a different domain — `wilsj@cendio.se` against a
            // person who already has `wilsj@cendio.com`. Not fuzzy: the local
            // parts are equal.
            let entryLocalParts = Set(entry.emailAddresses.compactMap(localPart))
            if !chipLocalParts.isDisjoint(with: entryLocalParts) { score += 50 }
            let entryTokens = Set(entryName.split(separator: " ").map(String.init))
            score += 10 * chipTokens.intersection(entryTokens).count
            guard score > 0 else { continue }
            scored.append(Suggestion(uri: entry.uri, displayName: entry.displayName, score: score))
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                == .orderedAscending
        }
        return Array(scored.prefix(max(0, limit)))
    }

    private static func localPart(_ address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let at = trimmed.firstIndex(of: "@") else { return nil }
        let local = String(trimmed[trimmed.startIndex..<at])
        return local.isEmpty ? nil : local
    }
}

// MARK: - Marker shapes and the Object Types panel (`41 §2.4`)

enum TimelineShape: String, CaseIterable, Equatable, Sendable {
    case circle
    case diamond
    case square
    case triangle
    case invertedTriangle
    case pentagon
    case hexagon
    case star
}

struct TimelineMarkerStyle: Equatable, Sendable {
    let shape: TimelineShape
    /// Index into the view's small hue palette. Shape stays the primary
    /// encoding: colour must never be the only difference between two classes
    /// (`20 §27`, the colour-vision rule this project follows).
    let colorIndex: Int
}

struct TimelineTypeChip: Equatable {
    let key: String
    let displayName: String
    let style: TimelineMarkerStyle
    let memberCount: Int
}

enum TimelineShapeAssignment {
    /// The three the owner named. Keyed by class name, so a class that is not
    /// installed simply never appears.
    static let pinnedShapes: [String: TimelineShape] = [
        "org.wps.imap.message": .circle,
        "org.wps.slack.message": .diamond,
        "org.wps.fs.file": .square,
    ]

    /// Every other class present takes the next shape from this fixed cycle, in
    /// the panel's own display-name order — deterministic across relaunches by
    /// construction, with no persistence.
    static let cycle: [TimelineShape] = [
        .triangle, .invertedTriangle, .pentagon, .hexagon, .star,
    ]

    /// `classes` must already be in panel order (see `TimelineTypeIndex.chips`).
    static func styles(
        for classes: [(key: String, displayName: String)]
    ) -> [String: TimelineMarkerStyle] {
        var result: [String: TimelineMarkerStyle] = [:]
        var cycleIndex = 0
        for (index, entry) in classes.enumerated() {
            let shape: TimelineShape
            if let pinned = pinnedShapes[entry.key] {
                shape = pinned
            } else {
                shape = cycle[cycleIndex % cycle.count]
                cycleIndex += 1
            }
            result[entry.key] = TimelineMarkerStyle(shape: shape, colorIndex: index)
        }
        return result
    }
}

enum TimelineTypeIndex {
    /// The legend and the type filter, in one ordering so a marker's shape and
    /// its legend entry can never disagree: display name, with the Unresolved
    /// bucket pinned last exactly as a grouped tag window pins it (`30 §1.6`).
    static func chips(
        classKeys: [String], displayNames: [String: String]
    ) -> [TimelineTypeChip] {
        var counts: [String: Int] = [:]
        for key in classKeys { counts[key, default: 0] += 1 }
        let ordered = counts.keys
            .map { (key: $0, displayName: displayName($0, displayNames)) }
            .sorted { lhs, rhs in
                let lhsLast = lhs.key == TimelineClassKey.unresolved
                let rhsLast = rhs.key == TimelineClassKey.unresolved
                if lhsLast != rhsLast { return rhsLast }
                let byName = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                return byName == .orderedSame ? lhs.key < rhs.key : byName == .orderedAscending
            }
        let styles = TimelineShapeAssignment.styles(for: ordered)
        return ordered.map {
            TimelineTypeChip(
                key: $0.key, displayName: $0.displayName,
                style: styles[$0.key] ?? TimelineMarkerStyle(shape: .circle, colorIndex: 0),
                memberCount: counts[$0.key] ?? 0)
        }
    }

    private static func displayName(_ key: String, _ names: [String: String]) -> String {
        if key == TimelineClassKey.unresolved { return TimelineClassKey.unresolvedDisplayName }
        return names[key] ?? key
    }
}

// MARK: - The filter matrix (`41 §2.5`)

struct TimelineFilter: Equatable {
    let selectedClassKeys: Set<String>
    let selectedParticipantKeys: Set<String>

    /// AND across the two panels, OR within each. A member with **no** known
    /// participants is controlled by the type panel alone: deselecting people
    /// must never hide a plain file, which has none and never will.
    func isVisible(classKey: String, participantKeys: [String]) -> Bool {
        guard selectedClassKeys.contains(classKey) else { return false }
        guard !participantKeys.isEmpty else { return true }
        return participantKeys.contains { selectedParticipantKeys.contains($0) }
    }
}

// MARK: - Chip selected-state across a rebuild (`41 §12`)

enum TimelineChipSelection {
    /// Which chips stay **deselected** after the panels are rebuilt.
    ///
    /// Everything is selected by default, so the state actually carried is the
    /// *deselection*. Three rules, in this order:
    ///
    /// - a chip whose key (or any constituent) is new was never deselected, so
    ///   it comes up selected — a member draining in must be visible;
    /// - a chip whose key survived keeps whatever it had;
    /// - a **merged** chip (a directory edit folded two addresses into one
    ///   person) is deselected only if *every* previously-known constituent
    ///   was — i.e. it is selected iff any constituent was selected.
    static func carriedDeselection(
        chips: [(key: String, constituents: [String])],
        previousDeselected: Set<String>,
        previousKeys: Set<String>
    ) -> Set<String> {
        var result = Set<String>()
        for chip in chips {
            let known = ([chip.key] + chip.constituents).filter { previousKeys.contains($0) }
            guard !known.isEmpty else { continue }
            if known.allSatisfy({ previousDeselected.contains($0) }) { result.insert(chip.key) }
        }
        return result
    }

    /// Everything a rebuild has to remember to apply the rule above next time.
    static func knownKeys(
        chips: [(key: String, constituents: [String])]
    ) -> Set<String> {
        var result = Set<String>()
        for chip in chips {
            result.insert(chip.key)
            result.formUnion(chip.constituents)
        }
        return result
    }

    /// The two panel-header gestures (`41 §3.2`).
    enum Bulk {
        case selectAll
        case selectNone
    }

    /// The deselection a bulk gesture leaves behind. Stated once, so the People
    /// and Object Types panels cannot drift, and so the state stays expressed as
    /// a *de*selection — the same representation `carriedDeselection` carries
    /// across a rebuild.
    ///
    /// Select None deselects exactly the keys the panel is showing: a chip that
    /// appears later is new, and `carriedDeselection` brings a new chip up
    /// selected on purpose (a member draining in must be visible).
    static func bulkDeselection(_ bulk: Bulk, chipKeys: [String]) -> Set<String> {
        switch bulk {
        case .selectAll: return []
        case .selectNone: return Set(chipKeys)
        }
    }
}

// MARK: - The axis (`41 §7`)

struct TimelineScale: Equatable {
    let start: Date
    let end: Date
    let minX: CGFloat
    let maxX: CGFloat

    /// A zoom narrower than this reads as a broken axis and makes `date(atX:)`
    /// numerically silly; a rubber band is clamped to it.
    static let minimumSpan: TimeInterval = 60

    init(start: Date, end: Date, minX: CGFloat, maxX: CGFloat) {
        let span = end.timeIntervalSince(start)
        if span >= Self.minimumSpan {
            self.start = start
            self.end = end
        } else {
            // Grow symmetrically around the midpoint rather than pushing one
            // edge, so a degenerate range stays centred where it was dragged.
            let midpoint = start.addingTimeInterval(max(span, 0) / 2)
            self.start = midpoint.addingTimeInterval(-Self.minimumSpan / 2)
            self.end = midpoint.addingTimeInterval(Self.minimumSpan / 2)
        }
        self.minX = minX
        self.maxX = max(maxX, minX + 1)
    }

    var span: TimeInterval { end.timeIntervalSince(start) }
    var width: CGFloat { maxX - minX }

    func x(for date: Date) -> CGFloat {
        minX + width * CGFloat(date.timeIntervalSince(start) / span)
    }

    func date(atX x: CGFloat) -> Date {
        let fraction = Double((x - minX) / width)
        return start.addingTimeInterval(span * fraction)
    }

    /// The full span of a tag: oldest to newest dated member, padded so the
    /// extreme markers are not drawn on the axis's own end caps. A tag whose
    /// members all share one instant — or has exactly one dated member — gets a
    /// ±1 day window, because a zero-width axis has no picture to show.
    static func fullSpan(
        of dates: [Date], padding: Double = 0.02
    ) -> (start: Date, end: Date)? {
        guard let oldest = dates.min(), let newest = dates.max() else { return nil }
        let raw = newest.timeIntervalSince(oldest)
        guard raw > 0 else {
            let day: TimeInterval = 86_400
            return (oldest.addingTimeInterval(-day), newest.addingTimeInterval(day))
        }
        let pad = raw * padding
        return (oldest.addingTimeInterval(-pad), newest.addingTimeInterval(pad))
    }

    /// The rubber band's result: ordered, clamped to the minimum span, and
    /// never wider than the span it is zooming into.
    static func zoomInterval(
        fromX: CGFloat, toX: CGFloat, in scale: TimelineScale
    ) -> (start: Date, end: Date) {
        let lower = min(fromX, toX)
        let upper = max(fromX, toX)
        let start = scale.date(atX: max(lower, scale.minX))
        let end = scale.date(atX: min(upper, scale.maxX))
        guard end.timeIntervalSince(start) >= minimumSpan else {
            let midpoint = start.addingTimeInterval(end.timeIntervalSince(start) / 2)
            return (
                midpoint.addingTimeInterval(-minimumSpan / 2),
                midpoint.addingTimeInterval(minimumSpan / 2))
        }
        return (start, end)
    }
}

// MARK: - Ticks

struct TimelineTickStep: Equatable {
    let component: Calendar.Component
    let stride: Int

    /// Only used to choose a step, never to place one — placement is calendar
    /// arithmetic, so months and leap years stay honest.
    var approximateSeconds: TimeInterval {
        let unit: TimeInterval
        switch component {
        case .year: unit = 31_556_952
        case .month: unit = 2_629_746
        case .day: unit = 86_400
        case .hour: unit = 3_600
        default: unit = 60
        }
        return unit * TimeInterval(stride)
    }
}

struct TimelineTick: Equatable {
    let date: Date
    let label: String
}

enum TimelineTicks {
    /// Coarse to fine. The first step whose spacing clears
    /// `minimumSpacing` wins, so labels never collide at the current width.
    static let steps: [TimelineTickStep] = [
        TimelineTickStep(component: .year, stride: 50),
        TimelineTickStep(component: .year, stride: 25),
        TimelineTickStep(component: .year, stride: 10),
        TimelineTickStep(component: .year, stride: 5),
        TimelineTickStep(component: .year, stride: 2),
        TimelineTickStep(component: .year, stride: 1),
        TimelineTickStep(component: .month, stride: 6),
        TimelineTickStep(component: .month, stride: 3),
        TimelineTickStep(component: .month, stride: 1),
        TimelineTickStep(component: .day, stride: 7),
        TimelineTickStep(component: .day, stride: 2),
        TimelineTickStep(component: .day, stride: 1),
        TimelineTickStep(component: .hour, stride: 12),
        TimelineTickStep(component: .hour, stride: 6),
        TimelineTickStep(component: .hour, stride: 3),
        TimelineTickStep(component: .hour, stride: 1),
        TimelineTickStep(component: .minute, stride: 30),
        TimelineTickStep(component: .minute, stride: 15),
        TimelineTickStep(component: .minute, stride: 5),
        TimelineTickStep(component: .minute, stride: 1),
    ]

    /// The **finest** step that still leaves `minimumSpacing` points between
    /// labels: walking coarse to fine, the last candidate still wide enough
    /// wins. Falls back to the coarsest step when even 50-year ticks would
    /// collide, and to the finest when the axis is down at
    /// `TimelineScale.minimumSpan` and nothing is too dense.
    static func step(
        span: TimeInterval, width: CGFloat, minimumSpacing: CGFloat
    ) -> TimelineTickStep {
        guard span > 0, width > 0 else { return steps[steps.count - 1] }
        let secondsPerPoint = span / Double(width)
        let required = secondsPerPoint * Double(max(minimumSpacing, 1))
        var chosen = steps[0]
        for candidate in steps {
            guard candidate.approximateSeconds >= required else { break }
            chosen = candidate
        }
        return chosen
    }

    /// Calendar arithmetic throughout, with the calendar (and therefore the
    /// time zone) injected — a `Calendar.current` here would make every tick
    /// test machine-dependent.
    static func ticks(
        from: Date, to: Date, width: CGFloat, minimumSpacing: CGFloat = 64,
        calendar: Calendar, locale: Locale = .current, limit: Int = 512
    ) -> [TimelineTick] {
        guard to > from else { return [] }
        let step = step(span: to.timeIntervalSince(from), width: width,
                        minimumSpacing: minimumSpacing)
        guard var cursor = anchor(for: step, before: from, calendar: calendar) else { return [] }
        var result: [TimelineTick] = []
        var guardCount = 0
        while cursor < from, guardCount < limit {
            guard let next = calendar.date(
                byAdding: step.component, value: step.stride, to: cursor)
            else { return [] }
            cursor = next
            guardCount += 1
        }
        while cursor <= to, result.count < limit {
            result.append(TimelineTick(
                date: cursor,
                label: label(for: cursor, step: step, calendar: calendar, locale: locale)))
            guard let next = calendar.date(
                byAdding: step.component, value: step.stride, to: cursor)
            else { break }
            cursor = next
        }
        return result
    }

    /// The boundary of the next coarser unit, so a 3-month step lands on
    /// Jan/Apr/Jul/Oct rather than on whatever month the range happens to open
    /// in, and a 5-year step lands on a multiple of five.
    private static func anchor(
        for step: TimelineTickStep, before date: Date, calendar: Calendar
    ) -> Date? {
        var components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute], from: date)
        switch step.component {
        case .year:
            guard let year = components.year else { return nil }
            components = DateComponents(
                year: step.stride > 1 ? year - (((year % step.stride) + step.stride) % step.stride)
                                      : year,
                month: 1, day: 1, hour: 0, minute: 0, second: 0)
        case .month:
            components = DateComponents(
                year: components.year, month: 1, day: 1, hour: 0, minute: 0, second: 0)
        case .day:
            components = DateComponents(
                year: components.year, month: components.month, day: 1,
                hour: 0, minute: 0, second: 0)
        case .hour:
            components = DateComponents(
                year: components.year, month: components.month, day: components.day,
                hour: 0, minute: 0, second: 0)
        default:
            components = DateComponents(
                year: components.year, month: components.month, day: components.day,
                hour: components.hour, minute: 0, second: 0)
        }
        return calendar.date(from: components)
    }

    private static func label(
        for date: Date, step: TimelineTickStep, calendar: Calendar, locale: Locale
    ) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        switch step.component {
        case .year:
            return String(parts.year ?? 0)
        case .month:
            // January is labelled by its year, which is what turns a multi-year
            // axis into "2023 · Jul · 2024 · Jul" without a second tick series.
            return parts.month == 1
                ? String(parts.year ?? 0)
                : formatted(date, "MMM", calendar: calendar, locale: locale)
        case .day:
            return parts.day == 1
                ? formatted(date, "MMM", calendar: calendar, locale: locale)
                : formatted(date, "MMM d", calendar: calendar, locale: locale)
        default:
            return formatted(date, "HH:mm", calendar: calendar, locale: locale)
        }
    }

    private static func formatted(
        _ date: Date, _ template: String, calendar: Calendar, locale: Locale
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.dateFormat = template
        return formatter.string(from: date)
    }
}

// MARK: - Stacking (`41 §3`)

enum TimelineStacking {
    struct Placement: Equatable {
        let index: Int
        let bucket: Int
        let row: Int
    }

    struct Result: Equatable {
        let placements: [Placement]
        /// Bucket → how many markers did not fit. Drawn as a `+N` badge at the
        /// top of the stack; zooming in spreads it out.
        let overflowByBucket: [Int: Int]
    }

    /// Markers whose x positions fall into the same pixel bucket stack upward
    /// in input order — the caller feeds them in date order. The bucket is
    /// measured in points, so its *time* resolution is zoom-relative for free:
    /// "the same time" means "indistinguishable at this zoom".
    static func stack(xs: [CGFloat], bucketWidth: CGFloat, maxRows: Int) -> Result {
        let width = max(bucketWidth, 1)
        var rows: [Int: Int] = [:]
        var placements: [Placement] = []
        var overflow: [Int: Int] = [:]
        for (index, x) in xs.enumerated() {
            let bucket = Int((x / width).rounded(.down))
            let row = rows[bucket, default: 0]
            rows[bucket] = row + 1
            if row < max(maxRows, 0) {
                placements.append(Placement(index: index, bucket: bucket, row: row))
            } else {
                overflow[bucket, default: 0] += 1
            }
        }
        return Result(placements: placements, overflowByBucket: overflow)
    }
}
