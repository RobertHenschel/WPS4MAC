import Foundation

public struct WPHandle: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public var description: String { "H\(rawValue)" }
}

public struct WPObjectID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

public extension WPObjectID {
    static let desktop = WPObjectID(rawValue: "<WP_DESKTOP>")
    static let templates = WPObjectID(rawValue: "<WP_TEMPLATES>")
    static let drives = WPObjectID(rawValue: "<WP_DRIVES>")
    static let tags = WPObjectID(rawValue: "<WP_TAGS>")
}

public enum WPIdentity: Hashable, Sendable, Codable {
    case fileSystem(bookmark: Data?, path: String)
    case abstract(recordID: String)
    case transient(uri: ObjectURI)

    /// The canonical URI used to probe the awake-object table before awakening.
    public var uri: ObjectURI {
        switch self {
        case .fileSystem(_, let path):
            return ObjectURI(fileURL: URL(fileURLWithPath: path))
        case .abstract(let recordID):
            let escaped = recordID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
                ?? recordID
            return ObjectURI("wps://abstract/\(escaped)")
        case .transient(let uri):
            return uri
        }
    }
}

public struct WPClassDescriptor: Sendable {
    public let className: String
    public let parentClassName: String?
    public let providerID: String
    public let defaultCapabilities: ObjectCapabilities
    public let defaultTemplates: [WPDefaultAbstractTemplate]
    /// A friendly name for the Details-view Object Class column (e.g.
    /// "Folder" instead of `org.wps.fs.folder`), `15-details-view.md §7`.
    /// Additive and defaulted: absent for providers that haven't supplied one
    /// yet, in which case the column falls back to the raw `className`. Does
    /// not change the provider handshake or `apiVersion`.
    public let classDisplayName: String?
    public let awaken: @Sendable (WPIdentity, WPHandle?) async throws -> WPObject

    public init(
        className: String,
        parentClassName: String?,
        providerID: String,
        defaultCapabilities: ObjectCapabilities,
        defaultTemplates: [WPDefaultAbstractTemplate] = [],
        classDisplayName: String? = nil,
        awaken: @escaping @Sendable (WPIdentity, WPHandle?) async throws -> WPObject
    ) {
        self.className = className
        self.parentClassName = parentClassName
        self.providerID = providerID
        self.defaultCapabilities = defaultCapabilities
        self.defaultTemplates = defaultTemplates
        self.classDisplayName = classDisplayName
        self.awaken = awaken
    }
}

public struct WPDefaultAbstractTemplate: Hashable, Sendable {
    public let installationID: String
    public let title: String
    public let providerPayload: Data

    public init(installationID: String, title: String, providerPayload: Data) {
        self.installationID = installationID
        self.title = title
        self.providerPayload = providerPayload
    }
}

/// A real filesystem template product installed into `<WP_TEMPLATES>`.
/// `installationID` is persisted in classinfo settings so the shell can find
/// the template after a user rename without owning provider-specific state.
public struct WPDefaultFilesystemTemplate: Hashable, Sendable {
    public let installationID: String
    public let filename: String
    public let className: String
    public let contents: Data

    public init(
        installationID: String, filename: String, className: String, contents: Data
    ) {
        self.installationID = installationID
        self.filename = filename
        self.className = className
        self.contents = contents
    }
}

public enum WPSRuntimeError: Error, Sendable, Equatable {
    case unknownHandle(WPHandle)
    case unknownClass(String)
    case classNameUnresolved(WPIdentity)
    case invalidStoredIdentity
    case abstractRecordNotFound(String)
    case invalidAbstractState
    case unsupportedAbstractStateVersion(Int)
    case invalidShadowState
    case unsupportedShadowStateVersion(Int)
    case shadowCycle
    case shadowTargetUnavailable
    case store(String)
}

extension WPSRuntimeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unknownHandle(let handle):
            return "No WPS identity is bound to \(handle)."
        case .unknownClass(let name):
            return "The WPS class \(name) is not registered."
        case .classNameUnresolved(let identity):
            return "No WPS class could be selected for \(identity)."
        case .invalidStoredIdentity:
            return "The WPS registry contains an invalid identity record."
        case .abstractRecordNotFound(let recordID):
            return "No abstract object record exists for \(recordID)."
        case .invalidAbstractState:
            return "The WPS registry contains invalid abstract object state."
        case .unsupportedAbstractStateVersion(let version):
            return "Abstract object state schema version \(version) is not supported."
        case .invalidShadowState:
            return "The WPS registry contains invalid shadow state."
        case .unsupportedShadowStateVersion(let version):
            return "Shadow state schema version \(version) is not supported."
        case .shadowCycle:
            return "The shadow target chain contains a cycle."
        case .shadowTargetUnavailable:
            return "The original object is unavailable. You can still remove this shadow."
        case .store(let message):
            return message
        }
    }
}
