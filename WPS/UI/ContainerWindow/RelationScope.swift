import Foundation
import WPSKit

/// The one active relation scope of a container window
/// (`38-thread-scope-in-mail-view.md §5`): "this window is showing one Thread".
///
/// Pure and unit-tested, the `FindFilter` / `DeleteKeyBinding` /
/// `ListSelectionRange` precedent — `ContainerWindowController` cannot be
/// compiled into the test bundle, so the rules that decide *whether* to scope,
/// *what* is in scope, and *what the bar says* live here instead of in the
/// controller. Like `FindFilter`, it is handed an already-resolved
/// `DetailsValue` rather than an object, so it needs neither the view layer nor
/// a provider.
struct RelationScope: Equatable {
    /// From `ObjectRelation.name` — "Thread".
    let relationName: String
    /// The details column whose value is the group key.
    let keyColumnID: String
    /// The anchor's key. Compared exactly: a Message-ID is an identifier, not a
    /// search term, so this is never a pattern match.
    let key: String
    /// The relation's fallback key column and the anchor's value for it
    /// (`38 §17`): a row whose primary key differs may still join through this.
    /// nil when the relation declares none or the anchor has no value.
    let secondaryKeyColumnID: String?
    let secondaryKey: String?
    /// The relation's corroboration column and the anchor's tokens for it
    /// (`38 §20`): when the column is set, a fallback match additionally
    /// requires one shared token — for IMAP, one shared correspondent, which is
    /// what stops a form subject ("ThinLinc Evaluation") joining every
    /// independent conversation that used it. Both nil/empty when the relation
    /// declares no corroboration.
    let corroborationColumnID: String?
    let corroborationTokens: Set<String>
    /// What was selected when the scope was established. The bar labels itself
    /// from this object's title, and it is what a re-scope compares against.
    let anchorURI: ObjectURI
    /// A column to reveal for the scope's lifetime, if the relation named one.
    let contextColumnID: String?

    /// A row is in scope when its key column carries the same text — **or**,
    /// when the relation declares a fallback key, when that column's value
    /// matches the anchor's (`38 §17`) **and**, when the relation also declares
    /// a corroboration column, the row shares at least one corroboration token
    /// with the anchor (`38 §20`). Key comparisons are exact; corroboration is
    /// set intersection, never a pattern.
    ///
    /// A row with no value for a required column is **out** of scope — the same
    /// reading `FindFilter` gives "show me the ones where this says X", and the
    /// reason a message with no References/In-Reply-To/Message-ID at all does
    /// not join every other keyless message into one bogus thread. The same
    /// rule gates corroboration: a row with no tokens corroborates nothing.
    func contains(
        _ value: DetailsValue, secondaryValue: DetailsValue = .none,
        corroborationValue: DetailsValue = .none
    ) -> Bool {
        if RelationScoping.key(from: value) == key { return true }
        guard let secondaryKey,
            RelationScoping.key(from: secondaryValue) == secondaryKey
        else { return false }
        guard corroborationColumnID != nil else { return true }
        return !corroborationTokens.isDisjoint(
            with: RelationScoping.tokens(from: corroborationValue))
    }
}

