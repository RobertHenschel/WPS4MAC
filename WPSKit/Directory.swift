import Foundation

/// One person entry published by a directory provider (see
/// `ObjectProvider.providesDirectory`). Consumers reach entries through
/// `ProviderHost.directoryEntries(matching:limit:)`; the shell routes and
/// aggregates between publishers and consumers so providers stay isolated.
public struct DirectoryEntry: Sendable, Hashable {
    /// The owning provider's object URI — a real WPS object the user can open.
    public let uri: ObjectURI
    /// The name shown in completions, e.g. "Beate Henschel".
    public let displayName: String
    /// Email addresses, primary first. May be empty for phone-only people.
    public let emailAddresses: [String]
    /// Optional organization, for disambiguating completions.
    public let organization: String?
    /// **Declared** non-email identities this person answers to: a Slack
    /// display name, a chat handle — whatever a source carries *instead of* an
    /// address (`42 §3`). Never inferred: an entry lists an identity only
    /// because the user said so, which is what keeps resolution exact.
    public let identities: [String]

    public init(
        uri: ObjectURI, displayName: String, emailAddresses: [String],
        organization: String? = nil, identities: [String] = []
    ) {
        self.uri = uri
        self.displayName = displayName
        self.emailAddresses = emailAddresses
        self.organization = organization
        self.identities = identities
    }
}

/// A declared non-email identity, and the one rule for matching one.
///
/// The folding lives in the kit rather than in the publishing provider because
/// **both** sides key on it: the provider's own index, and the shell's mirror
/// of every publisher's entries. Two copies of this rule would mean a name that
/// resolves in one and not the other (the ADR-0080 lesson).
public enum DirectoryIdentity {
    /// Case- and diacritic-folded, punctuation flattened to spaces, whitespace
    /// collapsed — so "Sjöblom", "sjoblom" and "  SJOBLOM " are one identity.
    /// Returns "" for a value that folds away to nothing, which never matches.
    public static func normalized(_ raw: String) -> String {
        let folded = raw.folding(
            options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let spaced = String(folded.map { character in
            character.isLetter || character.isNumber || character.isWhitespace
                ? character : " "
        })
        return spaced.split(separator: " ").joined(separator: " ")
    }
}

/// The identity a consumer wants to add to a directory: everything it knows,
/// nothing invented. Directory providers match candidates against existing
/// entries (`directoryMatches(for:limit:)`) before any record is created.
public struct DirectoryCandidate: Sendable, Hashable {
    public let displayName: String?
    public let emailAddresses: [String]
    public let phoneNumbers: [String]
    public let organization: String?
    /// Non-email identities to declare for this person (`DirectoryIdentity`).
    /// A consumer supplies one when that is *all* the source knows — a Slack
    /// author has a display name and no address — so merging it into a person
    /// is what makes later occurrences resolve.
    public let identities: [String]

    public init(
        displayName: String? = nil, emailAddresses: [String] = [],
        phoneNumbers: [String] = [], organization: String? = nil,
        identities: [String] = []
    ) {
        self.displayName = displayName
        self.emailAddresses = emailAddresses
        self.phoneNumbers = phoneNumbers
        self.organization = organization
        self.identities = identities
    }
}

/// An exact directory lookup — never heuristic. Email lookups aggregate the
/// publishing providers; object-URI lookups route to the provider owning the
/// URI's scheme.
public enum DirectoryLookup: Sendable, Hashable {
    case emailAddress(String)
    case objectURI(ObjectURI)
}

/// How certain a duplicate match is. Only `definite` (exact email or phone)
/// may be reused automatically; everything else requires an explicit user
/// decision.
public enum DirectoryMatchStrength: Sendable, Hashable {
    case definite
    case likely
    case possible
}

/// Why a candidate matched an existing entry, for human-readable review text.
public enum DirectoryMatchReason: Sendable, Hashable {
    case exactEmail
    case exactPhone
    case exactName
    case similarName
    case organizationAndName
}

/// One existing entry a candidate probably duplicates.
public struct DirectoryDuplicateMatch: Sendable, Hashable {
    public let entry: DirectoryEntry
    public let strength: DirectoryMatchStrength
    public let reasons: [DirectoryMatchReason]

    public init(
        entry: DirectoryEntry, strength: DirectoryMatchStrength,
        reasons: [DirectoryMatchReason]
    ) {
        self.entry = entry
        self.strength = strength
        self.reasons = reasons
    }
}

/// The user's (or caller's) decision after duplicate review: create a fresh
/// entry, or merge the candidate's identity into an existing one.
public enum DirectoryAddResolution: Sendable, Hashable {
    case createNew
    case mergeInto(ObjectURI)
}

/// A structured mail address on the pasteboard: what an address pill drags,
/// and what compose fields and directory folders accept. Encoded as JSON
/// under `WPSPasteboardType.mailAddress`.
public struct MailAddressDragPayload: Codable, Sendable, Hashable {
    public let displayName: String?
    public let emailAddress: String

    public init(displayName: String?, emailAddress: String) {
        self.displayName = displayName
        self.emailAddress = emailAddress
    }

    /// The RFC 5322-style form the SMTP paths already parse:
    /// `Display Name <address>`, or the bare address without a name.
    public var formatted: String {
        guard let displayName, !displayName.isEmpty else { return emailAddress }
        return "\(displayName) <\(emailAddress)>"
    }
}

