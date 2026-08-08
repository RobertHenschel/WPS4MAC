import Foundation
import WPSKit

/// One by-type bucket of a tag's membership (`30-tag-grouping.md §4`).
/// `className == nil` is the Unresolved bucket.
struct WPTagGroupMembers {
    let className: String?
    let displayName: String
    let shadows: [WPShadow]
}

@MainActor
final class WPTagService {
    private let shadows: WPShadowService
    private let abstractObjects: WPAbstractObjectService
    private let store: WPINIStore
    private let handles: WPHandleRegistry
    private let runtime: WPSRuntime
    private let classManager: WPClassManager
    private let snapshots: WPSnapshotStore

    init(shadows: WPShadowService, abstractObjects: WPAbstractObjectService, store: WPINIStore,
         handles: WPHandleRegistry, runtime: WPSRuntime, classManager: WPClassManager,
         snapshots: WPSnapshotStore) {
        self.shadows = shadows
        self.abstractObjects = abstractObjects
        self.store = store
        self.handles = handles
        self.runtime = runtime
        self.classManager = classManager
        self.snapshots = snapshots
    }

    func allTags() async throws -> [WPTag] {
        guard let folderHandle = try await handles.handle(forWellKnown: .tags) else { return [] }
        let records = try await store.abstractRecords(locatedIn: folderHandle)
        var tags: [WPTag] = []
        for record in records where record.className == ShellClassName.tag {
            if let tag = try await runtime.resolve(WPIdentity.abstract(recordID: record.recordID).uri) as? WPTag {
                tags.append(tag)
            }
        }
        return tags
    }

    func uniqueTitle(_ proposed: String) async throws -> String {
        let base = proposed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New Tag" : proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = Set(try await allTags().map { ProviderTagNormalization.normalize($0.title) })
        if !names.contains(ProviderTagNormalization.normalize(base)) { return base }
        var index = 2
        while names.contains(ProviderTagNormalization.normalize("\(base) \(index)")) { index += 1 }
        return "\(base) \(index)"
    }

    func validateRename(of tag: WPTag, to name: String) async throws {
        let normalized = ProviderTagNormalization.normalize(name)
        guard !normalized.isEmpty else { throw ProviderError.operationFailed("A tag name cannot be empty.") }
        if try await allTags().contains(where: {
            $0.recordID != tag.recordID && ProviderTagNormalization.normalize($0.title) == normalized
        }) {
            throw ProviderError.operationFailed("A tag named \(name.trimmingCharacters(in: .whitespacesAndNewlines)) already exists.")
        }
    }

    @discardableResult
    func applyTag(_ tag: WPTag, to object: WPObject) async throws -> WPShadow? {
        let target = try await shadows.operationalTarget(of: object)
        guard let targetHandle = try await durableHandle(for: target) else {
            // `createShadow` will mint ordinary filesystem/transient handles;
            // use the created shadow's durable target to maintain idempotence.
            let shadow = try await shadows.createShadow(of: target, in: tag)
            try await bumpLastUsed(tag)
            return shadow
        }
        if try await memberShadow(in: tag, targeting: targetHandle) != nil { return nil }
        let shadow = try await shadows.createShadow(of: target, in: tag)
        try await bumpLastUsed(tag)
        return shadow
    }

    func removeTag(_ tag: WPTag, from object: WPObject) async throws {
        let target = try await shadows.operationalTarget(of: object)
        guard let handle = try await durableHandle(for: target) else { return }
        if let shadow = try await memberShadow(in: tag, targeting: handle) { try await shadows.remove(shadow) }
    }

    func tags(containing object: WPObject) async throws -> Set<ObjectURI> {
        let target = try await shadows.operationalTarget(of: object)
        guard let handle = try await durableHandle(for: target) else { return [] }
        var result = Set<ObjectURI>()
        for tag in try await allTags() {
            if try await memberShadow(in: tag, targeting: handle) != nil { result.insert(tag.uri) }
        }
        return result
    }

