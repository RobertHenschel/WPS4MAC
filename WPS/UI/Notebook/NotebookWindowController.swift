import AppKit
import OSLog
import WPSKit

/// Owns one properties-notebook window for one object. Pages come in as
/// descriptors plus factories (standard pages from the shell, then provider
/// pages); controllers are created lazily the first time a tab is visited.
@MainActor
final class NotebookWindowController: NSWindowController, NSWindowDelegate {
    private(set) var objectURI: ObjectURI
    /// The object this notebook describes, kept so its saved geometry can be
    /// written back through the same storage-class-aware presentation service
    /// container windows use. Replaced on rename, which is also what re-points
    /// the write at the renamed file/record.
    private var object: WPObject
    private unowned let workspace: WorkspaceController
    private let pages: [ProviderNotebookPage]
    private struct PageKey: Hashable { let major: Int; let minor: Int }
    private var controllers: [PageKey: any NotebookPageController] = [:]
    private var selectedMinorByMajor: [Int: Int] = [:]
    private var selectedMajor = 0
    private let notebookView = WPSNotebookView()
    private let logger = Logger(subsystem: "org.wps.app", category: "notebook")

    private static var cascadeStep = 0

    /// `savedFrame` is this object's persisted notebook frame, read by the
    /// caller after the presentation cache has been hydrated (a transient
    /// object's is only readable asynchronously).
    init(
        object: WPObject, pages: [ProviderNotebookPage], savedFrame: CGRect?,
        workspace: WorkspaceController
    ) {
        self.objectURI = object.uri
        self.object = object
        self.workspace = workspace
        self.pages = pages

        let frame = NotebookWindowGeometry.frame(
            saved: savedFrame, cascadeStep: Self.cascadeStep)
        // Only a defaulted window consumes a cascade slot; a restored one must
        // reopen exactly where it was left.
        if savedFrame == nil { Self.cascadeStep += 1 }
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "\(object.title) - Properties"
        // `contentRect` excludes the title bar, so the frame is applied again —
        // the container-window pattern. Both happen before the delegate is
        // installed below, so neither is mistaken for a user move and persisted.
        window.setFrame(frame, display: false)
        window.minSize = NotebookWindowGeometry.minimumSize
        // Provider pages are plain view trees of NSTextFields with no manually
        // wired nextKeyView chain, so Tab could not move between entry fields.
        // Let the window rebuild the key view loop from page geometry whenever a
        // page is installed/rebuilt, restoring Tab / Shift-Tab across fields on
        // every provider's notebook.
        window.autorecalculatesKeyViewLoop = true

        super.init(window: window)
        window.delegate = self

        notebookView.delegate = self
        notebookView.setTabs(pages.map(\.descriptor))
        window.contentView = notebookView

        showPage(major: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    /// The object was renamed (possibly from the Icon page itself); keep the
    /// window title and registry key in sync.
    func objectRenamed(to renamed: WPObject) {
        objectURI = renamed.uri
        object = renamed
        window?.title = "\(renamed.title) - Properties"
    }

    func windowDidMove(_ notification: Notification) { persistWindowFrame() }
    func windowDidResize(_ notification: Notification) { persistWindowFrame() }

    /// The notebook's own frame lives beside the folder window's in the
    /// object's presentation record, so it travels with the object exactly the
    /// same way (xattr / INI payload / FolderPos analog, `09 §12`).
    private func persistWindowFrame() {
        guard let frame = window?.frame else { return }
        let object = object
        Task {
            do {
                _ = try await workspace.presentation.update(object) {
                    $0.notebookFrame = EARect(frame)
                }
            } catch {
                logger.error(
                    "Could not persist the notebook window frame: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func showPage(major: Int, minor requestedMinor: Int? = nil) {
        guard pages.indices.contains(major) else { return }
        selectedMajor = major
        let category = pages[major]
        let minor = min(
            max(0, requestedMinor ?? selectedMinorByMajor[major, default: 0]),
            category.minorPages.count - 1)
        selectedMinorByMajor[major] = minor
        let key = PageKey(major: major, minor: minor)
        let controller: any NotebookPageController
        if let existing = controllers[key] {
            controller = existing
        } else {
            controller = category.minorPages[minor].makeController()
            controllers[key] = controller
            notebookView.showPage(view: controller.view, title: category.descriptor.title)
            notebookView.setPagePosition(current: minor + 1, count: category.minorPages.count)
            controller.pageDidLoad()
            return
        }
        notebookView.showPage(view: controller.view, title: category.descriptor.title)
        notebookView.setPagePosition(current: minor + 1, count: category.minorPages.count)
    }

    func windowWillClose(_ notification: Notification) {
        workspace.notebookClosed(objectURI)
    }
}

extension NotebookWindowController: WPSNotebookViewDelegate {
    func notebookView(_ view: WPSNotebookView, didSelectTabAt index: Int) {
        showPage(major: index)
    }

    func notebookViewPageForward(_ view: WPSNotebookView) {
        showPage(major: selectedMajor, minor: selectedMinorByMajor[selectedMajor, default: 0] + 1)
    }

    func notebookViewPageBackward(_ view: WPSNotebookView) {
        showPage(major: selectedMajor, minor: selectedMinorByMajor[selectedMajor, default: 0] - 1)
    }

    func notebookViewUndo(_ view: WPSNotebookView) {
        controllers[PageKey(
            major: selectedMajor,
            minor: selectedMinorByMajor[selectedMajor, default: 0])]?.undoToSnapshot()
    }

    func notebookViewDefault(_ view: WPSNotebookView) {
        controllers[PageKey(
            major: selectedMajor,
            minor: selectedMinorByMajor[selectedMajor, default: 0])]?.restoreDefaults()
    }
}
