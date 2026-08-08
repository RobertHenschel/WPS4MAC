import Foundation

/// The shell's own provider identity and class-name vocabulary.
///
/// Kept in its own dependency-free file so the shell object classes and
/// services that need it — `WPTag`, `WPTagService` — can be compiled into the
/// test bundle without dragging in `ShellObjectProvider` and the whole local
/// LLM stack behind it.

let shellProviderID = "org.wps.shell"

enum ShellClassName {
    static let llmSettings = "org.wps.shell.llm-settings"
    static let tag = "WPTag"
    static let tagGroup = "WPTagGroup"
    static let savedSearch = "WPSavedSearch"
    static let searchGroup = "WPSearchGroup"
    /// A Swift-style name, following `WPSavedSearch` rather than `llmSettings`'
    /// reverse-DNS one (`49 §13`).
    static let calendarView = "WPCalendarView"
    /// An Analysis (`54-analysis-objects.md`), following the same convention.
    static let analysis = "WPAnalysis"
}