    /// Whether this tag currently groups its members, read from the **record**
    /// rather than a `WPTag` instance: an open `ContainerWindowController`
    /// holds its container in a `let` and never re-resolves it, so a View-page
    /// toggle would otherwise look dead until the window was reopened
    /// (`30 §4`, `§9`).
    func groupsByType(recordID: String) async throws -> Bool {
        let state = try await abstractObjects.state(for: recordID)
        return (try? WPTagPayload.decode(state.providerPayload))?.groupByType ?? true
    }

    func setGroupsByType(_ enabled: Bool, on tag: WPTag) async throws {
        var payload = try await currentPayload(of: tag)
        guard payload.groupByType != enabled else { return }
        payload.groupByType = enabled
        _ = try await abstractObjects.replacePayload(
            recordID: tag.recordID, with: payload.encoded())
    }

    /// Instant-apply for the Color submenu (`31 §6`). Deliberately does **not**
    /// bump `lastUsedAt`: recoloring a tag is not using it, the same rule
    /// renaming follows (`27` decision 5).
    ///
    /// The snapshot deletion is not optional. `WPSnapshot` persists an
    /// `iconPNG` and `WPShadow.icon` falls back to it whenever the target is
    /// unresolved, so a desktop shadow of a recolored tag would keep painting
    /// the **old** colour out of SQLite on every cold start. The tag is an
    /// abstract record that always awakens locally, so the snapshot is
    /// recaptured on the next enumeration at no I/O cost. It lives here rather
    /// than in the caller so no future write path can skip it (`31 §6.3`).
    func setColor(_ color: WPSColor?, on tag: WPTag) async throws {
        var payload = try await currentPayload(of: tag)
        guard payload.color != color else { return }
        payload.color = color
        _ = try await abstractObjects.replacePayload(
            recordID: tag.recordID, with: payload.encoded())
        guard let handle = tag.handle else { return }
        try await snapshots.delete(handle)
        // The snapshot is the *cold start* half of the problem. In this
        // session, `WPShadowService` still holds the pre-write `WPTag`
        // instance as the resolved target of every shadow of this tag, and a
        // container reload alone does not discard it — so a desktop favourite
        // would keep painting the old colour until an explicit Refresh.
        await shadows.invalidateResolution(of: handle)
    }

    /// The tag's colour read from the **record**, for the same reason
    /// `groupsByType` is: a held `WPTag` instance is a snapshot.
    func color(recordID: String) async throws -> WPSColor? {
        let state = try await abstractObjects.state(for: recordID)
        return (try? WPTagPayload.decode(state.providerPayload))?.color
    }

    /// Every payload write reads the record first. A `WPTag` instance is an
    /// immutable snapshot, and `replacePayload` makes the abstract dormant and
    /// re-awakens it, so any instance held across a write (an open window, an
    /// open notebook page) is stale — writing it back would silently revert the
    /// other field.
    private func currentPayload(of tag: WPTag) async throws -> WPTagPayload {
        let state = try await abstractObjects.state(for: tag.recordID)
        return (try? WPTagPayload.decode(state.providerPayload)) ?? tag.payload
    }

    /// Every member shadow of `tag`, awakened. This is the same located-record
    /// walk `applyTag` idempotence and `deleteTag` use; the runtime union
    /// produces the identical set for a flat tag window.
    func memberShadows(of tag: WPTag) async throws -> [WPShadow] {
        guard let tagHandle = tag.handle else { return [] }
        var members: [WPShadow] = []
        for record in try await store.abstractRecords(locatedIn: tagHandle)
        where record.className == "WPShadow" {
            if let shadow = try await runtime.resolve(
                WPIdentity.abstract(recordID: record.recordID).uri) as? WPShadow
            {
                members.append(shadow)
            }
        }
        return members
    }

    /// The single classification pass behind both the tag's group folders and
    /// each group's children, so a count in a title can never disagree with the
    /// window it opens (`30 §4`).
    ///
    /// A member's class comes from its live target, else from the snapshot the
    /// awakened shadow already carries, else from the snapshot store, else it
    /// is Unresolved. A definitively-gone (stale) target has had its snapshot
    /// deleted by plan 29, so it lands in Unresolved too.
    func groupedMembers(of tag: WPTag) async throws -> [WPTagGroupMembers] {
        await groupedMembers(of: tag, members: try await memberShadows(of: tag))
    }

