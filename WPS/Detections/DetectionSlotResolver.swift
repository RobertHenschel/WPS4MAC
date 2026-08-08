import Foundation

/// One concrete proposed interval carried by a detection event (`43 §4`).
///
/// The model does the relative-date arithmetic — it is the only participant that
/// has read the sentence and the `Date:` header together — and this type is the
/// *verified* result. A slot is either resolved (an `interval`, plus whatever had
/// to be assumed to get one) or unresolved (a `unresolvedReason`), never silently
/// dropped and never silently corrected into a different day.
struct DetectionSlot: Sendable, Hashable {
    /// The proposal exactly as the message worded it. Always displayed beside the
    /// resolved interval: a wrong Tuesday is then visible in one glance, which is
    /// the plan's first mitigation for small-model date math (`43 §12`).
    var phrase: String
    var interval: DateInterval?
    /// The zone the times were read in — the message's stated zone when it named
    /// one, otherwise the owner's own.
    var timeZoneIdentifier: String?
    var assumedTimeZone: Bool
    var assumedDuration: Bool
    var unresolvedReason: String?

    init(
        phrase: String = "", interval: DateInterval? = nil,
        timeZoneIdentifier: String? = nil, assumedTimeZone: Bool = false,
        assumedDuration: Bool = false, unresolvedReason: String? = nil
    ) {
        self.phrase = phrase
        self.interval = interval
        self.timeZoneIdentifier = timeZoneIdentifier
        self.assumedTimeZone = assumedTimeZone
        self.assumedDuration = assumedDuration
        self.unresolvedReason = unresolvedReason
    }

    var isResolved: Bool { interval != nil && unresolvedReason == nil }
}

/// What the verdict literally said about one slot, before any verification. Kept
/// as its own type so the tolerant JSON reading (`DetectionContract`) and the
/// date arithmetic (here) stay separately testable.
struct DetectionRawSlot: Sendable, Hashable {
    var phrase: String = ""
    var start: String = ""
    var end: String = ""
    var timeZone: String = ""

    var isEmpty: Bool {
        phrase.isEmpty && start.isEmpty && end.isEmpty
    }
}

/// Pure verification of the model's date math (`43 §5.3`).
///
/// Nothing here trusts the model beyond the characters it produced: every date
/// form is parsed explicitly, every timezone token is mapped through a table this
/// project owns, and a resolution that lands outside a sane window around the
/// message's own date becomes an **unresolved** slot with its phrase intact.
enum DetectionSlotResolver {
    /// A proposal with a single time gets an hour (`43 §5.3`).
    static let assumedDurationSeconds: TimeInterval = 60 * 60
    /// The sanity window around the message's own `Date:` header. Two days back
    /// covers a message read across a timezone boundary; 550 days forward covers
    /// "same week next year" without admitting a model that hallucinated a year.
    static let sanityDaysBefore = 2
    static let sanityDaysAfter = 550

    static func resolve(_ raw: [DetectionRawSlot], messageDate: Date?) -> [DetectionSlot] {
        raw.compactMap { resolve($0, messageDate: messageDate) }
    }

