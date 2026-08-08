import Foundation

/// Runtime-owned style bits persisted for every durable abstract object.
/// Operational capabilities remain class/instance behavior; only durable WPS
/// style belongs in the common abstract-state envelope.
public struct WPObjectStyle: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let template = WPObjectStyle(rawValue: 1 << 0)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(UInt64.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Versioned common state understood by the runtime. `providerPayload` remains
/// opaque to WPSKit and is decoded only by the class/provider that owns it.
public struct WPAbstractStateEnvelope: Codable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var title: String
    public var style: WPObjectStyle
    public var providerPayload: Data
    public var containerPresentation: FolderEA?

    /// The record's universal dates (`48 §4.2`), so a provider building its
    /// account/database/archive object from `ProviderHost.abstractState(for:)`
    /// can pass them straight into the object's init.
    ///
    /// **Not part of the persisted envelope** — `CodingKeys` below deliberately
    /// omits both. They live in their own `abstract_objects` columns; encoding
    /// them into the `properties` blob as well would store the same fact twice
    /// and let a stale copy travel with a payload write.
    public var createdAt: Date?
    public var updatedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case title
        case style
        case providerPayload
        case containerPresentation
    }

    public init(
        schemaVersion: Int = WPAbstractStateEnvelope.currentSchemaVersion,
        title: String,
        style: WPObjectStyle = [],
        providerPayload: Data = Data(),
        containerPresentation: FolderEA? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.title = title
        self.style = style
        self.providerPayload = providerPayload
        self.containerPresentation = containerPresentation
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    /// Decodes the common envelope while retaining compatibility with the raw
    /// `WPShadowProperties` blobs shipped before document 10. Legacy shadows are
    /// adapted in memory and are only rewritten when an explicit update occurs.
    public static func decode(properties: Data, className: String) throws -> Self {
        do {
            let envelope = try PropertyListDecoder().decode(Self.self, from: properties)
            guard envelope.schemaVersion > 0,
                  envelope.schemaVersion <= currentSchemaVersion
            else {
                throw WPSRuntimeError.unsupportedAbstractStateVersion(
                    envelope.schemaVersion)
            }
            return envelope
        } catch let error as WPSRuntimeError {
            throw error
        } catch {
            guard className == "WPShadow",
                  let legacy = try? WPShadowProperties(decoding: properties)
            else {
                throw WPSRuntimeError.invalidAbstractState
            }
            let legacyStyle: WPObjectStyle = legacy.capabilities.contains(.template)
                ? [.template] : []
            return Self(
                title: legacy.title,
                style: legacyStyle,
                providerPayload: properties)
        }
    }
}
