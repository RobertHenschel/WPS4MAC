import AppKit
import Foundation
import WPSKit

final class WPLLMSettings: WPAbstract, @unchecked Sendable {
    init(recordID: String, title: String, handle: WPHandle?, style: WPObjectStyle,
         presentation: FolderEA?, createdAt: Date? = nil, updatedAt: Date? = nil) {
        var capabilities: ObjectCapabilities = [.open, .properties, .rename, .delete]
        if style.contains(.template) { capabilities.insert(.template); capabilities.subtract([.rename, .delete]) }
        super.init(
            recordID: recordID, uri: WPIdentity.abstract(recordID: recordID).uri,
            className: ShellClassName.llmSettings, providerID: shellProviderID, title: title,
            capabilities: capabilities, handle: handle, abstractStyle: style,
            containerPresentation: presentation,
            createdAt: createdAt, updatedAt: updatedAt)
    }

    override func icon(size: CGFloat) async -> NSImage? {
        let image = NSImage(systemSymbolName: "brain", accessibilityDescription: nil)
        image?.size = NSSize(width: size, height: size)
        return image
    }
}

/// The in-process provider for shell configuration objects. It deliberately
/// has no inference API: `LocalLLMService` remains an app-owned shell service.
final class ShellObjectProvider: ObjectProvider, @unchecked Sendable {
    let providerID = shellProviderID
    /// Only the synthesized group identities need URI routing; every other
    /// shell object is an abstract reached through its class descriptor.
    let uriSchemes: [String] = [WPTagGroupURI.scheme, WPSearchGroupURI.scheme]
    let providerDisplayName = "WPS Shell"
    let host: any ProviderHost
    let registry: LocalLLMRegistry
    let environment: LocalLLMEnvironment
    let llm: LocalLLMService
    let tags: WPTagService
    /// The Find engine (`37 §4`). A `let`, so reading it from this provider's
    /// nonisolated async methods is race-free; the registry it holds is a
    /// reference that fills in as bundles load, so construction order is fine.
    let search: WPSearchService
    /// The people directory (`40 §5`), for the Timeline pane's People chips.
    /// Handing a shell service to this provider is a constructor change, not a
    /// kit change — `ShellObjectProvider` is an app-target class (`41 §8`).
    let people: PeopleDirectoryService
    /// Detection rules (`42 §4`). Held only so the LLM Settings notebook can
    /// offer its Detections page; this provider never runs a detection, and its
    /// schema-1 `ShellSettingsMarker` payload is deliberately unchanged — the
    /// rules live in `detections.json`, not in the INI store.
    let detectionRules: DetectionRuleStore
    /// The Calendar View's session event cache (`49 §8`), for the pane this
    /// provider offers. Owned by `WorkspaceController` and handed in — a
    /// constructor change, not a kit change, the same way `people` was (`41 §8`).
    let calendarEvents: CalendarEventStore
    /// The Analysis batch runner (`54 §7`). Owned by `WorkspaceController` —
    /// which also has to reach it for ⌘R, window close and payload edits — and
    /// handed in here because `children(of:)` is where a listing is asked for.
    /// A `var` only because construction is circular: the runner's own seams hold
    /// the workspace, so it is set immediately after this provider is built.
    var analysisRuns: WPAnalysisRunner?
    /// The frontier model configuration and its CLI stack (`56 §4.2`, `§6`).
    ///
    /// Owned here for the same reason the local registry and service are: this
    /// provider is what the LLM Settings notebook is built from. Constructing
    /// both starts **nothing** — no binary is even looked for until the Frontier
    /// Models page scans, which is the `42 §7.1` readiness stance one level out.
    let frontierRegistry: FrontierLLMRegistry
    let frontier: FrontierLLMService

    init(host: any ProviderHost, tags: WPTagService, search: WPSearchService,
         people: PeopleDirectoryService, detectionRules: DetectionRuleStore,
         calendarEvents: CalendarEventStore,
         registry: LocalLLMRegistry = LocalLLMRegistry(), environment: LocalLLMEnvironment = LocalLLMEnvironment(),
         frontierRegistry: FrontierLLMRegistry = FrontierLLMRegistry()) {
        self.host = host; self.registry = registry; self.environment = environment
        self.llm = LocalLLMService(registry: registry, environment: environment); self.tags = tags
        self.search = search
        self.people = people
        self.detectionRules = detectionRules
        self.calendarEvents = calendarEvents
        self.frontierRegistry = frontierRegistry
        self.frontier = FrontierLLMService(registry: frontierRegistry)
    }