    /// nil only when the element said nothing at all — neither a readable start
    /// nor a phrase. Everything else survives, resolved or not.
    static func resolve(_ raw: DetectionRawSlot, messageDate: Date?) -> DetectionSlot? {
        let phrase = raw.phrase
        var startText = raw.start
        var endText = raw.end
        var token = raw.timeZone

        // A model that was asked for a `timezone` field will still sometimes
        // append the zone to the time itself ("2026-08-04T13:00 PST").
        if let split = splitTrailingZoneToken(startText) {
            startText = split.remainder
            if token.isEmpty { token = split.token }
        }
        if let split = splitTrailingZoneToken(endText) {
            endText = split.remainder
            if token.isEmpty { token = split.token }
        }

        guard !startText.isEmpty || !phrase.isEmpty else { return nil }
        guard !startText.isEmpty else {
            return DetectionSlot(
                phrase: phrase, unresolvedReason: "No date or time was given for this proposal.")
        }

        let zone = timeZone(for: token)
        let resolvedZone = zone ?? .current
        guard let startMoment = moment(startText, in: resolvedZone) else {
            return DetectionSlot(
                phrase: phrase,
                unresolvedReason: "“\(startText)” is not a date and time this can read.")
        }
        if let messageDate, !isSane(startMoment.date, messageDate: messageDate) {
            return DetectionSlot(
                phrase: phrase,
                unresolvedReason: "“\(startText)” is not near this message's own date.")
        }

        // An explicit offset in the text fixes the instant, so nothing was
        // assumed even when the message named no zone — and there is no source
        // zone to name, so the window renders it in the owner's own.
        let identifier = startMoment.hasExplicitOffset && token.isEmpty
            ? nil : resolvedZone.identifier
        let assumedTimeZone = zone == nil && !startMoment.hasExplicitOffset
        var assumedDuration = false
        var start = startMoment.date
        var end: Date?

        if startMoment.isDateOnly {
            // A whole day was proposed. Checking the day is genuinely useful and
            // inventing a time of day is not, so the interval is the local day.
            start = dayStart(of: start, in: resolvedZone)
            end = dayStart(of: start, in: resolvedZone, addingDays: 1)
            assumedDuration = true
        }

        if !endText.isEmpty, let endMoment = moment(endText, in: resolvedZone) {
            if endMoment.isDateOnly {
                // "end": "2026-08-04" for a same-day proposal means the end of
                // that day, not its midnight.
                end = dayStart(of: endMoment.date, in: resolvedZone, addingDays: 1)
                assumedDuration = true
            } else {
                end = endMoment.date
            }
        }

        guard var finish = end else {
            return DetectionSlot(
                phrase: phrase,
                interval: DateInterval(start: start, duration: assumedDurationSeconds),
                timeZoneIdentifier: identifier, assumedTimeZone: assumedTimeZone,
                assumedDuration: true)
        }
        if finish < start {
            // The one repair worth making: the two ends arrived swapped.
            swap(&start, &finish)
        }
        if finish == start {
            // A zero-length proposal is a single proposed time — the same case
            // as an omitted end.
            finish = start.addingTimeInterval(assumedDurationSeconds)
            assumedDuration = true
        }
        return DetectionSlot(
            phrase: phrase, interval: DateInterval(start: start, end: finish),
            timeZoneIdentifier: identifier, assumedTimeZone: assumedTimeZone,
            assumedDuration: assumedDuration)
    }

    // MARK: - Timezone tokens

    /// The mail-abbreviation table, checked **before** `TimeZone(identifier:)`
    /// and `TimeZone(abbreviation:)`, which is a deliberate reordering of what
    /// `43 §5.3` describes (recorded in `43 §16`).
    ///
    /// Two reasons. `TimeZone(identifier: "EST")` succeeds and yields the *fixed*
    /// UTC−5 zone with no daylight rule, so a July "1pm EST" — which every mail
    /// sender means as America/New_York — would resolve an hour off. And the
    /// system abbreviation dictionary is not a contract this project controls.
    /// Region zones carry the daylight rules, so they are what the table names.
    static let abbreviationZones: [String: String] = [
        "PT": "America/Los_Angeles", "PST": "America/Los_Angeles",
        "PDT": "America/Los_Angeles",
        "MT": "America/Denver", "MST": "America/Denver", "MDT": "America/Denver",
        "CT": "America/Chicago", "CST": "America/Chicago", "CDT": "America/Chicago",
        "ET": "America/New_York", "EST": "America/New_York", "EDT": "America/New_York",
        "AKT": "America/Anchorage", "AKST": "America/Anchorage",
        "AKDT": "America/Anchorage",
        "HST": "Pacific/Honolulu", "HAST": "Pacific/Honolulu",
        "CET": "Europe/Berlin", "CEST": "Europe/Berlin", "MET": "Europe/Berlin",
        "WET": "Europe/Lisbon", "WEST": "Europe/Lisbon",
        "BST": "Europe/London",
        "EET": "Europe/Helsinki", "EEST": "Europe/Helsinki",
        "UTC": "GMT", "GMT": "GMT", "UT": "GMT", "Z": "GMT",
    ]

