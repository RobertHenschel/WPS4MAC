import AppKit
import Foundation

/// A provider-declared container view: the shell's details list on top, the
/// provider's reading pane below a resizable divider. Declared through
/// `ObjectProvider.containerPanes(for:)`; the shell lists it in "Open As"
/// (after Icon View and Details View), on the folder "View" submenu, and on
/// the View notebook page, and persists it as `view.default` = `"pane:<id>"`.
public enum ContainerPanePresentation: Sendable {
    /// The shell's details list above the provider view, separated by a divider.
    case split
    /// The provider view occupies the complete container content area.
    case fullWindow
}

public struct ContainerPaneDescriptor: Sendable {
    /// Stable identifier, namespaced by the provider, e.g. "imap.mail".
    public let id: String
    /// The menu item title, e.g. "Mail View".
    public let title: String
    /// Whether the provider view shares the window with Details or owns the
    /// complete content area. Defaults to the original split-pane behavior.
    public let presentation: ContainerPanePresentation

    public init(
        id: String, title: String,
        presentation: ContainerPanePresentation = .split
    ) {
        self.id = id
        self.title = title
        self.presentation = presentation
    }
}

/// The provider-built reading pane installed below the details list. Created
/// lazily on first entry to the pane view and kept alive for the window's
/// lifetime. Like notebook pages, this is provider UI running on the main
/// actor inside the shell process.
@MainActor
public protocol ContainerPaneController: AnyObject {
    var view: NSView { get }

    /// The details list selection changed; `nil` means no object or several
    /// objects are selected. Called again with a fresh snapshot after every
    /// container reload, so implementations must tolerate repeated calls for
    /// the same logical object.
    func show(_ object: WPObject?)

    /// Supplies the complete current contents of the container. Full-window
    /// views use this to render their own grid/list; split panes may ignore it.
    func setObjects(_ objects: [WPObject])

    /// Selection bridge used when switching between shell and provider views.
    var selectedObjects: [WPObject] { get }
    func selectURIs(_ uris: Set<ObjectURI>)

    /// Whether this pane already reports the container's own activity in a
    /// status line of its own. While such a pane is the active view the shell
    /// keeps its container-activity bar collapsed, so the same "Downloading…"
    /// line is not stacked twice at the window bottom — the shell bar covers
    /// the modes where no pane is showing (`20 §13`).
    var showsOwnActivityStatus: Bool { get }

    /// Optional standard View-menu zoom support. The shell persists the
    /// integer level per container and provider-view id.
    var supportsZoom: Bool { get }
    var zoomLevel: Int { get }
    func setZoomLevel(_ level: Int)
    func zoomIn()
    func zoomOut()
    func actualSize()
}

extension ContainerPaneController {
    public func setObjects(_ objects: [WPObject]) {}
    public var selectedObjects: [WPObject] { [] }
    public func selectURIs(_ uris: Set<ObjectURI>) {}
    public var showsOwnActivityStatus: Bool { false }
    public var supportsZoom: Bool { false }
    public var zoomLevel: Int { 0 }
    public func setZoomLevel(_ level: Int) {}
    public func zoomIn() {}
    public func zoomOut() {}
    public func actualSize() {}
}

/// One pane view a provider declares for a container: descriptor plus the
/// factory the shell calls (once per window, lazily) to build the controller.
public struct ProviderContainerPane: Sendable {
    public let descriptor: ContainerPaneDescriptor
    public let makeController: @MainActor @Sendable () -> any ContainerPaneController

    public init(
        descriptor: ContainerPaneDescriptor,
        makeController: @escaping @MainActor @Sendable () -> any ContainerPaneController
    ) {
        self.descriptor = descriptor
        self.makeController = makeController
    }
}