    func providerClasses() -> [WPClassDescriptor] {
        let marker = try! PropertyListEncoder().encode(ShellSettingsMarker())
        return [WPClassDescriptor(
            className: ShellClassName.llmSettings, parentClassName: "WPAbstract",
            providerID: providerID,
            defaultCapabilities: [.open, .properties, .rename, .delete],
            defaultTemplates: [WPDefaultAbstractTemplate(
                installationID: "org.wps.shell.template.llm-settings", title: "LLM Settings",
                providerPayload: marker)],
            classDisplayName: "LLM Settings",
            awaken: { [weak self] identity, handle in
                guard let self else { throw ProviderError.unresolvable(identity.uri) }
                return try await self.awakenLLMSettings(identity, handle: handle)
            }),
            WPClassDescriptor(
                className: ShellClassName.tag, parentClassName: "WPAbstract",
                providerID: providerID,
                defaultCapabilities: [.open, .container, .refresh, .rename, .delete, .shadowable, .properties],
                defaultTemplates: [WPDefaultAbstractTemplate(
                    installationID: "org.wps.shell.template.tag", title: "New Tag",
                providerPayload: try! WPTagPayload().encoded())],
                classDisplayName: "Tag",
                awaken: { [weak self] identity, handle in
                    guard let self else { throw ProviderError.unresolvable(identity.uri) }
                    return try await self.awakenTag(identity, handle: handle)
                }),
            WPClassDescriptor(
                className: ShellClassName.tagGroup, parentClassName: "WPTransientFolder",
                providerID: providerID,
                defaultCapabilities: [.open, .container, .refresh, .properties],
                classDisplayName: "Object Group",
                awaken: { [weak self] identity, _ in
                    guard let self else { throw ProviderError.unresolvable(identity.uri) }
                    return try await self.resolve(identity.uri)
                }),
            WPClassDescriptor(
                className: ShellClassName.savedSearch, parentClassName: "WPAbstract",
                providerID: providerID,
                defaultCapabilities: [
                    .open, .container, .refresh, .rename, .delete, .shadowable, .properties,
                ],
                defaultTemplates: [WPDefaultAbstractTemplate(
                    installationID: "org.wps.shell.template.saved-search",
                    title: "Search Folder",
                    providerPayload: try! WPSavedSearchPayload().encoded())],
                classDisplayName: "Search Folder",
                awaken: { [weak self] identity, handle in
                    guard let self else { throw ProviderError.unresolvable(identity.uri) }
                    return try await self.awakenSavedSearch(identity, handle: handle)
                }),
            WPClassDescriptor(
                className: ShellClassName.searchGroup, parentClassName: "WPTransientFolder",
                providerID: providerID,
                defaultCapabilities: [.open, .container, .refresh, .properties],
                classDisplayName: "Result Group",
                awaken: { [weak self] identity, _ in
                    guard let self else { throw ProviderError.unresolvable(identity.uri) }
                    return try await self.resolve(identity.uri)
                }),
            WPClassDescriptor(
                className: ShellClassName.calendarView, parentClassName: "WPAbstract",
                providerID: providerID,
                defaultCapabilities: [
                    .open, .container, .refresh, .rename, .delete, .shadowable, .properties,
                ],
                defaultTemplates: [WPDefaultAbstractTemplate(
                    installationID: "org.wps.shell.template.calendar-view",
                    title: "Calendar View",
                    providerPayload: try! WPCalendarViewPayload().encoded())],
                classDisplayName: "Calendar View",
                awaken: { [weak self] identity, handle in
                    guard let self else { throw ProviderError.unresolvable(identity.uri) }
                    return try await self.awakenCalendarView(identity, handle: handle)
                }),
            WPClassDescriptor(
                className: ShellClassName.analysis, parentClassName: "WPAbstract",
                providerID: providerID,
                defaultCapabilities: [
                    .open, .container, .refresh, .rename, .delete, .shadowable, .properties,
                ],
                defaultTemplates: [WPDefaultAbstractTemplate(
                    installationID: "org.wps.shell.template.analysis",
                    title: "Analysis",
                    providerPayload: try! WPAnalysisPayload().encoded())],
                classDisplayName: "Analysis",
                awaken: { [weak self] identity, handle in
                    guard let self else { throw ProviderError.unresolvable(identity.uri) }
                    return try await self.awakenAnalysis(identity, handle: handle)
                })]
    }

