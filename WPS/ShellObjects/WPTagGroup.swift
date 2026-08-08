import AppKit
import Foundation
import WPSKit

/// A virtual by-type subfolder inside a tag (`30-tag-grouping.md`).
///
/// Nothing about a group is persisted: it is re-derived from the tag's live
/// membership on every listing, exactly like V1's `TagEmailFolderObject`. It is
/// a `WPTransientFolder` so ADR-0066's `transient_presentation` gives its
/// window durable geometry/view mode for free, while its **children's** icon
/// positions are proxied back to the owning tag's durable map
/// (`WPChildPositionProxy`) — the members are the tag's abstract children, and
/// their placement must survive both this window and a grouped→flat toggle.
///
/// It is also the one `WPHomogeneousMemberContainer` in the system
/// (`34 §3`): every member of a group other than Unresolved shadows the same
/// class, which is what lets that class's own provider offer container panes
/// for this shell-owned window.
final class WPTagGroup: WPTransientFolder, WPParentLocating, WPChildPositionProxy,
    WPHomogeneousMemberContainer, @unchecked Sendable
{
    /// Record ID of the owning tag; the durable half of the group's identity.
    let tagRecordID: String
    /// The member class this group collects, or nil for the Unresolved group.
    let memberClassName: String?
    /// The pluralized class name without the count, so an open window can
    /// re-title itself as membership changes under it.
    let groupDisplayName: String
    let count: Int
    /// The owning tag, when the group was built from a live one. Absent only in
    /// degenerate paths; `parentURI` stays correct either way because an
    /// abstract record ID maps to its URI without a lookup.
    private let tag: WPTag?

    init(tagRecordID: String, memberClassName: String?, displayName: String, count: Int,
         tag: WPTag?) {
        self.tagRecordID = tagRecordID
        self.memberClassName = memberClassName
        self.groupDisplayName = displayName
        self.count = count
        self.tag = tag
        super.init(
            uri: WPTagGroupURI.uri(tagRecordID: tagRecordID, memberClassName: memberClassName),
            className: ShellClassName.tagGroup,
            providerID: shellProviderID,
            title: "\(displayName) (\(count))",
            capabilities: [.open, .container, .refresh, .properties])
    }

    var parentURI: ObjectURI? { WPIdentity.abstract(recordID: tagRecordID).uri }

    var childPositionOwner: WPObject? { tag }

    override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await WPSStockIcon.folder(size: size, isOpen: isOpen)
    }

    override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }
}
