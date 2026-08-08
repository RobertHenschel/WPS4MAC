import Foundation

/// Shell-posted notifications a provider's own UI may observe.
///
/// Providers never post these — the shell owns them. They exist because a
/// provider window (the IMAP reading pane) sometimes has to react to a shell
/// state change that no `ObjectProvider` call reports, and inventing a host
/// callback for each one would grow the protocol (and the witness table) for
/// what is really a broadcast.
public enum WPSNotifications {
    /// The people directory's contents changed: a person was added, edited,
    /// renamed, or removed, or the folder was rescanned and differs
    /// (`40 §5.3`). Views showing address pills should re-resolve. Posted on
    /// the main thread with no object and no user info; it is a hint to
    /// re-ask, never a payload.
    public static let peopleDirectoryDidChange = Notification.Name(
        "org.wps.peopleDirectoryDidChange")
}