enum RelationScoping {
    /// The group key a details value carries, or nil when it carries none.
    /// Whitespace-trimmed so a provider padding its value cannot split a group.
    static func key(from value: DetailsValue) -> String? {
        guard case .text(let text) = value else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A corroboration value read as a token set (`38 §20`): the `.text`
    /// value's whitespace-separated tokens, exactly as the provider wrote them.
    /// The shell never interprets a token — for IMAP each one is a lowercased
    /// correspondent address, but that is the provider's business.
    static func tokens(from value: DetailsValue) -> Set<String> {
        guard case .text(let text) = value else { return [] }
        return Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    /// Whether a settled selection establishes a scope, and which one.
    ///
    /// Returns nil — meaning *leave the current scope alone* — when the
    /// selection is not exactly one object (a multi-selection must not disturb
    /// what is on screen mid-gesture, `38 §9.1`), when the object's provider
    /// declares no relation, when the object carries no key, or when the key is
    /// the one Escape just dismissed.
    static func scope(
        relation: ObjectRelation?,
        anchorURI: ObjectURI?,
        keyValue: DetailsValue,
        secondaryKeyValue: DetailsValue = .none,
        corroborationValue: DetailsValue = .none,
        selectionCount: Int,
        suppressed: RelationScope?
    ) -> RelationScope? {
        guard selectionCount == 1,
            let relation,
            let anchorURI,
            let key = key(from: keyValue)
        else { return nil }
        // The fallback key only exists when the relation declares the column
        // *and* the anchor carries a value — an anchor with an empty subject
        // must not subject-join anything.
        let secondaryColumnID = relation.secondaryKeyColumnID
        var secondaryKey =
            secondaryColumnID != nil ? Self.key(from: secondaryKeyValue) : nil
        // When the relation gates its fallback on corroboration, an anchor
        // with no tokens has nothing to corroborate *with* — the fallback is
        // dropped whole rather than carried around unmatchable (`38 §20`), so
        // every consumer (membership, sameGroup, the provider's own walk)
        // degrades to the strict primary key together.
        var corroborationTokens: Set<String> = []
        if secondaryKey != nil, relation.corroborationColumnID != nil {
            corroborationTokens = tokens(from: corroborationValue)
            if corroborationTokens.isEmpty { secondaryKey = nil }
        }
        let scope = RelationScope(
            relationName: relation.name, keyColumnID: relation.keyColumnID,
            key: key,
            secondaryKeyColumnID: secondaryKey != nil ? secondaryColumnID : nil,
            secondaryKey: secondaryKey,
            corroborationColumnID:
                secondaryKey != nil ? relation.corroborationColumnID : nil,
            corroborationTokens: secondaryKey != nil ? corroborationTokens : [],
            anchorURI: anchorURI,
            contextColumnID: relation.contextColumnID)
        // Escape must stay dismissed for the whole *visible* thread, not just
        // for the exact anchor: the subject fallback means two members of one
        // displayed thread can carry different primary keys, and clicking the
        // other one straight after Escape must not re-narrow.
        if let suppressed, sameGroup(suppressed, scope) { return nil }
        return scope
    }

    /// Whether two scopes select the same group: equal primary keys, or a
    /// matching fallback key on both sides — corroborated, when the relation
    /// gates its fallback, by the two anchors sharing a token (`38 §20`).
    /// Drives both re-scope avoidance (clicking around inside a thread only
    /// changes the reading pane) and Escape's suppression.
    static func sameGroup(_ a: RelationScope?, _ b: RelationScope) -> Bool {
        guard let a else { return false }
        if a.key == b.key { return true }
        guard let aSecondary = a.secondaryKey, aSecondary == b.secondaryKey
        else { return false }
        guard a.corroborationColumnID != nil || b.corroborationColumnID != nil
        else { return true }
        return !a.corroborationTokens.isDisjoint(with: b.corroborationTokens)
    }

    /// Union of the rows the container itself lists and the members fetched
    /// from elsewhere, **local first and by URI**, so a member that is both
    /// (the anchor's own mailbox is searched too, since the listing is only a
    /// window onto the newest messages) appears once, as the container's own
    /// object. Display order does not matter — the Details view sorts — but
    /// determinism does.
    static func union<Element>(
        local: [Element], foreign: [Element], uri: (Element) -> ObjectURI
    ) -> [Element] {
        var seen = Set(local.map(uri))
        return local + foreign.filter { seen.insert(uri($0)).inserted }
    }

    /// What a reload of the container does to the active scope (`38 §19`).
    enum ReloadOutcome: Equatable {
        /// The scope still describes what is on screen.
        case keep
        /// The anchor left this container but its group still has members:
        /// forget the anchor's stale overlay copy and stay narrowed.
        case dropAnchorGhost
        /// The anchor left and nothing else is in scope: the window must widen
        /// back to the whole container, exactly as Escape does.
        case clear
    }

    /// Decides that, from the container's listing before and after a reload.
    ///
    /// The signal is deliberately *"the anchor **was** a child of this
    /// container and no longer is"*, not merely "is absent": a scoped list can
    /// hold foreign members, and trashing one of *those* (a Sent reply, `38
    /// §9.2`) leaves the window looking at a thread that is still perfectly
    /// well anchored. Comparing the two listings is what tells the two apart.
    ///
    /// `survivingLocalURIs` is the **container's own** rows still in scope, the
    /// overlay deliberately excluded: a moved message keeps its group key, so
    /// the copy the search finds at its new location would otherwise count as
    /// a survivor and keep the window narrowed to the very message that just
    /// left it. Nothing of this container left in the group means there is
    /// nothing here to stay narrowed *to*. The controller resolves it, since it
    /// is the only place a details column can be evaluated.
    static func reloadOutcome(
        scope: RelationScope?,
        listedBefore: Set<ObjectURI>,
        listedAfter: Set<ObjectURI>,
        survivingLocalURIs: Set<ObjectURI>
    ) -> ReloadOutcome {
        guard let scope,
            listedBefore.contains(scope.anchorURI),
            !listedAfter.contains(scope.anchorURI)
        else { return .keep }
        return survivingLocalURIs.isEmpty ? .clear : .dropAnchorGhost
    }

    /// The scope bar's count phrase: "7 messages · 3 from other folders".
    ///
    /// `noun` is the member class's display name ("Message"), so the bar reads
    /// naturally without the shell knowing what it is showing; the foreign
    /// clause is omitted entirely when nothing came from elsewhere, rather than
    /// saying "0 from other folders".
    static func countPhrase(total: Int, foreign: Int, noun: String?) -> String {
        let word = (noun?.isEmpty == false ? noun! : "item").lowercased()
        let plural = total == 1 ? word : "\(word)s"
        let count = "\(total) \(plural)"
        guard foreign > 0 else { return count }
        return "\(count) · \(foreign) from other folders"
    }
}
