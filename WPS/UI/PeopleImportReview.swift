import AppKit
import WPSKit

/// The shell's half of directory import: the review a **folder drop** shows
/// (`40 §8.4`).
///
/// This deliberately mirrors the provider-side flow in `IMAPPeopleImport`
/// rather than sharing code with it. The two live on opposite sides of the
/// plugin boundary — a provider bundle cannot call shell UI, and putting an
/// `NSAlert` in `WPSKit` to share ~60 lines would put presentation in the
/// contract layer. V1 accepted the same split for the same reason; the rules
/// they must agree on (exact email reuses, everything else asks) live in the
/// matcher, which *is* shared.
enum PeopleImportReview {
    enum Decision {
        case create
        case merge(ObjectURI)
        case cancel
    }

    /// Matches, asks if needed, and adds. Returns the resulting entry plus
    /// whether it is **newly created** — the caller positions and selects only
    /// a new object, never an existing person it merely merged into.
    @MainActor
    static func run(
        candidate: DirectoryCandidate,
        service: PeopleDirectoryService,
        in window: NSWindow?
    ) async -> (entry: DirectoryEntry, isNew: Bool)? {
        let matches = await service.matches(for: candidate, limit: 5)

        if let definite = matches.first(where: { $0.strength == .definite }),
           definite.reasons.contains(.exactEmail)
        {
            // Exact email always resolves to its owner. This is what makes
            // dragging an already-known pill into People a guaranteed no-op.
            return (definite.entry, false)
        }

        let decision: Decision
        if matches.isEmpty {
            decision = confirmCreate(candidate: candidate, in: window) ? .create : .cancel
        } else {
            decision = review(candidate: candidate, matches: matches, in: window)
        }

        let resolution: DirectoryAddResolution
        switch decision {
        case .cancel: return nil
        case .create: resolution = .createNew
        case .merge(let uri): resolution = .mergeInto(uri)
        }

        let knownBefore = Set(service.allEntries.map(\.uri))
        do {
            let entry = try await service.add(candidate, resolution: resolution)
            return (entry, !knownBefore.contains(entry.uri))
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not add to People"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return nil
        }
    }

    @MainActor
    private static func confirmCreate(
        candidate: DirectoryCandidate, in window: NSWindow?
    ) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Add \(describe(candidate)) to People?"
        alert.informativeText = "A new person will be created in your People folder."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @MainActor
    private static func review(
        candidate: DirectoryCandidate,
        matches: [DirectoryDuplicateMatch],
        in window: NSWindow?
    ) -> Decision {
        let alert = NSAlert()
        alert.messageText = "\(describe(candidate)) may already be in People"
        alert.informativeText = matches
            .map { "• \($0.entry.displayName) — \(reviewText(for: $0))" }
            .joined(separator: "\n")
        alert.alertStyle = .informational

        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 25))
        for match in matches { picker.addItem(withTitle: match.entry.displayName) }
        if matches.count > 1 { alert.accessoryView = picker }

        alert.addButton(withTitle: "Add to Selected Person")
        alert.addButton(withTitle: "Create Separate Person")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let index = matches.count > 1 ? max(0, picker.indexOfSelectedItem) : 0
            return .merge(matches[index].entry.uri)
        case .alertSecondButtonReturn:
            return .create
        default:
            return .cancel
        }
    }

    private static func reviewText(for match: DirectoryDuplicateMatch) -> String {
        var parts: [String] = []
        for reason in match.reasons {
            switch reason {
            case .exactEmail: parts.append("same email address")
            case .exactPhone: parts.append("same phone number")
            case .exactName: parts.append("same name")
            case .similarName: parts.append("similar name")
            case .organizationAndName: parts.append("same organization and matching name")
            }
        }
        let joined = parts.joined(separator: ", ")
        switch match.strength {
        case .definite: return "definite match: \(joined)"
        case .likely: return "likely match: \(joined)"
        case .possible: return "possible match: \(joined)"
        }
    }

    private static func describe(_ candidate: DirectoryCandidate) -> String {
        if let name = candidate.displayName, !name.isEmpty { return name }
        return candidate.emailAddresses.first ?? "this address"
    }
}
