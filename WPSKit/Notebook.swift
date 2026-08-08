import AppKit
import Foundation

/// A color the kit can carry across concurrency domains (NSColor is not
/// Sendable). Values are sRGB components in 0...1.
public struct WPSColor: Sendable, Hashable, Codable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init?(nsColor color: NSColor) {
        guard let converted = color.usingColorSpace(.sRGB) else { return nil }
        self.init(
            red: Double(converted.redComponent),
            green: Double(converted.greenComponent),
            blue: Double(converted.blueComponent))
    }

    public var nsColor: NSColor {
        NSColor(
            srgbRed: Self.clamped(red),
            green: Self.clamped(green),
            blue: Self.clamped(blue),
            alpha: 1)
    }

    private static func clamped(_ value: Double) -> CGFloat {
        CGFloat(min(max(value, 0), 1))
    }
}

/// Identity and tab appearance of one notebook page.
///
/// Tab colors are positional (the shell cycles the Warp 4 palette across tab
/// positions); `tabColor` is an override for pages that need a fixed color.
public struct NotebookPageDescriptor: Sendable {
    public let id: String
    public let title: String
    public let tabColor: WPSColor?

    public init(id: String, title: String, tabColor: WPSColor? = nil) {
        self.id = id
        self.title = title
        self.tabColor = tabColor
    }
}

/// Owns one notebook page: its view and its Undo/Default behavior.
///
/// Pages apply changes instantly as controls change (the WPS model); there is
/// no OK/Apply lifecycle. `pageDidLoad` is called once, after the view is
/// installed, and captures the snapshot that `undoToSnapshot` restores.
@MainActor
public protocol NotebookPageController: AnyObject {
    var view: NSView { get }
    func pageDidLoad()
    func undoToSnapshot()
    func restoreDefaults()
}

/// One lazily-created page within a major notebook category.
public struct ProviderNotebookMinorPage: Sendable {
    public let id: String
    public let accessibleTitle: String?
    public let makeController: @MainActor @Sendable () -> any NotebookPageController

    public init(
        id: String,
        accessibleTitle: String? = nil,
        makeController: @escaping @MainActor @Sendable () -> any NotebookPageController
    ) {
        self.id = id
        self.accessibleTitle = accessibleTitle
        self.makeController = makeController
    }
}

/// A provider-contributed major notebook category. Existing callers that pass
/// a descriptor and one factory continue to create a one-page category.
public struct ProviderNotebookPage: Sendable {
    public let descriptor: NotebookPageDescriptor
    public let minorPages: [ProviderNotebookMinorPage]

    public init(
        descriptor: NotebookPageDescriptor,
        makeController: @escaping @MainActor @Sendable () -> any NotebookPageController
    ) {
        self.descriptor = descriptor
        self.minorPages = [ProviderNotebookMinorPage(
            id: descriptor.id,
            accessibleTitle: descriptor.title,
            makeController: makeController)]
    }

    public init(
        descriptor: NotebookPageDescriptor,
        minorPages: [ProviderNotebookMinorPage]
    ) {
        precondition(!minorPages.isEmpty, "A notebook category needs at least one minor page")
        self.descriptor = descriptor
        self.minorPages = minorPages
    }
}