    /// nil means "the message named no usable zone" — the caller then reads the
    /// times in the owner's own zone and marks the slot **timezone assumed**.
    /// Deliberately not a fallback to UTC: a proposal with no zone is almost
    /// always in the reader's own working day.
    static func timeZone(for token: String) -> TimeZone? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let offset = fixedOffsetZone(trimmed) { return offset }
        let key = trimmed.uppercased()
        if let identifier = abbreviationZones[key], let zone = TimeZone(identifier: identifier) {
            return zone
        }
        if let zone = TimeZone(identifier: trimmed) { return zone }
        return TimeZone(abbreviation: key)
    }

    /// `+02:00`, `-0700`, `UTC+2`, `GMT-05:30`.
    private static func fixedOffsetZone(_ token: String) -> TimeZone? {
        var text = token.uppercased()
        for prefix in ["UTC", "GMT", "UT"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
            break
        }
        guard let sign = text.first, sign == "+" || sign == "-" else { return nil }
        let digits = text.dropFirst().replacingOccurrences(of: ":", with: "")
        guard !digits.isEmpty, digits.count <= 4, digits.allSatisfy(\.isNumber) else { return nil }
        let hours: Int
        let minutes: Int
        switch digits.count {
        case 1, 2:
            hours = Int(digits) ?? 0
            minutes = 0
        case 3:
            hours = Int(digits.prefix(1)) ?? 0
            minutes = Int(digits.suffix(2)) ?? 0
        default:
            hours = Int(digits.prefix(2)) ?? 0
            minutes = Int(digits.suffix(2)) ?? 0
        }
        guard hours <= 14, minutes < 60 else { return nil }
        let seconds = (hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1)
        return TimeZone(secondsFromGMT: seconds)
    }

    private static func splitTrailingZoneToken(
        _ text: String
    ) -> (remainder: String, token: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let space = trimmed.lastIndex(of: " ") else { return nil }
        let tail = String(trimmed[trimmed.index(after: space)...])
        guard tail.count >= 2, tail.count <= 5, tail.allSatisfy(\.isLetter) else { return nil }
        let head = String(trimmed[..<space]).trimmingCharacters(in: .whitespaces)
        // A bare date plus a word is not a date plus a zone.
        guard head.contains(":") || head.contains("T") else { return nil }
        return (head, tail)
    }

    // MARK: - Date forms

    struct ParsedMoment: Sendable, Equatable {
        let date: Date
        let hasExplicitOffset: Bool
        let isDateOnly: Bool
    }

    /// Formatters are constructed **fresh per call** — the established rule in
    /// this codebase (People/URL/RT), because `DateFormatter` is not `Sendable`
    /// and a cached `static let` is a strict-concurrency error waiting to happen.
    static func moment(_ text: String, in zone: TimeZone) -> ParsedMoment? {
        let normalized = normalizedDateText(text)
        guard !normalized.isEmpty else { return nil }
        if hasExplicitOffset(normalized) {
            for format in offsetFormats {
                if let date = formatter(format, zone: TimeZone(secondsFromGMT: 0) ?? zone)
                    .date(from: normalized)
                {
                    return ParsedMoment(date: date, hasExplicitOffset: true, isDateOnly: false)
                }
            }
        }
        for format in localFormats {
            if let date = formatter(format, zone: zone).date(from: normalized) {
                return ParsedMoment(date: date, hasExplicitOffset: false, isDateOnly: false)
            }
        }
        if let date = formatter("yyyy-MM-dd", zone: zone).date(from: normalized) {
            return ParsedMoment(date: date, hasExplicitOffset: false, isDateOnly: true)
        }
        return nil
    }

    /// The `Date:`/`Sent:` header value, over the forms providers actually
    /// render: IMAP writes ISO 8601, mail servers write RFC 2822, and Outlook
    /// digests write a long localized form.
    static func headerDate(_ value: String) -> Date? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != "—" else { return nil }
        // "(PDT)" and friends: an RFC 2822 comment after the numeric offset.
        if text.hasSuffix(")"), let open = text.lastIndex(of: "(") {
            text = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date }
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFractional.date(from: text) { return date }
        for format in headerFormats {
            if let date = formatter(format, zone: .current).date(from: text) { return date }
        }
        return nil
    }

    private static let offsetFormats = [
        "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ",
        "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
        "yyyy-MM-dd'T'HH:mmZZZZZ",
        "yyyy-MM-dd'T'HH:mm:ssZ",
        "yyyy-MM-dd'T'HH:mmZ",
    ]

    /// Most specific first: `DateFormatter` matches a *prefix*, so a looser
    /// format placed earlier would swallow the more precise reading.
    private static let localFormats = [
        "yyyy-MM-dd'T'HH:mm:ss.SSS",
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm",
        "yyyy-MM-dd'T'HH",
    ]

    private static let headerFormats = [
        "EEE, d MMM yyyy HH:mm:ss Z",
        "EEE, d MMM yyyy HH:mm Z",
        "d MMM yyyy HH:mm:ss Z",
        "d MMM yyyy HH:mm Z",
        "yyyy-MM-dd HH:mm:ss Z",
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd HH:mm:ss",
        "EEEE, MMMM d, yyyy h:mm a",
        "MMMM d, yyyy h:mm a",
        "M/d/yyyy h:mm a",
        "M/d/yyyy HH:mm",
        "yyyy-MM-dd",
    ]

    private static func formatter(_ format: String, zone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter
    }

    private static func normalizedDateText(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("T") else { return trimmed }
        // "2026-08-04 13:00" — the same value with the separator a human typed.
        let characters = Array(trimmed)
        guard characters.count > 10, characters[10] == " " else { return trimmed }
        trimmed = String(characters[..<10]) + "T"
            + String(characters[11...]).trimmingCharacters(in: .whitespaces)
        return trimmed
    }

    private static func hasExplicitOffset(_ text: String) -> Bool {
        if text.hasSuffix("Z") || text.hasSuffix("z") { return true }
        let characters = Array(text)
        let count = characters.count
        guard count >= 6 else { return false }
        // ±HH:MM
        if characters[count - 6] == "+" || characters[count - 6] == "-",
           characters[count - 3] == ":",
           characters[count - 5].isNumber, characters[count - 4].isNumber,
           characters[count - 2].isNumber, characters[count - 1].isNumber
        {
            return true
        }
        // ±HHMM, only where a time actually precedes it.
        if characters[count - 5] == "+" || characters[count - 5] == "-",
           characters[count - 4].isNumber, characters[count - 3].isNumber,
           characters[count - 2].isNumber, characters[count - 1].isNumber,
           text.contains("T") || text.contains(":")
        {
            return true
        }
        return false
    }

    // MARK: - Helpers

    static func dayStart(of date: Date, in zone: TimeZone, addingDays days: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let midnight = calendar.startOfDay(for: date)
        guard days != 0 else { return midnight }
        return calendar.date(byAdding: .day, value: days, to: midnight) ?? midnight
    }

    private static func isSane(_ date: Date, messageDate: Date) -> Bool {
        let earliest = messageDate.addingTimeInterval(-Double(sanityDaysBefore) * 86_400)
        let latest = messageDate.addingTimeInterval(Double(sanityDaysAfter) * 86_400)
        return date >= earliest && date <= latest
    }
}