    /// Re-derives a group from the owning tag's live membership. A dead tag
    /// record is `unresolvable`, so a restored window closes gracefully; a live
    /// tag with no members of this class resolves to an **empty** group instead,
    /// so a window whose members are merely not resolved yet stays open and
    /// drains (`30 §3`, `§9`).
    func resolve(_ uri: ObjectURI) async throws -> WPObject {
        if let parsed = WPSearchGroupURI.parse(uri) {
            return try await resolveSearchGroup(parsed)
        }
        guard let parsed = WPTagGroupURI.parse(uri) else {
            throw ProviderError.unresolvable(uri)
        }
        guard let tag = try await tags.tag(withRecordID: parsed.tagRecordID) else {
            throw ProviderError.unresolvable(uri)
        }
        let groups = try await tags.groupedMembers(of: tag)
        let match = groups.first { $0.className == parsed.memberClassName }
        let displayName: String
        if let className = parsed.memberClassName {
            if let existing = match?.displayName {
                displayName = existing
            } else {
                displayName = await tags.groupDisplayName(for: className)
            }
        } else {
            displayName = "Unresolved"
        }
        return WPTagGroup(
            tagRecordID: parsed.tagRecordID,
            memberClassName: parsed.memberClassName,
            displayName: displayName,
            count: match?.shadows.count ?? 0,
            tag: tag)
    }

    /// Re-derives a result group by **re-running the search live** and counting
    /// the members of its class (`37 §4.3`). A dead search record is
    /// `unresolvable`, so a restored window closes gracefully; a live search with
    /// no results of this class resolves to an **empty** group so the window
    /// stays open and simply shows nothing.
    private func resolveSearchGroup(
        _ parsed: (searchRecordID: String, memberClassName: String)
    ) async throws -> WPObject {
        // The search record must exist — a group of a deleted search is
        // unresolvable, so a restored window closes gracefully.
        guard (try? await savedSearch(recordID: parsed.searchRecordID)) != nil else {
            throw ProviderError.unresolvable(
                WPSearchGroupURI.uri(
                    searchRecordID: parsed.searchRecordID,
                    memberClassName: parsed.memberClassName))
        }
        // Deliberately **no search here** (`37 §16.7`). Resolving used to run one
        // just to put a count in the title, and `children(of:)` then ran a second
        // one immediately after — two full searches to open one group. The count
        // comes from the listing instead, exactly as a tag group's does (`30 §3`),
        // so opening a group costs one narrowed search.
        return WPSearchGroup(
            searchRecordID: parsed.searchRecordID,
            memberClassName: parsed.memberClassName,
            displayName: await tags.groupDisplayName(for: parsed.memberClassName),
            count: 0)
    }

    private func savedSearch(recordID: String) async throws -> WPSavedSearch {
        guard let folder = try await awakenSavedSearch(
            .abstract(recordID: recordID), handle: nil) as? WPSavedSearch
        else { throw ProviderError.unresolvable(WPIdentity.abstract(recordID: recordID).uri) }
        return folder
    }

    private func awakenSavedSearch(
        _ identity: WPIdentity, handle: WPHandle?
    ) async throws -> WPObject {
        guard case .abstract(let recordID) = identity else {
            throw ProviderError.unresolvable(identity.uri)
        }
        let state = try await host.abstractState(for: recordID)
        return WPSavedSearch(
            recordID: recordID, title: state.title, handle: handle, style: state.style,
            presentation: state.containerPresentation,
            payload: try WPSavedSearchPayload.decode(state.providerPayload),
            createdAt: state.createdAt, updatedAt: state.updatedAt)
    }

