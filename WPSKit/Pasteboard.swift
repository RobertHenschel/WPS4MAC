import AppKit

/// The app-private pasteboard types shared by the shell's container views and
/// provider-owned windows (reading panes, compose fields), so both sides can
/// produce and consume the same drags without linking each other.
public enum WPSPasteboardType {
    /// A WPS object drag: the payload is the object's URI string. Written by
    /// the shell's icon canvas and details list; provider windows may consume
    /// it (e.g. compose recipient fields resolving a person).
    public static let objectURI = NSPasteboard.PasteboardType("org.wps.object-uri")

    /// A structured mail address: the payload is a JSON-encoded
    /// `MailAddressDragPayload`. Written by address pills; consumed by
    /// compose recipient fields and directory-provider folders. Writers
    /// should also set `.string` to the payload's `formatted` form so
    /// external apps receive a sensible plain-text drop.
    public static let mailAddress = NSPasteboard.PasteboardType("org.wps.mail-address")
}

