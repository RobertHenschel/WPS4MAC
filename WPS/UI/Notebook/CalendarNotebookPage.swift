import AppKit
import WPSKit

/// The Calendar View's one notebook page — **Calendars** (`49 §7`): every
/// calendar of every configured account, grouped provider → account, each with a
/// checkbox and a colour well.
///
/// A **standard** shell page rather than a `ShellObjectProvider` page, for the
/// ADR-0091 reason the Tags, Rules and Search pages are: live account and calendar
/// discovery needs the provider registry, and only a `WorkspaceController`-fed page
/// has it (`37 §5`'s precedent).

/// The page's own model, so the read-modify-write on the record payload happens in
/// one place and the view code never encodes anything.
@MainActor
final class CalendarNotebookModel {
    let recordID: String
    let viewURI: ObjectURI
    private(set) var payload: WPCalendarViewPayload
    private unowned let workspace: WorkspaceController

    /// One account and whatever its listing produced. A **failed** account keeps a
    /// row of its own carrying the provider's actionable message, and its already
    /// selected calendars stay listed from the payload's remembered names — a
    /// network failure must never silently deselect a calendar (`49 §7.1`).
    struct AccountListing {
        let account: CalendarAccount
        var calendars: [ProviderCalendarListing] = []
        var failure: String?
    }

    private(set) var listings: [AccountListing] = []
    private(set) var isLoading = false
    var onChange: (@MainActor () -> Void)?

    init(
        recordID: String, viewURI: ObjectURI, payload: WPCalendarViewPayload,
        workspace: WorkspaceController
    ) {
        self.recordID = recordID
        self.viewURI = viewURI
        self.payload = payload
        self.workspace = workspace
    }

    /// Discovery plus one listing fetch per account.
    ///
    /// Called on **explicit events only** — page load, an account signing in, and
    /// the Reload button. Never from the page's ordinary `reload()`, which fires on
    /// every field commit: a keystroke-triggered network call is a bug in waiting.
    /// This is `43 §16.9` verbatim, and it was learned the hard way there.
    func loadListings() {
        guard !isLoading else { return }
        isLoading = true
        onChange?()
        Task { [weak self] in
            guard let self else { return }
            let accounts = await workspace.calendarAccounts()
            var loaded: [AccountListing] = []
            for account in accounts {
                var listing = AccountListing(account: account)
                do {
                    listing.calendars = try await account.listCalendars()
                } catch {
                    // The hook's contract is that the message names the fix, so it
                    // is shown as-is.
                    listing.failure = error.localizedDescription
                }
                loaded.append(listing)
            }
            self.listings = loaded
            self.isLoading = false
            self.onChange?()
        }
    }

    /// Rows for one account: every listed calendar, plus any *selected* calendar
    /// the listing did not return — a signed-out account, or a calendar deleted
    /// server-side. Both stay visible and checked so the owner can see and uncheck
    /// them, instead of a selection quietly vanishing.
    struct Row {
        let calendarID: String
        let name: String
        let isSelected: Bool
        let colorHex: String
        /// The listing did not mention it; it survives from the payload alone.
        let isUnlisted: Bool
    }

    func rows(for listing: AccountListing) -> [Row] {
        let accountRecordID = listing.account.recordID
        let selected = payload.calendars(ofAccount: accountRecordID)
        // Assigned across *every* account, not just this one: two calendars on
        // different accounts sharing a colour is exactly the collision the palette
        // exists to avoid. Recomputed per call rather than cached — a handful of
        // accounts with tens of calendars between them, and stale colour state
        // would be worse than the arithmetic.
        let colors = CalendarViewPalette.assignedColors(for: displayKeys, payload: payload)
        func color(_ key: CalendarSelectionKey) -> String {
            colors[key] ?? CalendarViewPalette.fallbackColorHex(for: key)
        }

        var rows: [Row] = listing.calendars.map { calendar in
            let key = CalendarSelectionKey(
                accountRecordID: accountRecordID, calendarID: calendar.id)
            return Row(
                calendarID: calendar.id, name: calendar.name,
                isSelected: selected.contains { $0.key == key },
                colorHex: color(key), isUnlisted: false)
        }
        let listed = Set(listing.calendars.map(\.id))
        for selection in selected where !listed.contains(selection.calendarID) {
            rows.append(Row(
                calendarID: selection.calendarID,
                name: selection.name.isEmpty ? selection.calendarID : selection.name,
                isSelected: true,
                colorHex: color(selection.key),
                isUnlisted: true))
        }
        return rows
    }