    /// Classifies an already-enumerated membership. The shell's grouped
    /// `contents(of:)` uses this form so a grouped tag window costs exactly one
    /// store walk — the runtime union has already produced the same shadows.
    func groupedMembers(of tag: WPTag, members: [WPShadow]) async -> [WPTagGroupMembers] {
        var classified: [(member: WPShadow, className: String?)] = []
        var displayNames: [String: String] = [:]
        for shadow in members {
            let className = await className(of: shadow)
            if let className, displayNames[className] == nil {
                displayNames[className] = await groupDisplayName(for: className)
            }
            classified.append((shadow, className))
        }
        // Display-name lookup is pre-resolved above because the bucketing rule
        // is a pure, synchronous function (`WPTagGrouping`), kept that way so
        // its ordering can be tested without the service graph.
        return WPTagGrouping.buckets(classified) { displayNames[$0] ?? $0 }.map {
            WPTagGroupMembers(
                className: $0.className, displayName: $0.displayName, shadows: $0.members)
        }
    }

    /// The same walk `groupedMembers` performs, widened with the two extra
    /// facts the Timeline view needs — the member's moment in time and the
    /// people involved in it (`41 §4`).
    ///
    /// It is a separate entry point rather than a wider `groupedMembers`
    /// because the timeline is **independent of the "Group by type" toggle**:
    /// the pane sources its own members, so a grouped tag and a flat one show
    /// the same picture.
    func timelineMembers(of tag: WPTag) async throws -> [WPTimelineMember] {
        await timelineMembers(of: tag, members: try await memberShadows(of: tag))
    }

    /// Classification per member, in the plan-30 order: live session-resolved
    /// target → the embedded `targetState` snapshot → the snapshot store → the
    /// Unresolved bucket. Class, date and participants all come from **the same
    /// source that answered the class**, so the three can never disagree within
    /// one member.
    func timelineMembers(of tag: WPTag, members: [WPShadow]) async -> [WPTimelineMember] {
        var columnsByProvider: [String: [WPSnapshotColumn]] = [:]
        var displayNames: [String: String] = [:]
        var result: [WPTimelineMember] = []
        result.reserveCapacity(members.count)

        for shadow in members {
            var className: String?
            var columns: [WPSnapshotColumn] = []
            var date: Date?
            var participants: [WPParticipant] = []

            if let target = shadow.target {
                className = target.className
                if let cached = columnsByProvider[target.providerID] {
                    columns = cached
                } else {
                    // The persisted per-provider column universe (`32 §7`) —
                    // the only class-independent record of what a provider
                    // declares, and the same list a snapshot carries, so the
                    // live and cached branches read the same schema.
                    columns = await snapshots.columns(for: target.providerID)
                    columnsByProvider[target.providerID] = columns
                }
                date = TimelineDateRule.eventDate(
                    universal: target.updatedAt, columns: columns
                ) {
                    target.detailsValue(for: $0)
                }
                participants = WPParticipantDerivation.participants(
                    of: target,
                    addressPillColumnIDs: TimelineDateRule.addressPillColumnIDs(in: columns))
            } else if let snapshot = await cachedSnapshot(for: shadow) {
                className = snapshot.className
                columns = snapshot.columns
                // The snapshot's captured dates, so a tag timeline is dated
                // offline — where the shadow's target is not there to ask
                // (`48 §8`). A pre-plan-48 row has none and falls back.
                date = TimelineDateRule.eventDate(
                    universal: snapshot.updatedAt ?? snapshot.createdAt, columns: columns
                ) {
                    snapshot.details[$0] ?? .none
                }
                // Pills are not derivable offline — `WPShadow.addressPills`
                // forwards to a target that is not there — which is exactly why
                // capture stores them (`41 §6`). A snapshot written before plan
                // 41 simply has none until its next resolution.
                participants = snapshot.participants
            }

            if let className, displayNames[className] == nil {
                displayNames[className] = await groupDisplayName(for: className)
            }
            result.append(WPTimelineMember(
                shadow: shadow,
                className: className,
                displayClassName: className.flatMap { displayNames[$0] }
                    ?? TimelineClassKey.unresolvedDisplayName,
                title: shadow.title,
                date: date,
                participants: participants,
                columns: columns))
        }
        return result
    }

