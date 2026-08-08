import AppKit
import Foundation
import WPSKit

// `ShellClassName` and `shellProviderID` live in `ShellIdentity.swift`.
// `WPSavedSearchPayload`, `WPSearchGroupURI`, and the dispatch planning rules
// live in `WPSavedSearchModel.swift` with the rest of the dependency-free search
// model, so the test bundle can compile them.

/// A **Search Folder** (`37-search-folders.md`): a saved query that behaves like
/// any other V2 folder. Its Properties notebook defines where to search
/// (provider scopes and container roots) and what to match (criteria over
/// provider-declared fields); opening or refreshing it runs the search **live**
/// and lists the results as ordinary objects.
///
/// It is a `WPAbstract` for the same reason `WPTag` is: the query is the shell's
/// own durable state, it lives in the INI-analog store, and the object is torn
/// off a template to wherever the owner wants it (`37 §3.1`, owner decision
/// `§15.4` — there is deliberately no Searches system folder). Results are never
/// persisted, so nothing about this object grows with the size of a result set.
final class WPSavedSearch: WPAbstractFolder, WPLiveResultContainer, @unchecked Sendable {
    let payload: WPSavedSearchPayload

    init(recordID: String, title: String, handle: WPHandle?, style: WPObjectStyle,
         presentation: FolderEA?, payload: WPSavedSearchPayload,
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
            className: ShellClassName.savedSearch, providerID: shellProviderID, title: title,
            capabilities: capabilities, handle: handle, abstractStyle: style,
            containerPresentation: presentation,
            createdAt: createdAt, updatedAt: updatedAt)
    }

    /// The merged cross-provider column listing is what a heterogeneous result
    /// set wants; plan 17's aggregation supplies the columns (`37 §3.1`).
    override var defaultViewMode: ContainerViewMode { .details }

    override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await WPSStockIcon.searchFolder(size: size, isOpen: isOpen)
    }

    override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }
}

/// A virtual by-class subfolder inside a Search Folder (`37 §3.3`), the plan-30
/// `WPTagGroup` analog.
///
/// Nothing about a group is persisted: it is re-derived from a live search on
/// every listing. It is a `WPTransientFolder` so ADR-0066's
/// `transient_presentation` gives its window durable geometry/view mode for
/// free.
///
/// It is the system's **second** `WPHomogeneousMemberContainer` (`34 §3`): every
/// member is the same class, which is what lets that class's own provider offer
/// container panes for this shell-owned window — so a search's Messages group
/// opens in IMAP's Mail View. Unlike a tag group the members are the providers'
/// **live objects** rather than shadows, so the pane's own type guard passes
/// directly and the shadow→target bridge is not involved.
///
/// Deliberately **not** a `WPChildPositionProxy`: a search listing changes on
/// every run, so its children's positions are session-only. (Contrast plan 30,
/// where tag members are durable and their layout had to survive.)
final class WPSearchGroup: WPTransientFolder, WPParentLocating,
    WPHomogeneousMemberContainer, WPLiveResultContainer, @unchecked Sendable
{
    /// Record ID of the owning Search Folder; the durable half of the identity.
    let searchRecordID: String
    /// The member class this group collects. Never nil — a search result is a
    /// live object and always has a class.
    let memberClassName: String?
    /// The pluralized class name without the count, so an open window can
    /// re-title itself as the result set changes under it.
    let groupDisplayName: String
    let count: Int

    init(searchRecordID: String, memberClassName: String, displayName: String, count: Int) {
        self.searchRecordID = searchRecordID
        self.memberClassName = memberClassName
        self.groupDisplayName = displayName
        self.count = count
        super.init(
            uri: WPSearchGroupURI.uri(
                searchRecordID: searchRecordID, memberClassName: memberClassName),
            className: ShellClassName.searchGroup,
            providerID: shellProviderID,
            title: "\(displayName) (\(count))",
            capabilities: [.open, .container, .refresh, .properties])
    }

    var parentURI: ObjectURI? { WPIdentity.abstract(recordID: searchRecordID).uri }

    /// Details, like the flat search window: a homogeneous result set is still a
    /// column listing unless its provider offers a pane (which plan 34's routing
    /// then prefers on its own).
    override var defaultViewMode: ContainerViewMode { .details }

    override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await WPSStockIcon.folder(size: size, isOpen: isOpen)
    }

    override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }
}
