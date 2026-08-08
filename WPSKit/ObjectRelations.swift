import Foundation

/// A class-level statement that objects of this kind belong to named groups —
/// "this message's Thread", "this conversation", "this ticket's queue" — which
/// the shell may use to **scope a container view to one group**
/// (`38-thread-scope-in-mail-view.md §4`).
///
/// The shell learns three things and nothing more, so it never has to know what
/// a thread *is*: what to call the group, which details column carries the
/// group key, and which column is worth showing while scoped.
public struct ObjectRelation: Sendable, Equatable {
    /// Shown in the scope bar: "Thread: …". Capitalized as a noun.
    public let name: String

    /// The details column whose value **is** the group key. Two objects are in
    /// the same group exactly when this column's `.text` values are equal.
    ///
    /// May be `internalOnly` — the shell resolves it through
    /// `detailsValue(for:)` and never renders it, which is why IMAP's
    /// `imap.thread` (a bare Message-ID, unreadable and useless as a column)
    /// can serve as a key without ever appearing in a menu.
    public let keyColumnID: String

    /// An optional **fallback** key column: two objects are in the same group
    /// when their primary keys match **or** their secondary keys match (a
    /// missing value on either side never matches).
    ///
    /// Exists because one exact key can be provably insufficient: IMAP's
    /// header-chain key cannot reassemble a conversation in which one client
    /// wrote no threading headers at all — a real, observed case
    /// (`38 §17`) — and the normalized subject is the only join left. A
    /// provider whose primary key is complete leaves this nil.
    public let secondaryKeyColumnID: String?

    /// An optional **corroboration** column that gates the fallback key
    /// (`38 §20`): when set, a fallback match additionally requires that the
    /// two objects' values for this column — read as whitespace-separated
    /// token sets — share at least one token. The primary key is never gated.
    ///
    /// Exists because a fallback key alone can be far too loose: IMAP's
    /// normalized subject joined every independent conversation titled
    /// "ThinLinc Evaluation" across an entire account into one 136-message
    /// pseudo-thread. IMAP names its participants column here (the message's
    /// correspondents minus the account's own addresses), so a subject join
    /// also needs one shared correspondent — the Gmail heuristic. An object
    /// with **no** tokens corroborates nothing: a missing value never matches,
    /// the same rule the keys apply. Meaningless without
    /// `secondaryKeyColumnID`; a provider with no fallback leaves this nil.
    public let corroborationColumnID: String?

    /// A column worth revealing while a scope is active, because members may
    /// come from somewhere the container's own listing does not disclose. IMAP
    /// names its **Folder** column here: a Sent reply interleaved by date into
    /// an INBOX listing has nothing on the row explaining why a message the
    /// owner never received is there.
    ///
    /// The shell shows it for the duration of the scope **without persisting**
    /// it, the `applyTagsAutoReveal` precedent (`32 §6`). nil = nothing to add.
    public let contextColumnID: String?

    public init(
        name: String, keyColumnID: String, secondaryKeyColumnID: String? = nil,
        corroborationColumnID: String? = nil, contextColumnID: String? = nil
    ) {
        self.name = name
        self.keyColumnID = keyColumnID
        self.secondaryKeyColumnID = secondaryKeyColumnID
        self.corroborationColumnID = corroborationColumnID
        self.contextColumnID = contextColumnID
    }
}