    /// Every calendar the picker shows, in the order it shows them — the input to
    /// the colour assignment, so a row's colour does not depend on which account's
    /// rows are being built.
    private var displayKeys: [CalendarSelectionKey] {
        var keys: [CalendarSelectionKey] = []
        var seen: Set<CalendarSelectionKey> = []
        for listing in listings {
            let accountRecordID = listing.account.recordID
            for calendar in listing.calendars {
                let key = CalendarSelectionKey(
                    accountRecordID: accountRecordID, calendarID: calendar.id)
                if seen.insert(key).inserted { keys.append(key) }
            }
            for selection in payload.calendars(ofAccount: accountRecordID)
            where seen.insert(selection.key).inserted {
                keys.append(selection.key)
            }
        }
        return keys
    }

    // MARK: Writes

    /// `colorHex` is the colour the row was *already showing*, so checking a
    /// calendar stores what the owner could see rather than re-rolling the
    /// palette — and unchecking leaves that colour remembered, so the pair is a
    /// visual no-op in both directions.
    func setSelected(
        _ selected: Bool, providerID: String, accountRecordID: String, calendarID: String,
        name: String, colorHex: String
    ) {
        if selected {
            payload.select(
                providerID: providerID, accountRecordID: accountRecordID,
                calendarID: calendarID, name: name, colorHex: colorHex)
        } else {
            payload.deselect(CalendarSelectionKey(
                accountRecordID: accountRecordID, calendarID: calendarID))
        }
        persist()
    }

    /// A colour well on an **unchecked** calendar checks it: picking a colour for
    /// something you are not showing is not a thing anyone means to do.
    func setColor(
        _ color: WPSColor, providerID: String, accountRecordID: String, calendarID: String,
        name: String
    ) {
        payload.select(
            providerID: providerID, accountRecordID: accountRecordID,
            calendarID: calendarID, name: name,
            colorHex: CalendarViewPalette.hex(color))
        persist()
    }

    func apply(_ replacement: WPCalendarViewPayload) {
        payload = replacement
        persist()
    }

    /// Read-modify-write on the record, then `containerContentsChanged` — so an
    /// already-open Calendar View window repaints immediately, with no manual
    /// refresh. The `25 §8.1` pattern.
    private func persist() {
        let payload = payload
        onChange?()
        Task { [weak self] in
            guard let self else { return }
            await workspace.updateCalendarViewPayload(recordID: recordID, to: payload)
            workspace.calendarSelectionChanged(viewURI)
        }
    }
}

@MainActor
final class CalendarNotebookPage: NSObject, NotebookPageController {
    let view: NSView

    private let model: CalendarNotebookModel
    private let stack = NSStackView()
    private var undoSnapshot: WPCalendarViewPayload

    /// Which calendar each control addresses. Keyed by object identity, the
    /// `SearchSourcesNotebookPage` pattern — a rebuilt page discards the old map
    /// with the old controls.
    private struct Target {
        let providerID: String
        let accountRecordID: String
        let calendarID: String
        let name: String
        /// What the row is showing right now — what checking it must store.
        let colorHex: String
    }

    private var targetByControl: [ObjectIdentifier: Target] = [:]

