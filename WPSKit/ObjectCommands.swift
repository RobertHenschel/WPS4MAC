import Foundation

/// A provider-declared context-menu command for one object.
public struct ProviderObjectCommand: Sendable, Hashable {
    public let id: String
    public let title: String
    public let isOpenVariant: Bool
    public let isDefaultOpenVariant: Bool
    /// The command the Delete key invokes on this object, when the shell's
    /// container views have focus. The shell owns no delete verb of its own
    /// here — the key is purely a shortcut for a command a provider opted in,
    /// so an object that declares none leaves the keystroke to the responder
    /// chain. Only a standalone command may claim it (an Open variant is
    /// navigation, not a verb), and the shell honours at most one per object.
    public let isDeleteKeyDefault: Bool

    public init(
        id: String,
        title: String,
        isOpenVariant: Bool,
        isDefaultOpenVariant: Bool = false,
        isDeleteKeyDefault: Bool = false
    ) {
        self.id = id
        self.title = title
        self.isOpenVariant = isOpenVariant
        self.isDefaultOpenVariant = isOpenVariant && isDefaultOpenVariant
        self.isDeleteKeyDefault = !isOpenVariant && isDeleteKeyDefault
    }
}
