import AppKit
import Foundation

/// Optional additive surface for providers whose template artwork differs from
/// the product being torn off. Kept separate from `ObjectProvider` so slice 08
/// does not silently change the API-v1 protocol witness-table contract.
public protocol TemplateProductIconProviding: Sendable {
    func templateProductIcon(for template: WPObject, size: CGFloat) async -> NSImage?
}

/// Optional additive declaration surface for providers whose default template
/// is itself a native file rather than an INI-backed abstract object.
public protocol DefaultFilesystemTemplateProviding: Sendable {
    func defaultFilesystemTemplates() -> [WPDefaultFilesystemTemplate]
}

/// The operation a destination provider proposes for a drop. The shell shows
/// the proposal during hover and routes execution back to the provider.
///
/// This is the first slice of the cross-provider drag/drop contract; copy,
/// move, export, and transfer operations arrive with later phases.
public enum DropOperation: Sendable {
    case createFromTemplate
    /// Create a new runtime-owned shadow in the destination. The enum is shared
    /// with providers for handshake honesty, but providers must never propose
    /// or perform this operation.
    case createShadow
    /// Relocate a shadow to the destination container. Shadows are shell-owned,
    /// so the shell proposes and performs this itself; providers never return it.
    case moveShadow
    /// Record the source object as a member of the destination tag. Proposed
    /// by the built-in tag provider; plugin providers never return it.
    case tagObject
    /// The destination object accepts the hovering external content
    /// (item-targeted external drops, e.g. an image dropped on a person
    /// becomes its photo). Returned only from
    /// `dropProposal(forExternal:onto:)`.
    case acceptContent
    case notAllowed
    /// Relocate a located **abstract** object (an account, a cluster, a Search
    /// Folder, a Calendar View) into the destination container. An abstract's
    /// location *is* the INI store's `location_handle`, which the runtime owns,
    /// so — exactly like `moveShadow` — the shell proposes and performs this
    /// itself; providers never propose or perform it.
    ///
    /// Declared **last on purpose**: appending keeps every pre-existing case's
    /// tag, and a payload-free enum stays one byte, so built `.wpsprovider`
    /// bundles remain binary-compatible and the ADR-0062 lockstep `apiVersion`
    /// bump is not triggered (ADR-0171, on ADR-0087's rule).
    case moveObject
}

/// Non-object pasteboard content dropped into a WPS container (or onto an
/// object, for providers implementing `dropProposal(forExternal:onto:)`).
/// The shell extracts every plausible reading of one drag as ordered
/// candidates — image first, then URL, then text — and the first candidate a
/// destination proposes an operation for wins the hover and the drop.
public enum ExternalDropContent: Sendable, Hashable {
    /// A structured mail address dragged from an address pill
    /// (`WPSPasteboardType.mailAddress`). Decoded before the plain-text
    /// fallback, so a pill drag never degrades into a `.text` candidate.
    case mailAddress(MailAddressDragPayload)
    /// A real link drag (`public.url`); title from `public.url-name` when present.
    case url(URL, title: String?)
    /// A plain-text drag whose content may parse as a URL.
    case text(String)
    /// Image content dragged from another app: raw image bytes (a dragged
    /// image file's contents, or `public.png`/`public.jpeg`/`public.tiff`
    /// pasteboard data, capped by the shell) plus a suggested name (the
    /// dragged filename or `public.url-name`) when the pasteboard offers one.
    case image(data: Data, suggestedName: String?)
}
