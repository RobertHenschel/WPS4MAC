import AppKit

/// Incremental "type the first letters of a title to select it" state, shared
/// by the container views. Pure and view-agnostic: it owns only the typed
/// prefix and its timeout and answers *which* title matches; selecting the
/// object and scrolling it into view stay with the caller.
struct TypeAheadMatcher {
    /// A keystroke this long after the previous one starts a fresh prefix.
    var timeout: TimeInterval = 1.0

    private var buffer = ""
    private var lastInput: TimeInterval = 0

    var isActive: Bool { !buffer.isEmpty }

    /// The printable characters `event` contributes, or nil when it isn't a
    /// type-ahead keystroke at all (modifier chords, control keys, newlines) —
    /// the caller then passes the event to the next responder unchanged.
    static func input(from event: NSEvent) -> String? {
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        guard event.modifierFlags.intersection(disallowedModifiers).isEmpty,
            let raw = event.charactersIgnoringModifiers,
            !raw.isEmpty,
            raw.rangeOfCharacter(from: .controlCharacters) == nil,
            raw.rangeOfCharacter(from: .newlines) == nil
        else {
            return nil
        }
        return raw
    }

    /// Appends `input` — starting a new prefix when the previous keystroke has
    /// aged out — and returns the index of the first matching title, if any.
    /// Matching is case- and diacritic-insensitive.
    mutating func match(input: String, at timestamp: TimeInterval, titles: [String]) -> Int? {
        if timestamp - lastInput > timeout { buffer = "" }
        lastInput = timestamp
        buffer += Self.folded(input)
        return titles.firstIndex { Self.folded($0).hasPrefix(buffer) }
    }

    mutating func reset() {
        buffer = ""
        lastInput = 0
    }

    /// Clears an in-progress prefix and reports whether there was one, so
    /// Escape is only swallowed when it actually cancelled a type-ahead.
    @discardableResult
    mutating func resetIfActive() -> Bool {
        guard isActive else { return false }
        reset()
        return true
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
