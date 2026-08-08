import AppKit
import Foundation
import WPSKit

// `ShellClassName` and `shellProviderID` live in `ShellIdentity.swift`.
// `WPCalendarViewPayload`, `CalendarSelectionKey` and `CalendarViewPalette` live
// in `WPCalendarViewModel.swift` with the rest of the dependency-free calendar
// model, so the test bundle can compile them.

/// A **Calendar View** (`49-calendar-view.md`): a curated one-day agenda across
/// every configured calendar account of every calendar provider. Its Properties
/// notebook picks which calendars it shows and in what colour; opening it renders
/// **today** as the classic hour grid.
///
/// It is a `WPAbstract` for the same reason `WPSavedSearch` is: the selection is
/// the shell's own durable state, it lives in the INI-analog store, and the
/// object is torn off a template to wherever the owner wants it (`49 §4`).
/// Events are never persisted — the session cache is in-memory only — so nothing
/// about this object grows with how busy the calendar is.
///
/// **It has no children** (owner decision 1). It is a container purely so it gets
/// a container window and the pane machinery; the pane self-sources its events,
/// exactly as the plan-41 Timeline does (`41 §4`).
final class WPCalendarView: WPAbstractFolder, @unchecked Sendable {
    let payload: WPCalendarViewPayload

    init(recordID: String, title: String, handle: WPHandle?, style: WPObjectStyle,
         presentation: FolderEA?, payload: WPCalendarViewPayload,
         createdAt: Date? = nil, updatedAt: Date? = nil) {
        var capabilities: ObjectCapabilities = [
            .open, .container, .refresh, .rename, .delete, .shadowable, .properties,
        ]
        if style.contains(.template) {
            capabilities.insert(.template)
            capabilities.subtract([.rename, .delete])
        }
        self.payload = payload
        super.init(
            recordID: recordID, uri: WPIdentity.abstract(recordID: recordID).uri,
            className: ShellClassName.calendarView, providerID: shellProviderID, title: title,
            capabilities: capabilities, handle: handle, abstractStyle: style,
            containerPresentation: presentation,
            createdAt: createdAt, updatedAt: updatedAt)
    }

    /// The agenda **is** the object (owner decision 2), so it is the class
    /// default. Icon and Details view stay listed in Open As and render an
    /// honestly empty window — suppressing them would be shell surgery for no
    /// benefit (`49 §12`).
    override var defaultViewMode: ContainerViewMode {
        .pane(CalendarPaneRouting.paneID)
    }

    override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await WPSStockIcon.calendarFolder(size: size, isOpen: isOpen)
    }

    override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }
}