    private func awakenCalendarView(
        _ identity: WPIdentity, handle: WPHandle?
    ) async throws -> WPObject {
        guard case .abstract(let recordID) = identity else {
            throw ProviderError.unresolvable(identity.uri)
        }
        let state = try await host.abstractState(for: recordID)
        return WPCalendarView(
            recordID: recordID, title: state.title, handle: handle, style: state.style,
            presentation: state.containerPresentation,
            payload: try WPCalendarViewPayload.decode(state.providerPayload),
            createdAt: state.createdAt, updatedAt: state.updatedAt)
    }

    private func awakenAnalysis(
        _ identity: WPIdentity, handle: WPHandle?
    ) async throws -> WPObject {
        guard case .abstract(let recordID) = identity else {
            throw ProviderError.unresolvable(identity.uri)
        }
        let state = try await host.abstractState(for: recordID)
        return WPAnalysis(
            recordID: recordID, title: state.title, handle: handle, style: state.style,
            presentation: state.containerPresentation,
            payload: try WPAnalysisPayload.decode(state.providerPayload),
            createdAt: state.createdAt, updatedAt: state.updatedAt)
    }

    private func awakenLLMSettings(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject {
        guard case .abstract(let recordID) = identity else { throw ProviderError.unresolvable(identity.uri) }
        let state = try await host.abstractState(for: recordID)
        return WPLLMSettings(recordID: recordID, title: state.title, handle: handle, style: state.style,
                             presentation: state.containerPresentation,
                             createdAt: state.createdAt, updatedAt: state.updatedAt)
    }

    private func awakenTag(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject {
        guard case .abstract(let recordID) = identity else { throw ProviderError.unresolvable(identity.uri) }
        let state = try await host.abstractState(for: recordID)
        return WPTag(recordID: recordID, title: state.title, handle: handle, style: state.style,
                     presentation: state.containerPresentation,
                     payload: try WPTagPayload.decode(state.providerPayload),
                     createdAt: state.createdAt, updatedAt: state.updatedAt)
    }

    // Abstract identities are normally awakened through their registered class
    // descriptor above. This protocol witness is retained for provider ABI;
    // there is no shell URI route that reaches it for a tag. A transient
    // identity can only be a `wpstag://` group — the runtime mints a handle for
    // any transient container it lists, and awakening that handle routes here.
    func awaken(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject {
        if case .transient(let uri) = identity { return try await resolve(uri) }
        return try await awakenLLMSettings(identity, handle: handle)
    }

    func children(of container: WPObject & WPContainer) async throws -> [WPObject] {
        // A tag's own children stay empty: the runtime union supplies its
        // member shadows, and grouping replaces them shell-side so no
        // container-listing opt-out is needed anywhere in the kit (`30 §4`).
        if container is WPTag { return [] }
        // A Calendar View has **no** children (`49 §2` decision 1). It is a
        // container only so it gets a container window and the pane machinery;
        // the pane self-sources its events through the event store, exactly as
        // the plan-41 Timeline does. Icon and Details view therefore render an
        // honestly empty window rather than a lie (`49 §12`).
        if container is WPCalendarView { return [] }
        if let group = container as? WPTagGroup {
            guard let tag = try await tags.tag(withRecordID: group.tagRecordID) else { return [] }
            let groups = try await tags.groupedMembers(of: tag)
            return groups.first { $0.className == group.memberClassName }?.shadows ?? []
        }
        // A Search Folder's children are its live results (`37 §4.3`). Grouping,
        // when enabled, replaces them shell-side in `contents(of:)` — the same
        // division of labour plan 30 uses for tags.
        if let folder = container as? WPSavedSearch {
            return await search.results(for: folder).objects
        }
        // An Analysis's children are what its filter selected (`54 §8.3`). The
        // runner owns the run, the session memo and the held result; this call
        // never blocks on a filtering run — it starts one and returns what is
        // included so far, which is what makes incremental publishing loop-safe.
        if let analysis = container as? WPAnalysis {
            guard let analysisRuns else { return [] }
            return try await analysisRuns.children(of: analysis)
        }
        // A group window is an independent live run — nothing about a search is
        // cached (`37 §4.3`) — but it is **narrowed to its own class** and reports
        // progress in **its own** window, not the parent's (`37 §16.7`).
        if let group = container as? WPSearchGroup, let className = group.memberClassName {
            let folder = try await savedSearch(recordID: group.searchRecordID)
            return await search.results(
                for: folder, memberClassName: className, reportingTo: group.uri
            ).objects.filter { $0.className == className }
        }
        throw ProviderError.notAContainer(container.uri)
    }

    /// The Timeline view (`41 §8`). This is the *container's own* provider
    /// answering, so the single `WorkspaceController.containerPanes` chokepoint
    /// carries it to all three consumers — the window's View submenu, "Open As"
    /// on a tag icon in its parent window, and the View notebook page — with no
    /// new protocol, unlike plan 34's foreign-member routing.
    ///
    /// `WPTag` only, and never the Templates folder's tag template: a template
    /// has no members, so the pane would only ever show an empty axis.
    ///
    /// Since plan 49 this is a two-way branch — the Calendar View pane arrives
    /// through the same chokepoint (`49 §10`). Both routing rules live in pure
    /// named functions beside their layout engines rather than as inline `is`
    /// guards here, because this file is deliberately not compiled into
    /// `WPSTests` (`41 §14.3`).
    func containerPanes(
        for container: WPObject & WPContainer
    ) async -> [ProviderContainerPane] {
        if TimelinePaneRouting.offersTimeline(for: container), let tag = container as? WPTag {
            return [
                ProviderContainerPane(
                    descriptor: ContainerPaneDescriptor(
                        id: TimelinePaneController.paneID,
                        title: TimelinePaneController.paneTitle,
                        presentation: .fullWindow),
                    makeController: { [self] in makeTimelinePaneController(for: tag) }),
            ]
        }
        if CalendarPaneRouting.offersCalendarView(for: container),
           let calendarView = container as? WPCalendarView {
            return [
                ProviderContainerPane(
                    descriptor: ContainerPaneDescriptor(
                        id: CalendarPaneRouting.paneID,
                        title: CalendarPaneRouting.paneTitle,
                        presentation: .fullWindow),
                    makeController: { [self] in makeCalendarPaneController(for: calendarView) }),
            ]
        }
        // The Analysis report (`55 §5.2`) — a **`.split`** pane, unlike the two
        // above: the Details listing stays on top and the report is drawn under
        // it, the Mail View shape.
        if AnalysisPaneRouting.offersReport(for: container),
           let analysis = container as? WPAnalysis {
            return [
                ProviderContainerPane(
                    descriptor: ContainerPaneDescriptor(
                        id: AnalysisPaneRouting.paneID,
                        title: AnalysisPaneRouting.paneTitle,
                        presentation: .split),
                    makeController: { [self] in makeAnalysisReportPane(for: analysis) }),
            ]
        }
        return []
    }

    @MainActor
    private func makeAnalysisReportPane(
        for analysis: WPAnalysis
    ) -> any ContainerPaneController {
        AnalysisReportPaneController(analysis: analysis, runner: analysisRuns)
    }

    @MainActor
    private func makeTimelinePaneController(for tag: WPTag) -> any ContainerPaneController {
        TimelinePaneController(tag: tag, tags: tags, people: people, host: host)
    }

    @MainActor
    private func makeCalendarPaneController(
        for calendarView: WPCalendarView
    ) -> any ContainerPaneController {
        CalendarPaneController(view: calendarView, store: calendarEvents, host: host)
    }

    func open(_ object: WPObject) async throws -> OpenBehavior {
        guard object is WPLLMSettings || object is WPTag || object is WPTagGroup
            || object is WPSavedSearch || object is WPSearchGroup || object is WPCalendarView
            || object is WPAnalysis
        else {
            throw ProviderError.unresolvable(object.uri)
        }
        return object is WPLLMSettings ? .notebook : .container
    }

    func createObject(_ request: WPObjectCreationRequest) async throws -> WPObjectCreationResult {
        if request.className == ShellClassName.tag, let template = request.template as? WPTag {
            let title = try await tags.uniqueTitle(request.proposedName ?? template.title)
            return .abstract(WPAbstractDraft(
                title: title,
                providerPayload: try WPTagPayload(lastUsedAt: Date()).encoded()))
        }
        // A torn-off Search Folder starts with an **empty** query, deliberately
        // not a copy of the template's: it must open instantly and empty rather
        // than inheriting criteria the owner never chose (`37 §3.2`).
        if request.className == ShellClassName.savedSearch,
           let template = request.template as? WPSavedSearch {
            return .abstract(WPAbstractDraft(
                title: request.proposedName ?? template.title,
                providerPayload: try WPSavedSearchPayload().encoded()))
        }
        // A torn-off Calendar View starts with an **empty** selection, for the
        // same reason a torn-off Search Folder starts with an empty query: it
        // must open instantly and state "No calendars selected" rather than
        // inheriting calendars the owner never chose (`49 §4.1`, `§11`).
        if request.className == ShellClassName.calendarView,
           let template = request.template as? WPCalendarView {
            return .abstract(WPAbstractDraft(
                title: request.proposedName ?? template.title,
                providerPayload: try WPCalendarViewPayload().encoded()))
        }
        // A torn-off Analysis starts with **no source and an empty filter task**,
        // for the same reason the two above start empty: it must open instantly
        // rather than inheriting someone else's hour-long run (`54 §4.3`).
        if request.className == ShellClassName.analysis,
           let template = request.template as? WPAnalysis {
            return .abstract(WPAbstractDraft(
                title: request.proposedName ?? template.title,
                providerPayload: try WPAnalysisPayload().encoded()))
        }
        guard request.className == ShellClassName.llmSettings,
              let template = request.template as? WPLLMSettings else {
            throw ProviderError.unsupportedOperation("create shell object")
        }
        let state = try await host.abstractState(for: template.recordID)
        return .abstract(WPAbstractDraft(title: "LLM Settings", providerPayload: state.providerPayload))
    }

    func dropProposal(for source: WPObject, into container: WPObject & WPContainer) async -> DropOperation {
        if source is WPTag, source.capabilities.contains(.template),
           container.className == "org.wps.fs.tags-folder" {
            return .createFromTemplate
        }
        guard source.capabilities.contains(.template) else { return .notAllowed }
        // A Search Folder is torn off to wherever the owner wants it — any
        // filesystem folder, including the desktop (owner decision `37 §15.4`:
        // no Searches system folder). Never into a transient container, which
        // cannot hold a located abstract.
        // A Calendar View is torn off wherever the owner wants it, on the same
        // terms as a Search Folder: any filesystem folder including the desktop,
        // never a transient container (which cannot hold a located abstract).
        // An Analysis is torn off on the same terms as a Search Folder and a
        // Calendar View: any filesystem folder including the desktop, never a
        // transient container (which cannot hold a located abstract).
        if source is WPSavedSearch || source is WPCalendarView || source is WPAnalysis {
            return container is WPFileSystem ? .createFromTemplate : .notAllowed
        }
        return source is WPLLMSettings && container is WPFileSystem
            ? .createFromTemplate : .notAllowed
    }

    func notebookPages(for object: WPObject) async -> [ProviderNotebookPage] {
        guard object is WPLLMSettings else { return [] }
        return [
            ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(id: "org.wps.shell.page.models", title: "Models"),
                makeController: { LocalLLMNotebookPage(registry: self.registry, environment: self.environment, service: self.llm) }),
            // Detection rules (`42 §12` slice 5) sit beside the models they run
            // on, because the same object already answers "how does this shell
            // use a local LLM?".
            ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.shell.page.detections", title: "Detections"),
                makeController: { DetectionNotebookPage(store: self.detectionRules) }),
            // **Last in the notebook**, as the owner asked (`56 §5`): the models
            // that are not this machine's. Detections deliberately stay above
            // it and stay local-only forever (`56 §8`).
            ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.shell.page.frontier-models", title: "Frontier Models"),
                makeController: {
                    FrontierLLMNotebookPage(
                        registry: self.frontierRegistry, service: self.frontier)
                }),
        ]
    }

    func shutdown() async { await llm.shutdown() }
}

private struct ShellSettingsMarker: Codable { let schemaVersion = 1 }