    /// The shadow's own snapshot if the awakened record already carries one,
    /// else the store's. Split out because `??` takes a non-`async`
    /// autoclosure on the right.
    private func cachedSnapshot(for shadow: WPShadow) async -> WPSnapshot? {
        if let embedded = shadow.targetState.snapshot { return embedded }
        return try? await snapshots.snapshot(for: shadow.targetHandle)
    }

    /// Registers this tag's members for plan-29 background resolution under the
    /// **tag's** URI, so the Timeline pane drains whether or not the window's
    /// listing path happened to enqueue them (a grouped tag lists
    /// `WPTagGroup`s). Dual registration is safe: `enqueue` records the
    /// container mapping *before* its queue-admission guard, so a second call
    /// adds a notification target without queueing a second resolution
    /// (`30 §4`).
    func enqueueForResolution(_ members: [WPShadow], of tag: WPTag) async {
        await shadows.enqueue(members, in: tag.uri)
    }

    /// The pluralized, human-readable name of a member class. Falls back to the
    /// raw `className`, unpluralized — plan 30 sweeps a `classDisplayName` onto
    /// every provider class so this stays a genuine last resort.
    func groupDisplayName(for className: String) async -> String {
        guard let registered = await classManager.displayName(for: className) else {
            return className
        }
        return WPSClassNamePlural.pluralize(registered)
    }

    private func className(of shadow: WPShadow) async -> String? {
        if let target = shadow.target { return target.className }
        if let snapshot = shadow.targetState.snapshot { return snapshot.className }
        return try? await snapshots.snapshot(for: shadow.targetHandle)?.className
    }

    func tag(withRecordID recordID: String) async throws -> WPTag? {
        try await runtime.resolve(WPIdentity.abstract(recordID: recordID).uri) as? WPTag
    }

    func deleteTag(_ tag: WPTag) async throws {
        guard let handle = tag.handle else { throw WPSRuntimeError.invalidStoredIdentity }
        for record in try await store.abstractRecords(locatedIn: handle) where record.className == "WPShadow" {
            if let shadow = try await runtime.resolve(WPIdentity.abstract(recordID: record.recordID).uri) as? WPShadow {
                try await shadows.remove(shadow)
            }
        }
        try await abstractObjects.destroy(recordID: tag.recordID, preflight: { _, _ in }, cleanup: { _, _ in })
    }

    /// Recently-used first (`27` decision 5). The rule itself lives in the pure
    /// `WPTagRecencyOrder` so the notebook checklist and the right-click Tag
    /// submenu order tags identically.
    func ordered(_ tags: [WPTag]) -> [WPTag] {
        tags.sorted {
            WPTagRecencyOrder.precedes(
                lastUsedAt: $0.payload.lastUsedAt, title: $0.title,
                before: $1.payload.lastUsedAt, title: $1.title)
        }
    }

    /// Builds the complete, display-ready tag map for one container reload.
    /// Membership stores target handles, so resolving their registered
    /// identities keeps renamed objects correct and does not mint handles for
    /// untagged rows. Pending shadows use that same offline registry identity
    /// and receive an alias under their shadow URI for synchronous row drawing.
    ///
    /// Each tag's colour rides along with its title out of the envelope this
    /// loop already decodes, so coloured pills (`31 §8`) cost one extra payload
    /// decode *per tag* — not per row, and no extra I/O at all.
    func tagLabels(forDisplayIn objects: [WPObject]) async throws -> [ObjectURI: [WPSTagLabel]] {
        try await tagColumnData(forDisplayIn: objects).labels
    }

