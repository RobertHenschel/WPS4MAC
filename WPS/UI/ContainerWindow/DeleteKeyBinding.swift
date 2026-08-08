import AppKit
import WPSKit

/// The Delete-key contract shared by the icon canvas and the Details list, so
/// the two views' object behavior never forks (`15-details-view.md §5`).
///
/// Kept dependency-free and compiled into `WPSTests` — the `TypeAheadMatcher`
/// / `ContainerPaneRouting` precedent — because the rule that carries the risk
/// is a *decision*, not drawing: which command a keystroke performs, and when
/// it must perform none at all.
///
/// The shell deliberately owns no delete verb here. The key is a shortcut for
/// a provider command that opted in with `isDeleteKeyDefault`; an object
/// offering none leaves the event to the responder chain, so Delete keeps
/// whatever meaning it already had everywhere else in the shell.
enum DeleteKeyBinding {
    /// ⌫ (keyCode 51) and ⌦ (117), unmodified. A chord belongs to whoever
    /// else claims it — ⌥⌫ in particular is a text gesture and must never
    /// throw mail away.
    static func isDeleteKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard keyCode == 51 || keyCode == 117 else { return false }
        return modifiers.intersection(.deviceIndependentFlagsMask)
            .isDisjoint(with: [.command, .control, .option, .shift])
    }

    /// The one command a Delete keystroke performs on `selection`, or nil when
    /// it must be passed on untouched.
    ///
    /// Every selected object has to offer a delete-key command and they must
    /// all carry the same id, so one keystroke can never mean two different
    /// things in a mixed selection. An object already running a command
    /// suppresses the whole keystroke rather than half of it — a partially
    /// applied Delete over a multi-row selection is far worse than none.
    static func command(
        for selection: [WPObject],
        commands: [ObjectURI: [ProviderObjectCommand]],
        busy: Set<ObjectURI>
    ) -> ProviderObjectCommand? {
        guard !selection.isEmpty else { return nil }
        var resolved: ProviderObjectCommand?
        for object in selection {
            guard !busy.contains(object.uri),
                let match = (commands[object.uri] ?? []).first(where: \.isDeleteKeyDefault)
            else { return nil }
            if let resolved, resolved.id != match.id { return nil }
            resolved = resolved ?? match
        }
        return resolved
    }
}
