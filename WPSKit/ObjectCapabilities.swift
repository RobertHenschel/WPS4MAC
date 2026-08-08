import Foundation

/// Capability flags the shell queries instead of special-casing object types.
public struct ObjectCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let open = ObjectCapabilities(rawValue: 1 << 0)
    public static let container = ObjectCapabilities(rawValue: 1 << 1)
    public static let properties = ObjectCapabilities(rawValue: 1 << 2)
    public static let shadowable = ObjectCapabilities(rawValue: 1 << 3)
    public static let refresh = ObjectCapabilities(rawValue: 1 << 4)
    public static let rename = ObjectCapabilities(rawValue: 1 << 5)
    public static let delete = ObjectCapabilities(rawValue: 1 << 6)
    public static let trash = ObjectCapabilities(rawValue: 1 << 7)
    public static let templateable = ObjectCapabilities(rawValue: 1 << 8)
    public static let exportable = ObjectCapabilities(rawValue: 1 << 9)
    public static let revealInFinder = ObjectCapabilities(rawValue: 1 << 10)
    public static let editableContent = ObjectCapabilities(rawValue: 1 << 11)
    /// The object can be moved to a provider-configured archive destination.
    public static let archive = ObjectCapabilities(rawValue: 1 << 12)
    /// The object itself is a template (the OS/2 OBJSTYLE_TEMPLATE style bit).
    public static let template = ObjectCapabilities(rawValue: 1 << 13)
    /// The provider can return a complete, authoritative human-readable text
    /// snapshot. This is deliberately distinct from editable content.
    public static let textContent = ObjectCapabilities(rawValue: 1 << 14)
}
