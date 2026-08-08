import Foundation

/// Whether a native tag property carries one value or several.
public enum ProviderTagCardinality: String, Sendable, Hashable {
    case single
    case multiple
}

/// One discrete string property a provider scope can expose for tag mapping.
public struct ProviderTagPropertyDescriptor: Sendable, Hashable {
    public let id: String
    public let displayName: String
    public let cardinality: ProviderTagCardinality

    public init(id: String, displayName: String, cardinality: ProviderTagCardinality) {
        self.id = id
        self.displayName = displayName
        self.cardinality = cardinality
    }
}

/// A scope's currently selected provider-native mapping context and the
/// eligible discrete string properties it exposes. For Notion the `id` is the
/// selected data-source ID.
public struct ProviderTagMappingContext: Sendable, Hashable {
    /// Provider-native identity of the selected schema-bearing context.
    public let id: String
    public let displayName: String
    public let properties: [ProviderTagPropertyDescriptor]

    public init(id: String, displayName: String, properties: [ProviderTagPropertyDescriptor]) {
        self.id = id
        self.displayName = displayName
        self.properties = properties
    }
}

/// One enabled provider tag source, persisted by the shell. Provider ID, scope
/// URI, context ID, and property ID are identity; the display names and
/// cardinality are last-known UI snapshots.
public struct ProviderTagSource: Sendable, Hashable {
    public let providerID: String
    public let scopeURI: ObjectURI
    public let scopeDisplayName: String
    public let contextID: String
    public let contextDisplayName: String
    public let propertyID: String
    public let propertyDisplayName: String
    public let cardinality: ProviderTagCardinality

    public init(
        providerID: String,
        scopeURI: ObjectURI,
        scopeDisplayName: String,
        contextID: String,
        contextDisplayName: String,
        propertyID: String,
        propertyDisplayName: String,
        cardinality: ProviderTagCardinality
    ) {
        self.providerID = providerID
        self.scopeURI = scopeURI
        self.scopeDisplayName = scopeDisplayName
        self.contextID = contextID
        self.contextDisplayName = contextDisplayName
        self.propertyID = propertyID
        self.propertyDisplayName = propertyDisplayName
        self.cardinality = cardinality
    }
}

/// A request for all live objects in one scope that carry a given WPS tag name
/// through any enabled source. Carries a name, never a WPS tag ID: providers
/// need only understand native values.
public struct ProviderTagQuery: Sendable {
    public let tagName: String
    /// All enabled properties for one provider, scope URI, and active context.
    public let sources: [ProviderTagSource]

    public init(tagName: String, sources: [ProviderTagSource]) {
        self.tagName = tagName
        self.sources = sources
    }
}

/// A native mapped value currently carried by one object, with provenance.
public struct ProviderTagValue: Sendable, Hashable {
    public let name: String
    public let source: ProviderTagSource

    public init(name: String, source: ProviderTagSource) {
        self.name = name
        self.source = source
    }
}

/// Shared tag-name normalization used by both the shell and providers so a
/// provider query and a menu checkmark can never disagree about names.
///
/// Order: trim surrounding whitespace/newlines, apply Unicode canonical
/// composition (NFC) so composed and decomposed spellings compare equally, then
/// lowercase. Diacritics are intentionally preserved.
public enum ProviderTagNormalization {
    public static func normalize(_ name: String) -> String {
        name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }
}

/// One object a provider considers part of the same logical tagging group as
/// another object. The shell presents these as default-selected checkboxes
/// before applying a tag to the group.
public struct ProviderTaggingCandidate: Sendable {
    public let object: WPObject
    public let detail: String?

    public init(object: WPObject, detail: String? = nil) {
        self.object = object
        self.detail = detail
    }
}

/// Optional additive provider surface for objects whose tags commonly apply
/// to a related group, such as every message in an email thread. Kept separate
/// from `ObjectProvider` so existing provider protocol witnesses remain ABI
/// compatible.
public protocol RelatedTaggingProvider: Sendable {
    func taggingCandidates(for object: WPObject) async throws -> [ProviderTaggingCandidate]
    func shouldSuggestRelatedTags(for object: WPObject) -> Bool
}

extension RelatedTaggingProvider {
    public func shouldSuggestRelatedTags(for object: WPObject) -> Bool { false }
}

/// Optional additive host capability used when a provider creates a new object
/// that should inherit WPS-local tags from an existing object. Kept separate
/// from `ProviderHost` so older host/provider witnesses remain compatible.
public protocol ProviderTagPropagationHost: Sendable {
    func copyTags(from sourceURI: ObjectURI, to targetURI: ObjectURI)
}

