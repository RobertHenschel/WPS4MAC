import AppKit
import Foundation
import WPSKit

/// An **Analysis** (`54-analysis-objects.md`): a folder whose members are its
/// source's members, narrowed by one owner-authored question answered per object
/// by the default local model.
///
/// It is a `WPAbstract` for the same reason `WPSavedSearch` is: the source and
/// the filter task are the shell's own durable state, they live in the INI-analog
/// store, and the object is torn off a template to wherever the owner wants it.
/// **Results are never persisted** — nothing about this object grows with the
/// size of its source, and the one durable reference it holds is the source's
/// handle (`54 §4.1`).
///
/// The listing itself is produced by `WPAnalysisRunner`, which owns the run, the
/// session verdict memo and the held result; this class is only the object.
final class WPAnalysis: WPAbstractFolder, WPLiveResultContainer, @unchecked Sendable {
    let payload: WPAnalysisPayload

    init(recordID: String, title: String, handle: WPHandle?, style: WPObjectStyle,
         presentation: FolderEA?, payload: WPAnalysisPayload,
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
            className: ShellClassName.analysis, providerID: shellProviderID, title: title,
            capabilities: capabilities, handle: handle, abstractStyle: style,
            containerPresentation: presentation,
            createdAt: createdAt, updatedAt: updatedAt)
    }

    /// A filtered set of mail, tickets or issues is a table. Details also brings
    /// plan 17's cross-provider column aggregation, which matters because a Tag
    /// source can be heterogeneous.
    ///
    /// **With a report task written, the split view is the default** (`55 §5.2`,
    /// owner decision 1): the Details listing on top, the report below. A
    /// written task is an unambiguous signal that the report is what the owner
    /// opens this object to read. An explicit per-object view choice still wins
    /// (plan 15's resolution order), and Open As ▸ Details is one click away.
    /// Note this reads **this instance's** payload, which an open window froze
    /// when it opened. `WorkspaceController.resolvedViewMode` therefore asks
    /// `AnalysisPaneRouting.defaultViewMode` about the live record instead, so a
    /// task written while the window is open still flips it (ADR-0181).
    override var defaultViewMode: ContainerViewMode {
        AnalysisPaneRouting.defaultViewMode(producesReport: payload.producesReport)
    }

    override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await WPSStockIcon.analysisFolder(size: size, isOpen: isOpen)
    }

    override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }
}