    /// The same walk, now also producing suggestions (`32 §5`). Membership and
    /// suggestion share one enumeration of the tag store because they need the
    /// same three things: every tag's payload, every tag's members, and the
    /// registered identity behind each member handle.
    func tagColumnData(forDisplayIn objects: [WPObject]) async throws -> WPTagColumnData {
        var displayKeysByTargetURI: [ObjectURI: Set<ObjectURI>] = [:]
        for object in objects {
            if let shadow = object as? WPShadow {
                let targetURI = if let target = shadow.target {
                    target.uri
                } else {
                    try await handles.identity(of: shadow.targetHandle)?.uri
                }
                if let targetURI {
                    displayKeysByTargetURI[targetURI, default: []].insert(object.uri)
                    displayKeysByTargetURI[targetURI, default: []].insert(targetURI)
                }
            } else {
                displayKeysByTargetURI[object.uri, default: []].insert(object.uri)
            }
        }
        guard !displayKeysByTargetURI.isEmpty,
              let tagsFolder = try await handles.handle(forWellKnown: .tags)
        else { return WPTagColumnData() }

        var result: [ObjectURI: [WPSTagLabel]] = [:]
        /// Which tags already contain each displayed object, so an
        /// already-applied tag is never also suggested. Keyed by record ID,
        /// not by name: a rename must not resurrect a suggestion. It is also
        /// the checkmark state of the right-click Tag submenu (`27 §16`).
        var appliedTagRecordIDs: [ObjectURI: Set<String>] = [:]
        var candidates: [SuggestionCandidate] = []
        /// Every tag with the one extra fact its ordering needs, sorted below.
        var menuEntries: [(entry: WPTagMenuEntry, lastUsedAt: Date?)] = []

        for tagRecord in try await store.abstractRecords(locatedIn: tagsFolder)
        where tagRecord.className == ShellClassName.tag {
            let tagState = try WPAbstractStateEnvelope.decode(
                properties: tagRecord.properties, className: tagRecord.className)
            // An undecodable payload is not a reason to drop the tag from a
            // row: fall back to the default orange, exactly as a tag with no
            // colour set behaves. It does mean the tag suggests nothing.
            let payload = try? WPTagPayload.decode(tagState.providerPayload)
            let label = WPSTagLabel(name: tagState.title, color: payload?.color)
            // Recorded before the handle guard: a tag whose handle was never
            // minted holds no members yet, but it is still a perfectly good
            // menu row — refusing to offer it would make a brand-new tag
            // untaggable-to from the very menu meant to make tagging easy.
            menuEntries.append((
                WPTagMenuEntry(recordID: tagRecord.recordID, label: label),
                payload?.lastUsedAt))
            guard let tagHandle = try await handles.handle(for: .abstract(recordID: tagRecord.recordID))
            else { continue }

            let rules = payload?.suggestionRules ?? []
            // Only a tag with an affinity rule pays for its members' snapshots.
            let affinityClasses = Set(rules.compactMap(\.effectiveMemberClassName))
            let wantsMemberSnapshots = !affinityClasses.isEmpty
            var memberSnapshots: [WPSnapshot] = []

            for memberRecord in try await store.abstractRecords(locatedIn: tagHandle)
            where memberRecord.className == "WPShadow" {
                let memberState = try WPAbstractStateEnvelope.decode(
                    properties: memberRecord.properties, className: memberRecord.className)
                let member = try WPShadowPayload.decode(memberState.providerPayload)
                if wantsMemberSnapshots,
                   let snapshot = try? await snapshots.snapshot(for: member.targetHandle),
                   affinityClasses.contains(snapshot.className)
                {
                    memberSnapshots.append(snapshot)
                }
                guard let identity = try await handles.identity(of: member.targetHandle) else { continue }
                let targetURI = identity.uri
                guard let displayKeys = displayKeysByTargetURI[targetURI] else { continue }
                for key in displayKeys {
                    result[key, default: []].append(label)
                    appliedTagRecordIDs[key, default: []].insert(tagRecord.recordID)
                }
            }

            guard !rules.isEmpty else { continue }
            candidates.append(SuggestionCandidate(
                recordID: tagRecord.recordID,
                label: label,
                rules: rules,
                dismissed: Set(payload?.dismissedTargets ?? []),
                memberValuesByRuleIndex: Self.memberValues(
                    for: rules, snapshots: memberSnapshots)))
        }
        // Still ordered by name: the Tags column sorts on the joined names, so
        // plan 28's sort chain is untouched by the colour riding along.
        for uri in result.keys {
            result[uri]?.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }

        let suggestions = candidates.isEmpty
            ? [:]
            : try await evaluateSuggestions(
                candidates, objects: objects, applied: appliedTagRecordIDs,
                displayKeysByTargetURI: displayKeysByTargetURI)
        return WPTagColumnData(
            labels: result, suggestions: suggestions,
            orderedTags: menuEntries.sorted {
                WPTagRecencyOrder.precedes(
                    lastUsedAt: $0.lastUsedAt, title: $0.entry.label.name,
                    before: $1.lastUsedAt, title: $1.entry.label.name)
            }.map(\.entry),
            appliedRecordIDs: appliedTagRecordIDs)
    }

