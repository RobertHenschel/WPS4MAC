import AppKit
import Foundation
import WPSKit

// `ShellClassName` and `shellProviderID` live in `ShellIdentity.swift`.
// `WPTagPayload` lives in `WPTagGrouping.swift` with the rest of the
// dependency-free tag/grouping model, so the test bundle can compile it.

final class WPTag: WPAbstractFolder, @unchecked Sendable {
    let payload: WPTagPayload

    init(recordID: String, title: String, handle: WPHandle?, style: WPObjectStyle,
         presentation: FolderEA?, payload: WPTagPayload,
         createdAt: Date? = nil, updatedAt: Date? = nil) {
        var capabilities: ObjectCapabilities = [.open, .container, .refresh, .rename, .delete, .shadowable, .properties]
        if style.contains(.template) {
            capabilities.insert(.template)
            capabilities.subtract([.rename, .delete])
        }
        self.payload = payload
        super.init(
            recordID: recordID, uri: WPIdentity.abstract(recordID: recordID).uri,
            className: ShellClassName.tag, providerID: shellProviderID, title: title,
            capabilities: capabilities, handle: handle, abstractStyle: style,
            containerPresentation: presentation,
            createdAt: createdAt, updatedAt: updatedAt)
    }

    override func icon(size: CGFloat) async -> NSImage? {
        await WPSStockIcon.tag(size: size, color: payload.color)
    }
}