    init(model: CalendarNotebookModel) {
        self.model = model
        self.undoSnapshot = model.payload

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: container.trailingAnchor, constant: -4),
        ])
        view = container

        super.init()
        model.onChange = { [weak self] in self?.rebuild() }
        rebuild()
        // Page load is one of the three explicit fetch events (`49 §7.1`).
        model.loadListings()
    }

    func pageDidLoad() { undoSnapshot = model.payload }

    func undoToSnapshot() { model.apply(undoSnapshot) }

    /// A Calendar View's default is the curated-empty selection it was torn off
    /// with (`49 §4.1`), not "every calendar".
    func restoreDefaults() { model.apply(WPCalendarViewPayload()) }

    // MARK: Building

    private func rebuild() {
        for subview in stack.arrangedSubviews {
            stack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        targetByControl = [:]

        stack.addArrangedSubview(label("Calendars", bold: true))
        let help = label(
            "Choose the calendars this view shows, and a colour for each.\n"
                + "A calendar added later arrives unchecked.", size: 11)
        help.textColor = .secondaryLabelColor
        stack.addArrangedSubview(help)

        if model.isLoading, model.listings.isEmpty {
            stack.addArrangedSubview(label("Loading calendars…", size: 11))
        } else if model.listings.isEmpty {
            let hint = label("No calendar accounts configured.", size: 11)
            hint.textColor = .systemOrange
            stack.addArrangedSubview(hint)
        }

        // Grouped provider → account → calendars, mirroring `37 §5.1`'s Sources
        // page. The discovery walk already sorted by provider then account.
        var lastProvider: String?
        for listing in model.listings {
            let providerName = listing.account.providerDisplayName
            if providerName != lastProvider {
                stack.addArrangedSubview(label(providerName, bold: true, size: 12))
                lastProvider = providerName
            }
            stack.addArrangedSubview(indented(
                label(listing.account.displayName, size: 11), by: 14))

            if let failure = listing.failure {
                let row = label(failure, size: 11)
                row.textColor = .systemOrange
                stack.addArrangedSubview(indented(row, by: 28))
            }
            for row in model.rows(for: listing) {
                stack.addArrangedSubview(indented(
                    calendarRow(row, listing: listing), by: 28))
            }
        }

        let reload = NSButton(
            title: "Reload", target: self, action: #selector(reloadClicked))
        reload.bezelStyle = .rounded
        reload.controlSize = .small
        reload.isEnabled = !model.isLoading
        stack.addArrangedSubview(reload)
    }

    private func calendarRow(
        _ row: CalendarNotebookModel.Row, listing: CalendarNotebookModel.AccountListing
    ) -> NSView {
        let target = Target(
            providerID: listing.account.providerID,
            accountRecordID: listing.account.recordID,
            calendarID: row.calendarID, name: row.name, colorHex: row.colorHex)

        let checkbox = NSButton(
            checkboxWithTitle: row.name, target: self, action: #selector(calendarToggled(_:)))
        checkbox.state = row.isSelected ? .on : .off
        checkbox.font = .systemFont(ofSize: 11)
        targetByControl[ObjectIdentifier(checkbox)] = target

        let well = NSColorWell()
        well.color = (CalendarViewPalette.parse(row.colorHex) ?? WPSTagPalette.base).nsColor
        well.target = self
        well.action = #selector(colorChanged(_:))
        well.translatesAutoresizingMaskIntoConstraints = false
        well.widthAnchor.constraint(equalToConstant: 38).isActive = true
        well.heightAnchor.constraint(equalToConstant: 18).isActive = true
        targetByControl[ObjectIdentifier(well)] = target

        let stack = NSStackView(views: [checkbox, well])
        stack.orientation = .horizontal
        stack.spacing = 8
        if row.isUnlisted {
            // Its account could not be reached, or the calendar is gone
            // server-side. It stays checked and visible so the owner can decide,
            // rather than disappearing from under a working selection.
            let note = label("not listed", size: 10)
            note.textColor = .tertiaryLabelColor
            stack.addArrangedSubview(note)
        }
        return stack
    }

    // MARK: Actions

    @objc private func calendarToggled(_ sender: NSButton) {
        guard let target = targetByControl[ObjectIdentifier(sender)] else { return }
        model.setSelected(
            sender.state == .on, providerID: target.providerID,
            accountRecordID: target.accountRecordID, calendarID: target.calendarID,
            name: target.name, colorHex: target.colorHex)
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        guard let target = targetByControl[ObjectIdentifier(sender)],
              let color = WPSColor(nsColor: sender.color)
        else { return }
        model.setColor(
            color, providerID: target.providerID, accountRecordID: target.accountRecordID,
            calendarID: target.calendarID, name: target.name)
    }

    @objc private func reloadClicked() { model.loadListings() }

    // MARK: Layout helpers

    private func label(_ text: String, bold: Bool = false, size: CGFloat = 12) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = bold
            ? NSFont.systemFont(ofSize: size, weight: .bold)
            : NSFont.systemFont(ofSize: size)
        return field
    }

    private func indented(_ view: NSView, by inset: CGFloat) -> NSView {
        let container = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        return container
    }
}