    /// One rule-carrying tag, reduced to everything the row loop needs. Built
    /// once per reload, then reused for every visible row.
    private struct SuggestionCandidate {
        let recordID: String
        let label: WPSTagLabel
        let rules: [WPTagSuggestionRule]
        let dismissed: Set<WPHandle>
        let memberValuesByRuleIndex: [Int: Set<String>]
    }

    /// The member value set per affinity rule, built from member snapshots —
    /// no provider calls, offline-capable. A member tagged before the internal
    /// column existed simply contributes nothing until its next background
    /// resolution refreshes its snapshot, which plan 29 does every launch, so
    /// this self-heals (`32 §5.2`).
    private static func memberValues(
        for rules: [WPTagSuggestionRule], snapshots: [WPSnapshot]
    ) -> [Int: Set<String>] {
        var result: [Int: Set<String>] = [:]
        for (index, rule) in rules.enumerated() {
            guard case .memberAffinity = rule.kind,
                  let memberClassName = rule.effectiveMemberClassName,
                  let memberColumnID = rule.effectiveMemberColumnID
            else { continue }
            var values = Set<String>()
            for snapshot in snapshots where snapshot.className == memberClassName {
                guard let value = snapshot.details[memberColumnID] else { continue }
                let multiValue = snapshot.columns
                    .first { $0.id == memberColumnID }?.multiValue ?? false
                values.formUnion(
                    WPTagRuleEvaluator.memberValues(from: value, multiValue: multiValue))
            }
            result[index] = values
        }
        return result
    }

    /// Rules × visible rows of synchronous string comparison. The only I/O is
    /// the per-provider column-kind lookup (cached below) and, when some tag
    /// actually has dismissals, one **lookup-only** handle read per subject:
    /// evaluation must never mint, or every listed message would grow a
    /// registry row and a snapshot (`32 §11`).
    private func evaluateSuggestions(
        _ candidates: [SuggestionCandidate],
        objects: [WPObject],
        applied: [ObjectURI: Set<String>],
        displayKeysByTargetURI: [ObjectURI: Set<ObjectURI>]
    ) async throws -> [ObjectURI: [WPTagSuggestion]] {
        var columnKindsByProvider: [String: [String: DetailsValueKind]] = [:]
        var result: [ObjectURI: [WPTagSuggestion]] = [:]

        for object in objects {
            // A shadow row is evaluated as its resolved target. Pending,
            // unresolved and stale shadows are skipped: their snapshots carry
            // text summaries but no structured addresses, and a suggestion
            // must not fire on unverified data (`32 §5.3`).
            let subject: WPObject
            if let shadow = object as? WPShadow {
                guard !shadow.isStale, let target = shadow.target else { continue }
                subject = target
            } else {
                subject = object
            }

            let kinds: [String: DetailsValueKind]
            if let cached = columnKindsByProvider[subject.providerID] {
                kinds = cached
            } else {
                kinds = Dictionary(
                    await snapshots.columns(for: subject.providerID).map { ($0.id, $0.kind) },
                    uniquingKeysWith: { first, _ in first })
                columnKindsByProvider[subject.providerID] = kinds
            }

            let displayKeys = displayKeysByTargetURI[subject.uri] ?? [object.uri]
            // Resolved at most once per row, and only when some tag actually
            // carries a dismissal — an object with no durable handle was never
            // dismissed, so a nil result is a definitive answer worth caching.
            var subjectHandle: WPHandle?
            var didResolveSubjectHandle = false

            for candidate in candidates {
                if displayKeys.contains(where: { applied[$0]?.contains(candidate.recordID) == true }) {
                    continue
                }
                guard WPTagRuleEvaluator.matchesAnyRule(
                    candidate.rules, subject: subject, columnKinds: kinds,
                    memberValuesByRuleIndex: candidate.memberValuesByRuleIndex)
                else { continue }
                if !candidate.dismissed.isEmpty {
                    if !didResolveSubjectHandle {
                        didResolveSubjectHandle = true
                        subjectHandle = try await durableHandle(for: subject)
                    }
                    if let handle = subjectHandle, candidate.dismissed.contains(handle) {
                        continue
                    }
                }
                let suggestion = WPTagSuggestion(
                    tagRecordID: candidate.recordID, label: candidate.label)
                for key in displayKeys {
                    result[key, default: []].append(suggestion)
                }
            }
        }
        for uri in result.keys {
            result[uri]?.sort {
                $0.label.name.localizedCaseInsensitiveCompare($1.label.name) == .orderedAscending
            }
        }
        return result
    }

    /// Records that `tag` must never be suggested for `object` again. This is
    /// the **one** path that mints a handle for a suggestion — consistent with
    /// the plan-29 invariant that handles exist for objects the shell refers
    /// to, and cheap because it happens once, on an explicit gesture.
    func dismissSuggestion(of tag: WPTag, for object: WPObject) async throws {
        let target = try await shadows.operationalTarget(of: object)
        let handle: WPHandle
        if let existing = try await durableHandle(for: target) {
            handle = existing
        } else {
            handle = try await handles.mint(for: mintableIdentity(of: target))
        }
        var payload = try await currentPayload(of: tag)
        guard !payload.dismissedTargets.contains(handle) else { return }
        payload.dismissedTargets.append(handle)
        _ = try await abstractObjects.replacePayload(
            recordID: tag.recordID, with: payload.encoded())
    }

    func setSuggestionRules(_ rules: [WPTagSuggestionRule], on tag: WPTag) async throws {
        var payload = try await currentPayload(of: tag)
        guard payload.suggestionRules != rules else { return }
        payload.suggestionRules = rules
        _ = try await abstractObjects.replacePayload(
            recordID: tag.recordID, with: payload.encoded())
    }

    /// The tag's rules read from the **record**, for the same reason
    /// `groupsByType` and `color` are: a held `WPTag` instance is a snapshot.
    func suggestionRules(recordID: String) async throws -> [WPTagSuggestionRule] {
        let state = try await abstractObjects.state(for: recordID)
        return (try? WPTagPayload.decode(state.providerPayload))?.suggestionRules ?? []
    }

    private func mintableIdentity(of object: WPObject) -> WPIdentity {
        if let file = object as? WPFileSystem {
            return .fileSystem(bookmark: nil, path: file.fileURL.standardizedFileURL.path)
        }
        if let abstract = object as? WPAbstract {
            return .abstract(recordID: abstract.recordID)
        }
        return .transient(uri: object.uri)
    }

    private func memberShadow(in tag: WPTag, targeting handle: WPHandle) async throws -> WPShadow? {
        guard let tagHandle = tag.handle else { return nil }
        for record in try await store.abstractRecords(locatedIn: tagHandle) where record.className == "WPShadow" {
            let state = try WPAbstractStateEnvelope.decode(properties: record.properties, className: record.className)
            if try WPShadowPayload.decode(state.providerPayload).targetHandle == handle {
                return try await runtime.resolve(WPIdentity.abstract(recordID: record.recordID).uri) as? WPShadow
            }
        }
        return nil
    }

    private func durableHandle(for object: WPObject) async throws -> WPHandle? {
        if let handle = object.handle { return handle }
        if let file = object as? WPFileSystem {
            return try await handles.handle(for: .fileSystem(
                bookmark: nil, path: file.fileURL.standardizedFileURL.path))
        }
        if let abstract = object as? WPAbstract {
            return try await handles.handle(for: .abstract(recordID: abstract.recordID))
        }
        return try await handles.handle(for: .transient(uri: object.uri))
    }

    private func bumpLastUsed(_ tag: WPTag) async throws {
        var payload = try await currentPayload(of: tag)
        payload.lastUsedAt = Date()
        _ = try await abstractObjects.replacePayload(recordID: tag.recordID, with: payload.encoded())
    }
}
