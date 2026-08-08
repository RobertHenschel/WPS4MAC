import AppKit
import Foundation
import OSLog
import WPSKit

struct InteractiveShadowCreation {
    let shadow: WPShadow
    let destination: WPObject & WPContainer
}

@MainActor
final class WorkspaceController {
    let registry = ProviderRegistry()
    /// Resolves mail addresses to known people for every view that colors one
    /// (`40 §5`). Reads the registry lazily, so it can be built before the
    /// providers it publishes from are loaded.
    lazy var peopleDirectory = PeopleDirectoryService(
        providers: { [weak self] in self?.registry.allProviders ?? [] })
    /// User-authored detection rules (`42 §4`), shared by the engine below and
    /// the LLM Settings notebook's Detections page. A plain JSON file beside
    /// `models.json` — no INI store or payload change.
    let detectionRules = DetectionRuleStore()
    /// The one detection engine (`42 §7`), created once the shell's LLM service
    /// exists. All windows share it, because they share the one local model.
    private(set) var detections: DetectionEngine?
    /// Answers "am I free at the proposed time?" across every calendar provider
    /// that publishes the availability hook (`43 §8.1`). Lazy and closure-bound,
    /// so it can be built before the providers it asks are loaded — and so it
    /// never sees a provider itself.
    lazy var scheduling = SchedulingAvailabilityService(accounts: { [weak self] in
        await self?.schedulingAccounts() ?? []
    })
    /// The Calendar View's session event cache (`49 §8`). Owned here rather than by
    /// the pane so it survives closing and reopening the window — which is exactly
    /// where a cache earns its keep. Lazy and closure-bound for the same reason
    /// `scheduling` is: it can be built before the providers it asks are loaded,
    /// and it never sees a provider itself.
    lazy var calendarEvents = CalendarEventStore(accounts: { [weak self] in
        await self?.calendarAccounts() ?? []
    })
    /// One shared Scheduling Window, repopulated per invocation.
    private var schedulingWindow: SchedulingWindowController?
    let activeObjects = WPActiveObjectTable()
    let store: WPINIStore
    let handleRegistry: WPHandleRegistry
    let classManager: WPClassManager
    let snapshots: WPSnapshotStore
    let runtime: WPSRuntime
    let abstractObjects: WPAbstractObjectService
    let presentation: ContainerPresentationService
    let creation: WPObjectCreationService
    let shadows: WPShadowService
    let tags: WPTagService

    /// The Find engine (`37 §4`). Created during startup, once the shell's
    /// provider host exists; the notebook pages and the grouping branch read it.
    private(set) var search: WPSearchService?

    /// The Analysis batch runner (`54 §7`). Created during startup beside the
    /// Find engine, for the same reason: its seams need the provider host and the
    /// LLM stack. Held here rather than only on `ShellObjectProvider` because the
    /// three invalidation gestures — ⌘R, last-window-close, a Source or Filter
    /// edit — are all workspace-level events.
    private(set) var analysisRuns: WPAnalysisRunner?

    private let pluginLoader = ProviderPluginLoader()
    private var shellProvider: ShellObjectProvider?
    private let logger = Logger(subsystem: "org.wps.app", category: "workspace")
    /// Open windows per container, in creation order. More than one window of
    /// a container can be open at once — one per *displayed view*
    /// (`ContainerWindowRouting`), so an Icon view and a Timeline view of the
    /// same tag coexist. An entry is removed when its last window closes.
    private var windowControllers: [ObjectURI: [ContainerWindowController]] = [:]
    /// Containers whose window is being built after an async presentation
    /// preload, so a second open request cannot spawn a duplicate window.
    private var openingContainers: Set<ObjectURI> = []
    private var notebookControllers: [ObjectURI: NotebookWindowController] = [:]
    private var notebookOpenRequests: Set<ObjectURI> = []
    private var commandCache: [ObjectURI: [ProviderObjectCommand]] = [:]
    private var textContentObjectURIs: Set<ObjectURI> = []
    private var commandBusyObjects: Set<ObjectURI> = []
    private var operationCancellationHandlers: [UUID: @Sendable () -> Void] = [:]
    private var operationWindowController: OperationWindowController?
    private var desktop: WPDesktop?
    private var desktopIdentityPath: String?
    private var desktopOpenRequested = false
    private var startupComplete = false
    /// The WarpCenter strip (`WarpCenter/00-Basics.md §12`). Created once at the
    /// end of startup and kept for the session — hiding it orders the panel out
    /// rather than tearing the controller down, so the corner brings back the
    /// same strip. Nil only when the feature has never been on this launch.
    private var warpCenter: WarpCenterPanelController?

    private let configuredDesktopURL: URL
    private let hasExplicitDesktopPath: Bool

    init() throws {
        let environmentPath = ProcessInfo.processInfo.environment["WPS_DESKTOP_PATH"]
        hasExplicitDesktopPath = environmentPath != nil
        // The rule itself lives in the kit so the People provider's directory
        // index resolves the identical folder (`40 §4.1`).
        configuredDesktopURL = WPSDesktopLocation.desktopURL

        let store = try WPINIStore(databaseURL: WPINIStore.defaultDatabaseURL)
        let handles = WPHandleRegistry(store: store)
        let classes = WPClassManager(
            handleRegistry: handles, activeObjects: activeObjects, store: store)
        let snapshots = WPSnapshotStore(store: store)
        let abstractObjects = WPAbstractObjectService(
            store: store, handleRegistry: handles, classManager: classes)
        self.store = store
        self.handleRegistry = handles
        self.classManager = classes
        self.snapshots = snapshots
        self.abstractObjects = abstractObjects
        self.presentation = ContainerPresentationService(abstractObjects: abstractObjects)
        let creation = WPObjectCreationService(
            classManager: classes,
            handleRegistry: handles,
            abstractObjects: abstractObjects,
            providerResolver: { [weak registry] providerID in
                await MainActor.run { registry?.provider(id: providerID) }
            })
        self.creation = creation
        self.shadows = WPShadowService(
            classManager: classes,
            creation: creation,
            abstractObjects: abstractObjects,
            snapshots: snapshots)
        self.runtime = WPSRuntime(
            store: store,
            handleRegistry: handles,
            classManager: classes,
            activeObjects: activeObjects,
            snapshotStore: snapshots,
            uriProviderResolver: { [weak registry] uri in
                await MainActor.run { registry?.provider(for: uri) }
            },
            objectProviderResolver: { [weak registry] object in
                await MainActor.run { registry?.provider(for: object) }
            })
        self.tags = WPTagService(
            shadows: self.shadows, abstractObjects: abstractObjects, store: store,
            handles: handles, runtime: self.runtime, classManager: classes,
            snapshots: snapshots)
    }

    func start() {
        // The tag Color submenu builds its swatches synchronously when the
        // menu pops up (`31 §7`); warming the cache at idle startup keeps that
        // popup instant.
        Task(priority: .utility) {
            await WPSStockIcon.prewarmTagPalette(size: ObjectContextMenu.swatchSize)
        }
        // Either group's default model changing invalidates the reports that
        // model wrote (`56 §7.6`). Both names are observed here because an
        // analysis may route its report to either group, and the runner drops
        // its report caches wholesale rather than indexing them by route.
        for name in [
            DetectionNotifications.llmDefaultModelDidChange,
            FrontierLLMNotifications.defaultChoiceDidChange,
        ] {
            NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.analysisDefaultModelChanged() }
            }
        }
        Task {
            do {
                await shadows.setContainerChangeHandler { [weak self] uris in
                    await MainActor.run {
                        guard let self else { return }
                        for uri in uris { self.containerContentsChanged(uri) }
                    }
                }
                await pluginLoader.loadAll(
                    into: registry,
                    classManager: classManager,
                    handleRegistry: handleRegistry,
                    abstractObjects: abstractObjects,
                    store: store,
                    onContainerChange: { [weak self] uri in
                        Task { @MainActor in self?.containerContentsChanged(uri) }
                    },
                    onActivityChange: { [weak self] token, message in
                        Task { @MainActor in
                            self?.providerActivityChanged(token, message: message)
                        }
                    },
                    onOperationChange: { [weak self] token, update, cancel in
                        Task { @MainActor in
                            self?.providerOperationChanged(
                                token, update: update, cancellationHandler: cancel)
                        }
                    },
                    directory: peopleDirectory.routing(),
                    objectOpener: { [weak self] uri in
                        await self?.openObject(withURI: uri)
                    })
                pluginLoader.presentFailuresIfNeeded()

                // The shell's settings objects use the exact provider host
                // bridge as bundles, but are registered in-process under the
                // reserved `org.wps.shell` identifier.
                let shellHost = ProviderPluginLoader.makeHost(
                    providerID: shellProviderID,
                    classManager: classManager,
                    handleRegistry: handleRegistry,
                    abstractObjects: abstractObjects,
                    store: store,
                    onContainerChange: { [weak self] uri in
                        Task { @MainActor in self?.containerContentsChanged(uri) }
                    },
                    onActivityChange: { [weak self] token, message in
                        Task { @MainActor in self?.providerActivityChanged(token, message: message) }
                    },
                    onOperationChange: { [weak self] token, update, cancel in
                        Task { @MainActor in
                            self?.providerOperationChanged(
                                token, update: update, cancellationHandler: cancel)
                        }
                    },
                    directory: peopleDirectory.routing(),
                    objectOpener: { [weak self] uri in
                        await self?.openObject(withURI: uri)
                    })
                // The Find engine (`37 §4`) reports progress through the same
                // host bridge providers use, so a search's phases reach the
                // ordinary bottom-of-window activity bar with no bespoke UI.
                let searchService = WPSearchService(
                    registry: SearchProviderRegistryAdapter(registry: registry),
                    abstractObjects: abstractObjects,
                    activity: SearchHostActivitySink(host: shellHost))
                self.search = searchService
                let shellProvider = ShellObjectProvider(
                    host: shellHost, tags: tags, search: searchService,
                    people: peopleDirectory, detectionRules: detectionRules,
                    calendarEvents: calendarEvents)
                // The Analysis runner (`54 §7`). Built after the provider so its
                // inference seam can reach that provider's LLM stack, and handed
                // back into it because `children(of:)` is where a listing is
                // asked for. Constructing it starts nothing — readiness is
                // answered from the registry file and the filesystem, never by
                // launching the helper (`42 §7.1`'s stance).
                let analysisRuns = WPAnalysisRunner(
                    payloads: AnalysisRecordPayloads(abstractObjects: abstractObjects),
                    sources: AnalysisWorkspaceSources(workspace: self, tags: tags),
                    members: AnalysisWorkspaceMembers(workspace: self),
                    inference: AnalysisLocalLLMInference(
                        registry: shellProvider.registry,
                        environment: shellProvider.environment,
                        service: shellProvider.llm),
                    // The frontier seam (`56 §7.3`). Each analysis stage picks
                    // which of the two answers for it; neither is a fallback for
                    // the other, and constructing this starts nothing — the CLIs
                    // are not even looked for until the page scans.
                    frontierInference: AnalysisFrontierInference(
                        registry: shellProvider.frontierRegistry,
                        service: shellProvider.frontier),
                    activity: AnalysisHostActivity(host: shellHost))
                shellProvider.analysisRuns = analysisRuns
                self.analysisRuns = analysisRuns

                for descriptor in shellProvider.providerClasses() {
                    await classManager.register(descriptor)
                }
                registry.register(shellProvider)
                self.shellProvider = shellProvider

                // The detection engine (`42 §7`) needs the shell's LLM stack, so
                // it is built here rather than in `init`. Constructing it starts
                // nothing: readiness is answered from the registry file and the
                // filesystem, never by launching the helper (`42 §7.1`).
                let detectionEngine = DetectionEngine(
                    store: detectionRules,
                    inference: LocalLLMDetectionInference(
                        registry: shellProvider.registry,
                        environment: shellProvider.environment,
                        service: shellProvider.llm))
                self.detections = detectionEngine
                await detectionEngine.loadRules()

                // Register built-in shell-owned classes (the boot step specified
                // in 03 §5.2). Without this the contents(of:) union throws
                // unknownClass for any located abstract (ADR-0008).
                await classManager.registerBuiltInShellClasses(
                    store: store,
                    snapshots: snapshots,
                    shadowState: { [weak shadows] handle in
                        await shadows?.state(for: handle)
                    })
                await abstractObjects.setChangeObserver { [weak self] change in
                    Task { @MainActor in await self?.abstractObjectChanged(change) }
                }

                guard registry.provider(for: ObjectURI("file://x")) != nil else {
                    throw ProviderError.operationFailed(
                        "FileSystem.wpsprovider is missing or incompatible.")
                }

                let handle = try await desktopHandle()
                if case .fileSystem(_, let path) = try await handleRegistry.identity(of: handle) {
                    desktopIdentityPath = standardized(path)
                }
                await classManager.setClassNameResolver { [weak self] identity in
                    guard let self else { throw WPSRuntimeError.classNameUnresolved(identity) }
                    return try await self.className(for: identity)
                }

                guard let awakened = try await classManager.awaken(handle) as? WPDesktop else {
                    throw ProviderError.operationFailed(
                        "<WP_DESKTOP> did not awaken as a WPDesktop object.")
                }
                try await ensureTemplatesFolder(in: awakened.fileURL)
                try await ensureDrivesFolder(in: awakened.fileURL)
                try await ensureTagsFolder(in: awakened.fileURL)
                // The People convenience folder and its custom icon are optional
                // desktop furniture — the People provider may not even be loaded,
                // and a missing bundled icon must never prevent the desktop from
                // opening. Isolate the failure so it degrades rather than aborting
                // the whole startup do-block.
                do {
                    let peopleURL = awakened.fileURL.appendingPathComponent(
                        "People", isDirectory: true)
                    try ensureDirectory(at: peopleURL, role: "People folder")
                    try ensureDefaultCustomIcon(named: "user", at: peopleURL)
                    // Populate the directory snapshot once the folder exists, so
                    // the first mail window already knows who is who (`40 §5.1`).
                    peopleDirectory.scheduleRefresh()
                } catch {
                    logger.error(
                        "Optional People folder seeding failed; continuing: \(error.localizedDescription, privacy: .public)")
                }
                if let templatesHandle = try await handleRegistry.handle(
                    forWellKnown: .templates)
                {
                    try await abstractObjects.ensureDefaultTemplates(
                        from: await classManager.allDescriptors,
                        in: templatesHandle)
                }
                try ensureDefaultFilesystemTemplates(
                    from: registry.allProviders,
                    in: awakened.fileURL.appendingPathComponent("Templates", isDirectory: true))
                let home = try await runtime.resolve(ObjectURI(
                    fileURL: FileManager.default.homeDirectoryForCurrentUser))
                _ = try await shadows.installShadowOnce(
                    markerKey: "org.wps.install.home-directory-shadow.v1",
                    recordID: "system-home-directory-shadow-v1",
                    of: home,
                    in: awakened,
                    title: "Home Directory")
                desktop = awakened
                startupComplete = true
                openDesktop()
                // After the desktop exists, so the first push of the corner
                // already enumerates real objects rather than reporting that
                // startup is still running (`§12.2`).
                restoreWarpCenter()
            } catch {
                desktopOpenRequested = false
                presentError("Could not open WPDesktop", error)
            }
        }
    }

    func shutdown() async {
        for provider in registry.allProviders {
            await provider.shutdown()
        }
    }

    private func className(for identity: WPIdentity) async throws -> String {
        if case .abstract(let recordID) = identity,
           let record = try await store.abstractRecord(withID: recordID)
        {
            return record.className
        }
        if case .fileSystem(_, let path) = identity {
            let url = URL(filePath: path)
            if let info = try? ExtendedAttributeStore.classInfo(at: url),
               let persisted = info.className
            {
                return persisted
            }
            if standardized(path) == desktopIdentityPath
                || standardized(path) == standardized(configuredDesktopURL.path)
            {
                return "org.wps.fs.desktop"
            }
        }
        return try await registry.defaultClassName(for: identity)
    }

    private func desktopHandle() async throws -> WPHandle {
        if let existing = try await handleRegistry.handle(forWellKnown: .desktop) {
            if hasExplicitDesktopPath {
                try ensureDesktopDirectory(at: configuredDesktopURL)
                try await handleRegistry.rebind(existing, to: identity(for: configuredDesktopURL))
            }
            return existing
        }

        try ensureDesktopDirectory(at: configuredDesktopURL)
        let handle = try await handleRegistry.mint(for: identity(for: configuredDesktopURL))
        try await handleRegistry.bindWellKnown(.desktop, to: handle)
        return handle
    }

    private func ensureDesktopDirectory(at url: URL) throws {
        try ensureDirectory(at: url, role: "desktop")
    }

    /// Idempotently bootstraps the real filesystem-backed Templates system
    /// folder, its well-known handle, and the flagged New Folder template.
    private func ensureTemplatesFolder(in desktopURL: URL) async throws {
        let templatesURL = desktopURL.appendingPathComponent("Templates", isDirectory: true)
        try ensureDirectory(at: templatesURL, role: "Templates system folder")

        let templatesIdentity = identity(for: templatesURL)
        let templatesHandle: WPHandle
        if let existing = try await handleRegistry.handle(forWellKnown: .templates) {
            try await handleRegistry.rebind(existing, to: templatesIdentity)
            templatesHandle = existing
        } else {
            templatesHandle = try await handleRegistry.mint(for: templatesIdentity)
        }
        try await handleRegistry.bindWellKnown(.templates, to: templatesHandle)

        var templatesInfo = try ExtendedAttributeStore.classInfo(at: templatesURL)
        templatesInfo.className = "org.wps.fs.templates-folder"
        templatesInfo.handle = templatesHandle.rawValue
        templatesInfo.template = false
        try ExtendedAttributeStore.write(templatesInfo, at: templatesURL)

        let newFolderURL = templatesURL.appendingPathComponent("New Folder", isDirectory: true)
        try ensureDirectory(at: newFolderURL, role: "New Folder template")
        var templateInfo = try ExtendedAttributeStore.classInfo(at: newFolderURL)
        templateInfo.className = "org.wps.fs.folder"
        templateInfo.template = true
        try ExtendedAttributeStore.write(templateInfo, at: newFolderURL)
    }

    /// Repairs the protected real Drives system folder without replacing its
    /// contents or its independent `org.wps.folder` presentation EA.
    private func ensureDrivesFolder(in desktopURL: URL) async throws {
        let drivesURL = desktopURL.appendingPathComponent("Drives", isDirectory: true)
        try ensureDirectory(at: drivesURL, role: "Drives system folder")
        let drivesIdentity = identity(for: drivesURL)
        let drivesHandle: WPHandle
        if let existing = try await handleRegistry.handle(forWellKnown: .drives) {
            try await handleRegistry.rebind(existing, to: drivesIdentity)
            drivesHandle = existing
        } else {
            drivesHandle = try await handleRegistry.mint(for: drivesIdentity)
        }
        try await handleRegistry.bindWellKnown(.drives, to: drivesHandle)
        var info = try ExtendedAttributeStore.classInfo(at: drivesURL)
        info.className = "org.wps.fs.drives-folder"
        info.handle = drivesHandle.rawValue
        info.template = false
        try ExtendedAttributeStore.write(info, at: drivesURL)
    }

    /// Repairs the protected real Tags system folder and binds its stable
    /// well-known HOBJECT. Its children are shell-owned located abstracts.
    private func ensureTagsFolder(in desktopURL: URL) async throws {
        let tagsURL = desktopURL.appendingPathComponent("Tags", isDirectory: true)
        try ensureDirectory(at: tagsURL, role: "Tags system folder")
        let identity = identity(for: tagsURL)
        let handle: WPHandle
        if let existing = try await handleRegistry.handle(forWellKnown: .tags) {
            try await handleRegistry.rebind(existing, to: identity)
            handle = existing
        } else {
            handle = try await handleRegistry.mint(for: identity)
        }
        try await handleRegistry.bindWellKnown(.tags, to: handle)
        var info = try ExtendedAttributeStore.classInfo(at: tagsURL)
        info.className = "org.wps.fs.tags-folder"
        info.handle = handle.rawValue
        info.template = false
        try ExtendedAttributeStore.write(info, at: tagsURL)
    }

    private func ensureDirectory(at url: URL, role: String) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw ProviderError.operationFailed("The \(role) path is not a folder: \(url.path)")
            }
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Seeds system-folder artwork without replacing a later user-selected
    /// custom icon. The raw image lives on the real folder, not in registry
    /// state, so it follows ordinary filesystem moves and copies.
    private func ensureDefaultCustomIcon(named resourceName: String, at url: URL) throws {
        if try ExtendedAttributeStore.data(
            forExtendedAttribute: ExtendedAttributeStore.iconKey, at: url) != nil
        {
            return
        }
        guard let resourceURL = Bundle.main.url(
            forResource: resourceName, withExtension: "png")
        else {
            throw ProviderError.operationFailed(
                "The bundled \(resourceName).png icon is missing.")
        }
        try ExtendedAttributeStore.write(
            Data(contentsOf: resourceURL),
            forExtendedAttribute: ExtendedAttributeStore.iconKey,
            at: url)
    }

    private func ensureDefaultFilesystemTemplates(
        from providers: [any ObjectProvider], in templatesURL: URL
    ) throws {
        let installationKey = "org.wps.template.installation-id"
        let existing = (try? FileManager.default.contentsOfDirectory(
            at: templatesURL, includingPropertiesForKeys: nil)) ?? []
        var installed: Set<String> = []
        for url in existing {
            guard let info = try? ExtendedAttributeStore.classInfo(at: url),
                  let data = info.settings?[installationKey],
                  let id = String(data: data, encoding: .utf8)
            else { continue }
            installed.insert(id)
        }

        for provider in providers {
            guard let source = provider as? any DefaultFilesystemTemplateProviding else {
                continue
            }
            for template in source.defaultFilesystemTemplates()
            where !installed.contains(template.installationID) {
                var url = templatesURL.appendingPathComponent(template.filename)
                var number = 2
                let ext = url.pathExtension
                let stem = url.deletingPathExtension().lastPathComponent
                while FileManager.default.fileExists(atPath: url.path) {
                    url = templatesURL.appendingPathComponent("\(stem) \(number)")
                    if !ext.isEmpty { url.appendPathExtension(ext) }
                    number += 1
                }
                try template.contents.write(to: url)
                var info = ClassInfoEA(className: template.className, template: true)
                info.settings = [installationKey: Data(template.installationID.utf8)]
                try ExtendedAttributeStore.write(info, at: url)
                installed.insert(template.installationID)
            }
        }
    }

    private func identity(for url: URL) -> WPIdentity {
        let bookmark = try? url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil)
        return .fileSystem(bookmark: bookmark, path: url.standardizedFileURL.path)
    }

    private func standardized(_ path: String) -> String {
        URL(filePath: path).standardizedFileURL.path
    }

    func openDesktop() {
        guard startupComplete, let desktop else { return }
        guard !desktopOpenRequested else {
            windowControllers[desktop.uri]?.first?.showWindow(nil)
            windowControllers[desktop.uri]?.first?.window?.makeKeyAndOrderFront(nil)
            return
        }
        desktopOpenRequested = true
        Task { await openContainer(desktop) }
    }

    var isDesktopWindowOpen: Bool {
        guard let desktop else { return false }
        return windowControllers[desktop.uri]?.first?.window?.isVisible == true
    }

    /// The desktop object, for the WarpCenter's data source (`§12.2`). Loosely
    /// typed on purpose: the source needs a container to enumerate, not the
    /// concrete `WPDesktop`, and nil is the honest answer while startup runs.
    var desktopFolder: (WPObject & WPContainer)? { desktop }

    // MARK: - WarpCenter (`WarpCenter/00-Basics.md §12`, hot corner `§15`)

    /// Remembered across launches: a master switch that silently reset itself
    /// every morning would be worse than no switch. Absent means **on**, so an
    /// existing install keeps its WarpCenter.
    private static let warpCenterDefaultsKey = "org.wps.warpcenter.enabled"

    private static var warpCenterEnabledDefault: Bool {
        UserDefaults.standard.object(forKey: warpCenterDefaultsKey) as? Bool ?? true
    }

    /// Builds the strip on first use. Failing to find the logo leaves the shell
    /// entirely alone — the WarpCenter is desktop furniture, and a missing
    /// resource must not take the workspace with it, the same isolation the
    /// People folder seeding gets.
    @discardableResult
    private func makeWarpCenterIfNeeded() -> WarpCenterPanelController? {
        if let warpCenter { return warpCenter }
        guard let url = Bundle.main.url(forResource: "OS2Warp", withExtension: "png"),
              let logo = NSImage(contentsOf: url)
        else {
            logger.error("WarpCenter not armed: OS2Warp.png is missing from the bundle.")
            return nil
        }
        warpCenter = WarpCenterPanelController(
            dataSource: WarpCenterWorkspaceSource(workspace: self),
            image: logo,
            // Hosted, the strip is one of the shell's windows, so the
            // right-click item hides it rather than quitting — terminating WPS
            // from its own furniture would be a trap (`§12.3`). With the corner
            // armed this is a nudge and not an off switch: the next push brings
            // the strip back, and **View ▸ WarpCenter** is what turns the
            // feature off (`§15.4`).
            command: WarpCenterCommand(title: "Hide WarpCenter") { [weak self] in
                self?.warpCenter?.hide()
            })
        return warpCenter
    }

    /// Called once at the end of startup: arms the corner if the owner left the
    /// feature on. Never shows the strip — that is the corner's job now.
    private func restoreWarpCenter() {
        guard Self.warpCenterEnabledDefault else { return }
        makeWarpCenterIfNeeded()?.arm()
    }

    /// The **View ▸ WarpCenter** master switch (`§15.4`): armed, not visible.
    /// The strip spends most of its life off screen waiting for the corner, so
    /// a checkmark tracking visibility would be unchecked nearly always.
    var isWarpCenterEnabled: Bool { warpCenter?.isArmed == true }

    func toggleWarpCenter() {
        let enabled = !isWarpCenterEnabled
        if enabled {
            makeWarpCenterIfNeeded()?.arm()
        } else {
            warpCenter?.disarm()
        }
        // Written from the controller's actual state, not from `enabled`: a
        // missing logo leaves the strip unbuilt, and persisting "on" for a
        // feature that could not start would be a lie the next launch inherits.
        UserDefaults.standard.set(isWarpCenterEnabled, forKey: Self.warpCenterDefaultsKey)
    }

    func resolve(_ url: URL) async throws -> WPObject {
        try await runtime.resolve(ObjectURI(fileURL: url))
    }

    func resolve(_ uri: ObjectURI) async throws -> WPObject {
        try await runtime.resolve(uri)
    }

    /// Opens `object`. `overrideMode` is the "Open As" gesture: a transient
    /// view-mode choice for this window only, never written to
    /// `FolderEA.viewMode` (`15-details-view.md §9`). Nil resolves the normal
    /// per-object → class → icon order.
    /// `ProviderHost.openObject` (`40 §7.2`): resolve a URI and open it exactly
    /// as a double-click would. A URI the runtime cannot resolve is logged and
    /// dropped — a provider window is the wrong place to surface a shell
    /// routing failure, and the user's gesture (clicking a stale pill) has no
    /// better answer than "nothing happens".
    func openObject(withURI uri: ObjectURI) async {
        do {
            try await open(try await runtime.resolve(uri))
        } catch {
            logger.error(
                "openObject(\(uri.rawValue, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func open(_ object: WPObject, as overrideMode: ContainerViewMode? = nil) async throws {
        let object = try await shadows.operationalTarget(of: object)
        if object is WPUnavailableAbstract {
            openNotebook(for: object)
            return
        }
        guard let provider = registry.provider(for: object) else {
            throw ProviderError.unresolvable(object.uri)
        }
        switch try await provider.open(object) {
        case .container:
            guard let container = object as? (WPObject & WPContainer) else {
                throw ProviderError.notAContainer(object.uri)
            }
            await openContainer(container, viewMode: overrideMode)
        case .external:
            break
        case .notebook:
            openNotebook(for: object)
        }
    }

    /// Resolution order (`15-details-view.md §9`): the per-object persisted
    /// default, then the class default, then `.icon`.
    func resolvedViewMode(for container: WPObject & WPContainer) -> ContainerViewMode {
        if let persisted = folderSettings(for: container).viewMode
            .flatMap(ContainerViewMode.init(rawValue:))
        {
            return persisted
        }
        // An Analysis's class default depends on whether a report task is
        // written, and an open window holds its container in a `let` — so the
        // instance's payload is stale the moment the Analysis page is edited,
        // and asking it would leave the window in Details until it was closed
        // and reopened (ADR-0181, a reported bug). The runner keeps the record's
        // answer; nil means nothing has read the record yet, in which case the
        // object was just awakened and its own payload is fresh.
        if container is WPAnalysis,
           let producesReport = analysisRuns?.producesReport(for: container.uri)
        {
            return AnalysisPaneRouting.defaultViewMode(producesReport: producesReport)
        }
        return container.defaultViewMode
    }

    func resolvedShadowTarget(for object: WPObject) async throws -> WPObject {
        try await shadows.operationalTarget(of: object)
    }

    func icon(for object: WPObject, size: CGFloat, isOpen: Bool) async -> NSImage? {
        guard object.capabilities.contains(.template) else {
            return await object.icon(size: size, isOpen: isOpen)
        }
        let product = await templateProductIcon(for: object, size: size * 0.7)
        return await WPSStockIcon.templateComposite(product: product, size: size)
    }

    func prefetchObjectCommands(
        for objects: [WPObject]
    ) async -> [ObjectURI: [ProviderObjectCommand]] {
        for object in objects where commandCache[object.uri] == nil {
            let target: WPObject
            if let shadow = object as? WPShadow {
                // Prefetch never resolves (that is the background actor's job),
                // but it must not cache the empty result either: this session
                // would then keep an empty command menu on the row long after
                // resolution succeeded.
                guard let resolved = shadow.target else { continue }
                target = resolved
            } else {
                target = object
            }
            guard let provider = registry.provider(for: target) else { continue }
            commandCache[object.uri] = await provider.objectCommands(for: target)
            if target.capabilities.contains(.textContent) {
                textContentObjectURIs.insert(object.uri)
            } else {
                textContentObjectURIs.remove(object.uri)
            }
        }
        return Dictionary(uniqueKeysWithValues: objects.map {
            ($0.uri, commandCache[$0.uri] ?? [])
        })
    }

    var busyCommandObjectURIs: Set<ObjectURI> { commandBusyObjects }
    var summarizableObjectURIs: Set<ObjectURI> { textContentObjectURIs }

    /// Binds a displayed object to the text a detection pass would read
    /// (`42 §7.1`). Keyed on the **capability**, never on which provider it is,
    /// so anything that can render itself as text participates; the caller has
    /// already resolved shadows, so this is the real target.
    func detectionTarget(for object: WPObject) -> DetectionTarget {
        guard object.capabilities.contains(.textContent),
              let provider = registry.provider(for: object)
        else { return .unsupported }
        return .subject(DetectionSubject(uri: object.uri) {
            try await provider.textContent(of: object)
        })
    }

    // MARK: - Scheduling (`43 §8`, `§9`)

    /// Opens (or repopulates and raises) the one Scheduling Window for a card the
    /// owner clicked. Behind an explicit click only — no selection change reaches
    /// this (`42 §7.1`, `§14.5`).
    func presentSchedulingWindow(card: DetectionCard, messageTitle: String?) {
        if schedulingWindow == nil {
            schedulingWindow = SchedulingWindowController(
                service: scheduling,
                openObject: { [weak self] uri in
                    Task { await self?.openObject(withURI: uri) }
                })
        }
        schedulingWindow?.present(card: card, messageTitle: messageTitle)
    }

    /// One configured, non-template calendar account, before either consumer binds
    /// its own queries to it.
    struct CalendarAccountRecord {
        let provider: any ObjectProvider
        let recordID: String
        let title: String

        var providerDisplayName: String { provider.providerDisplayName }
        var displayName: String {
            title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? providerDisplayName : title
        }
    }

    /// The account-discovery walk (`43 §8.1` step 2), extracted so the Scheduling
    /// Window, the Calendar View's event store and its Calendars page all share
    /// **one** copy rather than growing three that can drift (`49 §3.3`).
    ///
    /// No new registry is needed: the shell already owns the INI store, and
    /// `abstractRecords(ofClass:)` lists every configured record of a class
    /// wherever the owner dropped it.
    ///
    /// Sorted by provider then account: provider order is dictionary order, and a
    /// stable order is what keeps failure rows, progress counts and the Calendars
    /// page's grouping from reshuffling between refreshes.
    private func calendarAccountRecords() async -> [CalendarAccountRecord] {
        var records: [CalendarAccountRecord] = []
        for provider in registry.allProviders where provider.providesCalendarAvailability {
            for descriptor in provider.providerClasses() {
                let stored = (try? await store.abstractRecords(ofClass: descriptor.className))
                    ?? []
                var candidates: [SchedulingAccountDiscovery.Candidate] = []
                for record in stored {
                    guard let state = try? await abstractObjects.state(for: record.recordID)
                    else { continue }
                    candidates.append(SchedulingAccountDiscovery.Candidate(
                        recordID: record.recordID, title: state.title,
                        isTemplate: state.style.contains(.template)))
                }
                // A **template** record is a tear-off source sitting in the
                // Templates folder, not a configured account; asking it would
                // produce a guaranteed failure row on every check (ADR-0135).
                for candidate in SchedulingAccountDiscovery.participating(candidates) {
                    records.append(CalendarAccountRecord(
                        provider: provider, recordID: candidate.recordID,
                        title: candidate.title))
                }
            }
        }
        return records.sorted {
            $0.providerDisplayName == $1.providerDisplayName
                ? $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
                : $0.providerDisplayName.localizedStandardCompare($1.providerDisplayName)
                    == .orderedAscending
        }
    }

    /// Every participating account with the *unnarrowed* availability query bound,
    /// for the Scheduling Window (`43 §8.1`). The query is bound here, so the
    /// service never sees a provider.
    private func schedulingAccounts() async -> [SchedulingAccount] {
        await calendarAccountRecords().map { record in
            let provider = record.provider
            let recordID = record.recordID
            return SchedulingAccount(
                recordID: recordID, title: record.title,
                providerDisplayName: record.providerDisplayName,
                fetch: { interval in
                    try await provider.calendarEvents(
                        accountRecordID: recordID, overlapping: interval)
                })
        }
    }

    /// The same accounts with the **narrowed** query and the listing hook bound,
    /// for the Calendar View's event store and its Calendars page (`49 §8`).
    func calendarAccounts() async -> [CalendarAccount] {
        await calendarAccountRecords().map { record in
            let provider = record.provider
            let recordID = record.recordID
            return CalendarAccount(
                recordID: recordID, title: record.title, providerID: provider.providerID,
                providerDisplayName: record.providerDisplayName,
                fetch: { calendarIDs, interval in
                    try await provider.calendarEvents(
                        accountRecordID: recordID, calendarIDs: calendarIDs,
                        overlapping: interval)
                },
                listCalendars: {
                    try await provider.calendars(accountRecordID: recordID)
                })
        }
    }

    func performCommand(_ command: ProviderObjectCommand, on object: WPObject) async {
        guard !commandBusyObjects.contains(object.uri) else { return }
        guard let target = try? await shadows.operationalTarget(of: object),
              let provider = registry.provider(for: target) else {
            presentError("Could not perform \(command.title)", ProviderError.unresolvable(object.uri))
            return
        }
        commandBusyObjects.insert(object.uri)
        refreshCommandPresentation(for: object.uri)
        defer {
            commandBusyObjects.remove(object.uri)
            refreshCommandPresentation(for: object.uri)
        }
        do {
            try await provider.performCommand(id: command.id, on: target)
        } catch {
            presentError("Could not perform \(command.title)", error)
        }
    }

    func summarize(_ object: WPObject) async {
        guard !commandBusyObjects.contains(object.uri) else { return }
        guard let target = try? await shadows.operationalTarget(of: object),
              target.capabilities.contains(.textContent),
              let provider = registry.provider(for: target), let shellProvider else {
            presentError("Could not summarize \(object.title)", ProviderError.unresolvable(object.uri))
            return
        }
        commandBusyObjects.insert(object.uri); refreshCommandPresentation(for: object.uri)
        defer { commandBusyObjects.remove(object.uri); refreshCommandPresentation(for: object.uri) }
        let token = ProviderOperationToken()
        providerOperationChanged(token, update: ProviderOperationUpdate(
            title: "Summarize", message: "Preparing content…", isCancellable: false), cancellationHandler: nil)
        defer { providerOperationChanged(token, update: nil, cancellationHandler: nil) }
        do {
            providerOperationChanged(token, update: ProviderOperationUpdate(
                title: "Summarize", message: "Requesting faithful source text…", isCancellable: false), cancellationHandler: nil)
            let source = try await provider.textContent(of: target)
            providerOperationChanged(token, update: ProviderOperationUpdate(
                title: "Summarize",
                message: "Source extracted (\(ByteCountFormatter.string(fromByteCount: Int64(source.utf8.count), countStyle: .file))).",
                isCancellable: false), cancellationHandler: nil)
            let result = try await shellProvider.llm.summarize(source) { [weak self] progress in
                Task { @MainActor in
                    let message: String
                    switch progress {
                    case .preparing: message = "Checking the local LLM environment…"
                    case .selectedModel(let model): message = "Using model \(model)."
                    case .measuring: message = "Measuring the model context and source size…"
                    case .partitioning: message = "Dividing the source into context-safe parts…"
                    case .part(let index, let count): message = "Summarizing part \(index) of \(count)…"
                    case .combining(let round): message = "Combining summaries (round \(round))…"
                    case .reductionPart(let round, let index, let count):
                        message = "Reducing round \(round), part \(index) of \(count)…"
                    case .generatingFinal: message = "Generating the final summary…"
                    }
                    self?.providerOperationChanged(token, update: ProviderOperationUpdate(
                        title: "Summarize", message: message, isCancellable: false), cancellationHandler: nil)
                }
            }
            providerOperationChanged(token, update: ProviderOperationUpdate(
                title: "Summarize", message: "Writing the private comparison document…", isCancellable: false), cancellationHandler: nil)
            _ = try await MainActor.run {
                try LLMOutputLauncher().writeAndOpen(
                    summary: result.text, modelID: result.modelID, object: object, source: source)
            }
            providerOperationChanged(token, update: ProviderOperationUpdate(
                title: "Summarize", message: "Completed: summary opened.", isCancellable: false), cancellationHandler: nil)
        } catch is CancellationError {
            providerOperationChanged(token, update: ProviderOperationUpdate(
                title: "Summarize", message: "Canceled.", isCancellable: false), cancellationHandler: nil)
            return
        } catch {
            providerOperationChanged(token, update: ProviderOperationUpdate(
                title: "Summarize", message: "Failed: \(error.localizedDescription)", isCancellable: false), cancellationHandler: nil)
            presentError("Could not summarize \(object.title)", error)
        }
    }

    func invalidateObjectCommands(for uri: ObjectURI) {
        commandCache[uri] = nil
        textContentObjectURIs.remove(uri)
        refreshCommandPresentation(for: uri)
    }

    /// Drops cached commands for a whole listing **without** notifying any
    /// window, for a caller that is about to re-prefetch and redisplay anyway.
    ///
    /// Never call the single-URI form in a loop. Each call asks *every* open
    /// window to re-prefetch its *entire* listing and redraw, so invalidating
    /// N objects one at a time costs N × N command lookups and N full
    /// redisplays — for a 500-message mailbox that is a ~40 second beachball
    /// on every reload, which is exactly what archiving or trashing one
    /// message used to trigger.
    func invalidateObjectCommands(for uris: some Sequence<ObjectURI>) {
        for uri in uris {
            commandCache[uri] = nil
            textContentObjectURIs.remove(uri)
        }
    }

    private func refreshCommandPresentation(for uri: ObjectURI) {
        for controller in windowControllers.values.joined() {
            controller.commandStateChanged(for: uri)
        }
    }

    // MARK: - Properties notebooks

    /// Opens or raises the one non-modal properties notebook for this URI.
    /// Page descriptors are assembled up front; each controller remains lazy
    /// until its tab is first selected.
    func openNotebook(for object: WPObject) {
        if object is WPShadow {
            Task {
                do { openNotebook(for: try await shadows.operationalTarget(of: object)) }
                catch { presentError("Could not open properties", error) }
            }
            return
        }
        guard object.capabilities.contains(.properties) else { return }
        if let existing = notebookControllers[object.uri] {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard notebookOpenRequests.insert(object.uri).inserted else { return }

        Task {
            defer { notebookOpenRequests.remove(object.uri) }
            var pages = StandardNotebookPages.pages(for: object, workspace: self)
            if let provider = registry.provider(for: object) {
                pages += await provider.notebookPages(for: object)
            }
            // Hydrates the synchronous settings cache before the window is
            // built, so a transient object's saved notebook frame — readable
            // only asynchronously — is honored at open time (`09 §12`).
            await presentation.preload(object)
            if let existing = notebookControllers[object.uri] {
                existing.showWindow(nil)
                existing.window?.makeKeyAndOrderFront(nil)
                return
            }
            let controller = NotebookWindowController(
                object: object, pages: pages,
                savedFrame: folderSettings(for: object).notebookFrame?.cgRect,
                workspace: self)
            notebookControllers[object.uri] = controller
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        }
    }

    func notebookClosed(_ uri: ObjectURI) {
        notebookControllers[uri] = nil
    }

    /// Standard pages and open windows share the same storage-class adapter.
    func folderSettings(for object: WPObject) -> FolderEA {
        presentation.settings(for: object)
    }

    func updateFolderSettings(
        for object: WPObject, _ update: (inout FolderEA) -> Void
    ) async throws {
        _ = try await presentation.update(object, update)
        containerSettingsChanged(object.uri)
    }

    func contents(of container: WPObject & WPContainer) async throws -> [WPObject] {
        let objects = try await runtime.contents(of: container)
        let memberShadows = objects.compactMap { $0 as? WPShadow }
        await shadows.enqueue(memberShadows, in: container.uri)

        if let group = container as? WPTagGroup {
            // Resolution completions notify whoever enqueued the work, so the
            // owning tag is registered too: its group counts and its draining
            // Unresolved folder stay live while a group window is open.
            // `enqueue` records the container mapping *before* its
            // queue-admission guard, so this second call adds a notification
            // target without queueing a second resolution (`30 §4`).
            await shadows.enqueue(
                memberShadows,
                in: WPIdentity.abstract(recordID: group.tagRecordID).uri)
            return objects
        }

        // A Search Folder groups by *class of result* the same way a tag groups
        // by class of member (`37 §4.3`), and for the same reason it happens
        // here: grouping is a shell concern, and the flag must come from the
        // record so the View-page toggle is not dead in an open window.
        if let folder = container as? WPSavedSearch, let search {
            guard (try? await search.groupsByType(recordID: folder.recordID)) == true
            else { return objects }
            // Results are live objects, so classification is just their class —
            // no snapshot lookups and no Unresolved bucket, unlike plan 30.
            // Display names are resolved *before* bucketing so the buckets sort
            // by the friendly name ("Notion Rows"), not the raw class id.
            var displayNames: [String: String] = [:]
            for object in objects where displayNames[object.className] == nil {
                displayNames[object.className] = await tags.groupDisplayName(
                    for: object.className)
            }
            let buckets = WPTagGrouping.buckets(
                objects.map { (member: $0, className: $0.className) },
                displayName: { displayNames[$0] ?? $0 })
            return buckets.compactMap { bucket in
                bucket.className.map { className in
                    WPSearchGroup(
                        searchRecordID: folder.recordID,
                        memberClassName: className,
                        displayName: bucket.displayName,
                        count: bucket.members.count)
                }
            }
        }

        // Grouping is a shell concern: the runtime union is left untouched and
        // its located shadows are replaced here with virtual by-type folders
        // (`30 §4`). The flag is read from the tag's *record* — an open window
        // holds its container in a `let` and never re-resolves it, so reading
        // the instance would make the View-page toggle look dead.
        guard let tag = container as? WPTag,
              try await tags.groupsByType(recordID: tag.recordID)
        else { return objects }
        let groups = await tags.groupedMembers(of: tag, members: memberShadows)
        // Anything located in a tag that is not a member shadow (there should
        // be nothing) keeps showing rather than silently disappearing.
        return objects.filter { !($0 is WPShadow) } + groups.map {
            WPTagGroup(
                tagRecordID: tag.recordID,
                memberClassName: $0.className,
                displayName: $0.displayName,
                count: $0.shadows.count,
                tag: tag)
        }
    }

    /// Instant-apply for the View page's "Group by type" checkbox. Disabling
    /// closes any open group window of this tag, whose contents just became
    /// meaningless; the tag's own window reloads either way.
    func setTagGrouping(_ enabled: Bool, on tag: WPTag) async throws {
        try await tags.setGroupsByType(enabled, on: tag)
        if !enabled {
            // `close()` deregisters each window through
            // `containerWindowDidClose`, which owns the last-window teardown.
            for controllers in windowControllers.values
            where (controllers.first?.container as? WPTagGroup)?.tagRecordID == tag.recordID {
                controllers.forEach { $0.close() }
            }
        }
        containerContentsChanged(tag.uri)
    }

    /// A provider's person-facing name, for the Details Provider column and
    /// anywhere else a raw `providerID` would otherwise leak into the UI.
    func providerDisplayName(for providerID: String) -> String {
        registry.provider(id: providerID)?.providerDisplayName ?? providerID
    }

    /// The Sources/Criteria pages just rewrote a Search Folder's query, so any
    /// open window on it must reload — which re-runs the search live (`37 §5`).
    func searchQueryChanged(_ searchURI: ObjectURI) {
        containerContentsChanged(searchURI)
    }

    /// Read-modify-write of an Analysis's payload (`54 §5`), the
    /// `updateCalendarViewPayload` shape. Every write re-reads the record first,
    /// because a `WPAbstract` instance is an immutable snapshot and an open
    /// notebook page may hold a stale one (ADR-0077).
    func updateAnalysisPayload(
        recordID: String, _ mutate: (inout WPAnalysisPayload) -> Void
    ) async {
        guard let state = try? await abstractObjects.state(for: recordID) else { return }
        var payload = (try? WPAnalysisPayload.decode(state.providerPayload))
            ?? WPAnalysisPayload()
        mutate(&payload)
        guard let data = try? payload.encoded() else { return }
        _ = try? await abstractObjects.replacePayload(recordID: recordID, with: data)
    }

    /// Every object an Analysis may read: every Tag, every Search Folder
    /// (`54 §10` scoped the input to exactly these two).
    ///
    /// A flat enumeration of the two shell abstract classes, not a container
    /// drill-down: both live wherever the owner dropped them, so there is no tree
    /// to walk (ADR-0177). Awakening an abstract is a local record read, so
    /// listing them costs nothing remote.
    func analysisSourceCandidates() async -> [AnalysisSourceCandidate] {
        var candidates: [AnalysisSourceCandidate] = []
        for className in [ShellClassName.savedSearch, ShellClassName.tag] {
            let records = (try? await store.abstractRecords(ofClass: className)) ?? []
            for record in records {
                guard let object = try? await runtime.resolve(
                    WPIdentity.abstract(recordID: record.recordID).uri)
                else { continue }
                // A template is not a source: it has no query and no members.
                guard !object.capabilities.contains(.template) else { continue }
                candidates.append(
                    AnalysisSourceCandidate(
                        uri: object.uri,
                        handle: await durableHandle(for: object),
                        title: object.title, className: object.className))
            }
        }
        return candidates.sorted {
            ($0.className, $0.title.lowercased()) < ($1.className, $1.title.lowercased())
        }
    }

    /// The Details rows behind an Analysis's report manifest (`55 §17`): the
    /// same columns the listing above the report shows, resolved through the
    /// same value path, so the two can never disagree.
    ///
    /// Column *values* come from `DetailsListColumn.value(for:columnID:…)`,
    /// which resolves the universal columns shell-side and falls through to the
    /// object's own `detailsValue` — so a provider that declares a column gets
    /// it into the report for free. Hidden and `internalOnly` columns are
    /// excluded: internal ones are provider machinery, and a column the owner
    /// cannot see should not silently reach the model.
    func analysisDetailRows(
        for objects: [WPObject], in container: WPObject & WPContainer
    ) async -> [[(String, String)]] {
        guard !objects.isEmpty else { return [] }
        let columns = await detailsColumns(for: container, children: objects)
            .filter { !$0.internalOnly && $0.visibleByDefault }
        var classDisplayNames: [String: String] = [:]
        for className in Set(objects.map(\.className)) {
            if let name = await classManager.displayName(for: className) {
                classDisplayNames[className] = name
            }
        }
        var providerDisplayNames: [String: String] = [:]
        for providerID in Set(objects.map(\.providerID)) {
            providerDisplayNames[providerID] = providerDisplayName(for: providerID)
        }
        return objects.map { object in
            columns.compactMap { column -> (String, String)? in
                // The title is the manifest's own first field; repeating it as a
                // column would just cost tokens.
                guard column.id != DetailsUniversalColumn.title.id else { return nil }
                let value = DetailsListColumn.value(
                    for: object, columnID: column.id,
                    classDisplayNames: classDisplayNames,
                    providerDisplayNames: providerDisplayNames)
                guard !value.isNone else { return nil }
                let text = DetailsListView.displayString(for: value)
                return text.isEmpty ? nil : (column.title, text)
            }
        }
    }

    /// The object's existing handle, or a freshly minted one — an Analysis stores
    /// its source by handle so renaming or moving it cannot break the link
    /// (`54 §4.2`).
    func durableHandle(for object: WPObject) async -> WPHandle? {
        if let handle = object.handle { return handle }
        return try? await creation.ensureHandle(for: object)
    }

    /// The default local model's id, for the Filter page's Model row. Reading it
    /// launches nothing (`42 §7.1`).
    func defaultLocalModelID() async -> String? {
        guard let shellProvider else { return nil }
        return await shellProvider.registry.defaultModelID()
    }

    /// The Model row under each Analysis stage's Local/Frontier radio pair
    /// (`56 §7.5`): which model that route actually resolves to right now.
    ///
    /// Reading it launches nothing and spends nothing — the local answer is a
    /// registry-file read, the frontier answer is the designated choice plus
    /// whatever the last scan learned about its account.
    func analysisModelRowText(for route: AnalysisModelRoute) async -> String {
        switch route {
        case .local:
            let name = await defaultLocalModelID()
            return name.map {
                "Model: \($0) — models are managed on the LLM Settings object."
            } ?? "No default model is chosen. Models are managed on the LLM Settings object."
        case .frontier:
            guard let shellProvider else { return FrontierLLMMessages.noDefault }
            let description = await shellProvider.frontierRegistry.defaultDescription()
            return description.map {
                "Model: \($0) — Frontier models are managed on the LLM Settings object."
            } ?? FrontierLLMMessages.noDefault
        }
    }

    /// A default model changed on either group's page (`56 §7.6`).
    ///
    /// Drops every session report cache and asks the affected open windows to
    /// re-read. A re-read of a **completed** run answers from the held listing
    /// and starts one `ensureReport`, so the report regenerates on the new model
    /// and no part of the filter runs again. Filter verdict memos and held
    /// listings are deliberately untouched: this changed which model a report
    /// would use, not which one already judged the members.
    func analysisDefaultModelChanged() {
        guard let affected = analysisRuns?.defaultModelChanged() else { return }
        for uri in affected {
            windowControllers[uri]?.forEach { $0.reloadContents() }
        }
    }

    /// A Source or Filter edit reaches an already-open Analysis window with no
    /// manual refresh (`54 §5`). The held listing is dropped first, so the
    /// repaint cannot show the result of the *previous* question — and the memo
    /// is kept, so an edit that only widens the source costs only the new
    /// members.
    func analysisConfigurationChanged(_ analysisURI: ObjectURI) {
        analysisRuns?.invalidate(analysisURI)
        containerContentsChanged(analysisURI)
    }

    /// An **Analysis-task** edit (`55 §4`). Drops only the cached report and
    /// notifies the pane; the filter's held listing, verdict memo and retained
    /// texts are all untouched, so regenerating costs one report and no
    /// re-filtering.
    ///
    /// Deliberately **not** `analysisConfigurationChanged`, and deliberately not
    /// `containerContentsChanged`: the listing did not change, so re-enumerating
    /// the container would be pure cost — the pane observes the runner directly.
    func analysisReportChanged(_ analysisURI: ObjectURI, producesReport: Bool) {
        // Recorded first: `containerSettingsChanged` below re-resolves the view
        // mode, and it has to see the *new* answer.
        analysisRuns?.setProducesReport(producesReport, for: analysisURI)
        analysisRuns?.invalidateReport(analysisURI)
        // **An open window must flip to (or away from) the split view now.**
        // Writing the first task used to leave the window in plain Details until
        // it was closed and reopened — the report generated, the status bar even
        // said so, and there was nowhere to show it (ADR-0181). This is the same
        // path the View page's Default-view radio uses, so an explicit
        // "Open As ▸ Details" for this window still wins.
        containerSettingsChanged(analysisURI)
        // Then the listing re-reads, which is what drives `ensureReport`. The
        // listing itself cannot have changed — only the report has.
        windowControllers[analysisURI]?.forEach { $0.reloadContents() }
    }

    /// ⌘R on a container window, before it re-reads. Reload and refresh are
    /// indistinguishable below this point — both end up in `contents(of:)` — so
    /// the *manual* gesture has to say so here, or an Analysis could never be
    /// re-run without editing it (`54 §8.4`).
    func prepareManualRefresh(of container: WPObject & WPContainer) {
        guard container is WPAnalysis else { return }
        analysisRuns?.invalidate(container.uri)
    }

    /// Read-modify-write of a Calendar View's payload (`49 §7`). There is no
    /// calendar equivalent of `WPSearchService`, and one abstract-payload write
    /// does not justify inventing one.
    func updateCalendarViewPayload(
        recordID: String, to payload: WPCalendarViewPayload
    ) async {
        guard let data = try? payload.encoded() else { return }
        _ = try? await abstractObjects.replacePayload(recordID: recordID, with: data)
    }

    /// A selection edit in Properties reaches an already-open Calendar View window
    /// with no manual refresh (`49 §8.1`). The cache is dropped first, so the
    /// repaint cannot show a pre-edit answer for a calendar just unchecked.
    func calendarSelectionChanged(_ viewURI: ObjectURI) {
        calendarEvents.invalidate()
        containerContentsChanged(viewURI)
    }

    /// Provider-generic root containers for the search-root picker (`37 §5.1`).
    /// Only containers of the addressed provider, so a picker never wanders into
    /// another provider's space through a shadow or a mount.
    func searchRootContainers(providerID: String) async -> [WPObject & WPContainer] {
        guard let provider = registry.provider(id: providerID) else { return [] }
        var result: [WPObject & WPContainer] = []
        for object in await provider.rootObjects() {
            guard object.providerID == providerID,
                let container = object as? (WPObject & WPContainer)
            else { continue }
            result.append(container)
        }
        // A provider whose roots are located abstracts (IMAP accounts, Notion
        // databases) returns none from `rootObjects`, so fall back to its
        // search scopes, which name exactly those configured roots.
        if result.isEmpty {
            for scope in await provider.searchScopes() {
                guard let object = try? await runtime.resolve(ObjectURI(scope.id)),
                    object.providerID == providerID,
                    let container = object as? (WPObject & WPContainer)
                else { continue }
                result.append(container)
            }
        }
        return result.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    func searchChildContainers(
        of container: WPObject & WPContainer
    ) async -> [WPObject & WPContainer] {
        guard let provider = registry.provider(for: container),
            let children = try? await provider.children(of: container)
        else { return [] }
        return children.compactMap { object in
            guard object.providerID == provider.providerID,
                let child = object as? (WPObject & WPContainer)
            else { return nil }
            return child
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Instant-apply for the View page's "Group by type" checkbox on a Search
    /// Folder — the `setTagGrouping` twin (`37 §4.3`). Disabling closes any open
    /// group window of this search, whose contents just became meaningless.
    func setSearchGrouping(_ enabled: Bool, on folder: WPSavedSearch) async throws {
        guard let search else { return }
        try await search.setGroupsByType(enabled, recordID: folder.recordID)
        if !enabled {
            // `close()` deregisters each window through
            // `containerWindowDidClose`, which owns the last-window teardown.
            for controllers in windowControllers.values
            where (controllers.first?.container as? WPSearchGroup)?.searchRecordID == folder.recordID {
                controllers.forEach { $0.close() }
            }
        }
        containerContentsChanged(folder.uri)
    }

    /// Instant-apply for the Color submenu (`31 §6`). The Tags folder window
    /// reloads for free — `replacePayload` notifies `.updated` and
    /// `abstractObjectChanged` turns that into a reload of the tag's location —
    /// but a desktop or folder holding a *shadow* of the tag, and the tag's own
    /// window, are not named by that change, so the coarse post-mutation loop
    /// covers them. The snapshot invalidation the colour write needs lives in
    /// `WPTagService.setColor`.
    func setTagColor(_ color: WPSColor?, on tag: WPTag) async throws {
        try await tags.setColor(color, on: tag)
        reloadOpenContainersAfterTagMutation()
    }

    func refreshShadowResolutions(
        in container: WPObject & WPContainer
    ) async throws {
        await shadows.refresh(in: container.uri)
    }

    func templateProductIcon(for template: WPObject, size: CGFloat) async -> NSImage? {
        guard template.capabilities.contains(.template),
            let provider = registry.provider(for: template)
        else { return nil }
        if let productIconProvider = provider as? any TemplateProductIconProviding {
            return await productIconProvider.templateProductIcon(for: template, size: size)
        }
        return await template.icon(size: size)
    }

    func filePromise(for object: WPObject) -> WPSFilePromise? {
        guard object.capabilities.contains(.exportable),
              let provider = registry.provider(for: object) as? any WPSFilePromiseProviding,
              let promise = provider.filePromise(for: object),
              promise.hasSafeFileName,
              !promise.contentType.isEmpty
        else { return nil }
        return promise
    }

    func dropProposal(
        sourceURI: ObjectURI,
        createShadow: Bool,
        into container: WPObject & WPContainer
    ) async -> DropOperation {
        guard let source = try? await resolve(sourceURI) else { return .notAllowed }
        // Every rule the shell can settle from the two objects alone lives in
        // `ObjectDropRules`, so the hover proposal and `performDrop`'s
        // per-object re-check can never drift apart. `nil` means "a template
        // gesture — ask the product class's own provider".
        if let operation = ObjectDropRules.shellOperation(
            source: source, createShadow: createShadow, into: container)
        {
            return operation
        }
        return await creation.proposal(for: source, in: container)
    }

    func performDrop(
        sourceURI: ObjectURI,
        createShadow: Bool,
        into container: WPObject & WPContainer
    ) async throws -> WPObject? {
        try await performDrop(
            sourceURIs: [sourceURI], createShadow: createShadow, into: container
        ).objects.first
    }

    /// Drops every dragged object into `container` as one operation, returning
    /// the objects the drop produced (a re-tag of an existing member produces
    /// nothing, and a member the destination refuses is skipped, so the result
    /// can be shorter than `sourceURIs`), plus which of them were *relocated*
    /// rather than newly created.
    ///
    /// Two batching rules matter here. **Tagging is resolved once** and its
    /// membership refresh fires once at the end: `applyTag` reloads every open
    /// tag window, and a transient container's reload is a live provider fetch,
    /// so the per-object form would re-enumerate N times for one drop.
    /// **One member's failure does not abandon the rest** — the first error is
    /// reported after the batch, and only rethrown when nothing at all
    /// succeeded, so a single-object drop still fails exactly as it used to.
    func performDrop(
        sourceURIs: [ObjectURI],
        createShadow: Bool,
        into container: WPObject & WPContainer
    ) async throws -> ObjectDropOutcome {
        guard !sourceURIs.isEmpty else { return ObjectDropOutcome() }
        let tag = try await owningTag(of: container)
        var created: [WPObject] = []
        var relocated: Set<ObjectURI> = []
        var failure: (any Error)?

        for uri in sourceURIs {
            do {
                let source = try await resolve(uri)
                // The same rule `dropProposal` computed for the *pressed*
                // object, re-derived per object: only that one object's
                // proposal was ever calculated, so a template that rode along
                // in the selection must not become tag membership or a move.
                let operation = ObjectDropRules.shellOperation(
                    source: source, createShadow: createShadow, into: container)
                if let tag {
                    guard case .tagObject? = operation else { continue }
                    if let shadow = try await tags.applyTag(tag, to: source) {
                        created.append(shadow)
                    }
                    continue
                }
                switch operation {
                case .createShadow?:
                    created.append(try await shadows.createShadow(of: source, in: container))
                case .moveShadow?, .moveObject?:
                    // Both are one INI-store relocation; `relocate` picks the
                    // shadow-aware path when the object is a shadow. The moved
                    // object keeps its record — and therefore its URI — which
                    // is why it is reported separately from a creation.
                    guard let abstract = source as? WPAbstract else { continue }
                    let moved = try await relocate(abstract, to: container)
                    relocated.insert(moved.uri)
                    created.append(moved)
                case nil:
                    // A template gesture: only the product class's provider can
                    // rule on it, and `create` re-asks it.
                    if let product = try await creation.create(
                        from: source, in: container, proposedName: source.title)
                    {
                        created.append(product)
                    }
                default:
                    continue
                }
            } catch {
                if failure == nil { failure = error }
            }
        }

        if tag != nil, !created.isEmpty { reloadOpenContainersAfterTagMutation() }
        // A *new tag* (the New Tag template dropped into the Tags folder, or
        // torn off through New ▸) changes what every other open window's
        // right-click Tag submenu must offer, and nothing else names that
        // change: the Tags folder window reloads through
        // `abstractObjectChanged`, but a mail window across the desktop would
        // keep an incomplete tag list until it happened to reload (`27 §16`).
        if created.contains(where: { $0 is WPTag }) { reloadOpenContainers() }
        if let failure {
            if created.isEmpty { throw failure }
            presentError(
                "Some of the dropped objects could not be added to \(container.title)", failure)
        }
        return ObjectDropOutcome(objects: created, relocated: relocated)
    }

    /// The tag a drop into `container` should apply — the tag itself, or the
    /// tag that owns a virtual by-type group (`30 §6`).
    func owningTag(of container: WPObject & WPContainer) async throws -> WPTag? {
        if let tag = container as? WPTag { return tag }
        if let group = container as? WPTagGroup {
            return try await tags.tag(withRecordID: group.tagRecordID)
        }
        return nil
    }

    @discardableResult
    func applyTag(_ tag: WPTag, to object: WPObject) async throws -> WPShadow? {
        let created = try await tags.applyTag(tag, to: object)
        // Membership changes are shell-global metadata. Refresh every open
        // container so an enabled universal Tags column updates immediately.
        if created != nil { reloadOpenContainersAfterTagMutation() }
        return created
    }

    func removeTag(_ tag: WPTag, from object: WPObject) async throws {
        try await tags.removeTag(tag, from: object)
        reloadOpenContainersAfterTagMutation()
    }

    /// The right-click **Tag** submenu's write path (`27 §16`): one tag, the
    /// whole selection, and **one** membership refresh at the end.
    ///
    /// The batching rule is `performDrop`'s, for the same reason — a per-object
    /// refresh re-enumerates every open tag window, and a transient container's
    /// reload is a live provider fetch, so tagging a ten-message selection must
    /// not cost ten of them. One member's failure does not abandon the rest;
    /// the first error is reported after the batch.
    func setTag(recordID: String, on objects: [WPObject], apply: Bool) async {
        guard !objects.isEmpty else { return }
        let tag: WPTag?
        do { tag = try await tags.tag(withRecordID: recordID) } catch {
            presentError("Could not update tags", error)
            return
        }
        guard let tag else { return }

        var changed = false
        var failure: (any Error)?
        for object in objects {
            do {
                if apply {
                    if try await tags.applyTag(tag, to: object) != nil { changed = true }
                } else {
                    try await tags.removeTag(tag, from: object)
                    changed = true
                }
            } catch {
                if failure == nil { failure = error }
            }
        }
        if changed { reloadOpenContainersAfterTagMutation() }
        if let failure {
            presentError(
                apply
                    ? "Some of the selected objects could not be tagged \(tag.title)"
                    : "Some of the selected objects could not have \(tag.title) removed",
                failure)
        }
    }

    /// A dismissal or a rules edit changes which suggestions fire and nothing
    /// else — no container's *contents* move — so every window takes the
    /// cheap path (`32 §6`).
    func reloadOpenContainers() {
        for controller in windowControllers.values.joined() { controller.refreshTagPresentation() }
    }

    /// Membership changed. Only a tag's own window — or one of its by-type
    /// group windows — actually gains or loses a row; everywhere else the rows
    /// are identical and merely draw different pills. Re-enumerating those
    /// windows meant a live provider fetch per open container (a full IMAP
    /// mailbox re-fetch, uncached) for a purely local metadata change.
    private func reloadOpenContainersAfterTagMutation() {
        for controller in windowControllers.values.joined() {
            if controller.isTagContainer {
                controller.reloadContents()
            } else {
                controller.refreshTagPresentation()
            }
        }
    }

    func dropProposal(
        forExternal candidates: [ExternalDropContent],
        onto targetURI: ObjectURI?,
        in container: WPObject & WPContainer
    ) async -> ExternalDropProposal? {
        if let targetURI,
           let target = try? await operationalTarget(for: targetURI),
           let provider = registry.provider(for: target)
        {
            for (index, candidate) in candidates.enumerated() {
                let operation = await provider.dropProposal(
                    forExternal: candidate, onto: target)
                if case .notAllowed = operation { continue }
                return ExternalDropProposal(candidateIndex: index, operation: operation)
            }
        }
        if let index = directoryImportCandidateIndex(candidates, in: container) {
            return ExternalDropProposal(candidateIndex: index, operation: .acceptContent)
        }
        for provider in externalDropProviders(for: container) {
            for (index, candidate) in candidates.enumerated() {
                let operation = await provider.dropProposal(
                    forExternal: candidate, into: container)
                if case .notAllowed = operation { continue }
                return ExternalDropProposal(candidateIndex: index, operation: operation)
            }
        }
        return nil
    }

    /// Runs the import review from the destination window and returns the
    /// **newly created** person, or nil when the address resolved to (or was
    /// merged into) someone who already existed. Returning nil there is what
    /// stops the shell from selecting and repositioning a person the user
    /// didn't just create.
    private func importDroppedAddress(
        _ payload: MailAddressDragPayload, in container: WPObject & WPContainer
    ) async -> WPObject? {
        let candidate = DirectoryCandidate(
            displayName: payload.displayName, emailAddresses: [payload.emailAddress])
        guard let result = await PeopleImportReview.run(
            candidate: candidate,
            service: peopleDirectory,
            in: windowControllers[container.uri]?.first?.window)
        else { return nil }
        containerContentsChanged(container.uri)
        guard result.isNew else { return nil }
        return try? await resolve(result.entry.uri)
    }

    /// A mail address dropped **into the directory home** is an import
    /// (`40 §8.4`).
    ///
    /// The routing is by *place*, not by provider, and that is the load-bearing
    /// choice: the People folder is an ordinary FileSystem `WPFolder`, so
    /// asking "which provider owns this container" yields FileSystem, which
    /// publishes no directory and must never learn that People exists. Asking
    /// the service "is this the directory home" keeps both providers ignorant
    /// of each other.
    private func directoryImportCandidateIndex(
        _ candidates: [ExternalDropContent], in container: WPObject & WPContainer
    ) -> Int? {
        guard peopleDirectory.isAvailable,
              container.uri == peopleDirectory.directoryHomeURI
        else { return nil }
        return candidates.firstIndex { if case .mailAddress = $0 { true } else { false } }
    }

    @discardableResult
    func performDrop(
        ofExternal candidates: [ExternalDropContent],
        onto targetURI: ObjectURI?,
        in container: WPObject & WPContainer
    ) async throws -> WPObject? {
        if let targetURI {
            let target = try await operationalTarget(for: targetURI)
            guard let provider = registry.provider(for: target) else {
                throw ProviderError.unresolvable(target.uri)
            }
            for candidate in candidates {
                guard case .acceptContent = await provider.dropProposal(
                    forExternal: candidate, onto: target) else { continue }
                try await provider.performDrop(ofExternal: candidate, onto: target)
                // Item-targeted mutations replace immutable snapshots. Expire
                // the target so both a direct icon and any shadow icon reload
                // the provider's updated state on the enclosing canvas refresh.
                await classManager.makeDormant(target.uri)
                if let handle = target.handle {
                    await classManager.makeShadowsDormant(targeting: handle)
                }
                return nil
            }
        }
        if let index = directoryImportCandidateIndex(candidates, in: container),
           case .mailAddress(let payload) = candidates[index]
        {
            return await importDroppedAddress(payload, in: container)
        }
        for provider in externalDropProviders(for: container) {
            for candidate in candidates {
                let operation = await provider.dropProposal(forExternal: candidate, into: container)
                if case .notAllowed = operation { continue }
                return try await provider.performDrop(ofExternal: candidate, into: container)
            }
        }
        throw ProviderError.unsupportedOperation("external drop")
    }

    /// The providers external content is offered to for a container-level
    /// drop, in a stable, deterministic order: the container's own provider
    /// first (unchanged precedence), then — only when the container is
    /// filesystem-backed, since only FileSystem folders have no external-
    /// content handling of their own — every other registered provider in
    /// registration order. This is the cross-provider external-drop broker
    /// (`17-url.md §12`): without it, a link dropped into an ordinary folder
    /// is refused, because the FileSystem provider declines all external
    /// content and no other provider is ever consulted. Ambiguity (more than
    /// one non-FileSystem provider claiming the same content) is resolved by
    /// this same registration order; only the URL provider claims links today.
    private func externalDropProviders(
        for container: WPObject & WPContainer
    ) -> [any ObjectProvider] {
        var ordered: [any ObjectProvider] = []
        let ownID = registry.provider(for: container).map {
            ordered.append($0)
            return $0.providerID
        }
        guard container is WPFileSystem else { return ordered }
        for provider in registry.allProviders where provider.providerID != ownID {
            ordered.append(provider)
        }
        return ordered
    }

    private func operationalTarget(for uri: ObjectURI) async throws -> WPObject {
        let object = try await resolve(uri)
        return try await shadows.operationalTarget(of: object)
    }

    /// The complete Details-view column universe for a container: its own
    /// provider's columns, plus (the `17-url.md §11` cross-provider surfacing
    /// decision) every other provider whose class actually appears among
    /// `children` — so a filesystem folder containing bookmarks shows the URL
    /// provider's columns without the URL provider owning the folder itself.
    /// General on purpose: any future provider whose objects can be located
    /// inside another provider's container benefits the same way.
    func detailsColumns(
        for container: WPObject & WPContainer, children: [WPObject]
    ) async -> [DetailsColumnDescriptor] {
        var columns: [DetailsColumnDescriptor] = []
        var seenProviderIDs: Set<String> = []
        if let ownProvider = registry.provider(for: container) {
            seenProviderIDs.insert(ownProvider.providerID)
            columns += await ownProvider.detailsColumns(for: container)
        }
        // A heterogeneous snapshot container (especially a Tag) cannot pass
        // itself off as the provider's native mailbox/database container just
        // to recover column declarations. Persisted snapshot descriptors are
        // the shell-owned, offline-safe column universe for those rows.
        for shadow in children.compactMap({ $0 as? WPShadow }) {
            let snapshot: WPSnapshot?
            if let embeddedSnapshot = shadow.targetState.snapshot {
                snapshot = embeddedSnapshot
            } else {
                snapshot = try? await snapshots.snapshot(for: shadow.targetHandle)
            }
            columns += snapshot?.columns.map(\.descriptor) ?? []
        }
        // A container of other providers' live objects (a Search Folder) gets one
        // shell-declared column naming each row's origin, which is otherwise
        // unknowable in a heterogeneous listing (`37 §16.5`). Providers supply the
        // value through `detailsValue(for:)`; a class that answers nothing simply
        // leaves the cell empty.
        if container is any WPLiveResultContainer {
            columns.append(
                DetailsColumnDescriptor(
                    id: DetailsWellKnownColumn.source, title: "Source", kind: .text,
                    defaultWidth: 150, visibleByDefault: true))
        }
        // First-appearance order, deliberately not a `Set`: the aggregated list
        // decides both the right pane's column order and — through the first
        // descriptor declaring a `defaultSort` — the container's initial sort, so
        // iterating an unordered set made both vary between launches.
        var childProviderIDs: [String] = []
        var seenChildProviderIDs: Set<String> = []
        for child in children {
            let providerID = (child as? WPShadow)?.targetProviderID ?? child.providerID
            if seenChildProviderIDs.insert(providerID).inserted {
                childProviderIDs.append(providerID)
            }
        }
        for providerID in childProviderIDs
        where seenProviderIDs.insert(providerID).inserted {
            if let provider = registry.provider(id: providerID) {
                columns += await provider.detailsColumns(for: container)
            }
        }
        var seenColumnIDs = Set<String>()
        // The single place `internalOnly` is honoured (`32 §11`). This is the
        // only producer of a container's column universe and it has two
        // consumers — the window's Details views and the View page's "Details
        // to display" checklist — so filtering at the call sites would have to
        // be done twice and would drift. It is also where snapshot-derived
        // descriptors enter, which is why `WPSnapshotColumn` round-trips the
        // flag (`32 §4.1`). Everything *upstream* stays unfiltered: the
        // runtime registers and captures the provider's raw column list, which
        // is what puts thread keys and person addresses into snapshots at all.
        return columns.filter {
            !$0.internalOnly && seenColumnIDs.insert($0.id).inserted
        }
    }

    /// Provider-declared views available for this specific container. Keeping
    /// the lookup here preserves the registry as the single provider-routing
    /// authority while giving window/notebook UI a small shell-facing API.
    func containerPanes(
        for container: WPObject & WPContainer
    ) async -> [ProviderContainerPane] {
        var own: [ProviderContainerPane] = []
        var ownerID: String?
        if let provider = registry.provider(for: container) {
            ownerID = provider.providerID
            own = await provider.containerPanes(for: container)
        }
        // A homogeneous synthesized container (a tag's by-type group) is owned
        // by the shell but filled with shadows of one provider class, so that
        // class's provider gets to offer views for it too — Mail View on a
        // tag's "Messages (N)" group (`34 §3`).
        let memberClassName = (container as? any WPHomogeneousMemberContainer)?.memberClassName
        var foreign: [ProviderContainerPane] = []
        if let memberClassName,
            let memberProviderID = ContainerPaneRouting.memberProviderID(
                memberClassName: memberClassName,
                memberClassProviderID:
                    await classManager.descriptor(for: memberClassName)?.providerID,
                ownProviderID: ownerID),
            let memberProvider = registry.provider(id: memberProviderID)
        {
            foreign = await memberProvider.containerPanes(for: container)
        }
        return ContainerPaneRouting.merge(own: own, foreign: foreign)
    }

    /// The named group an object belongs to, if its provider declares one
    /// (`38 §4`). I/O-free by contract, because a window asks on every settled
    /// selection change.
    ///
    /// A shadow answers for its **target** — a tag group's Mail View lists
    /// shadows of messages (`34 §3`), and the relation belongs to the message's
    /// class, not to `WPShadow`. A cold shadow (target not yet resolved) simply
    /// declares no relation; the group listing warms them in the background
    /// (`30 §4`), so the scope becomes available a moment later rather than
    /// wrongly.
    func relation(for object: WPObject) -> ObjectRelation? {
        let subject = relationSubject(object)
        return registry.provider(for: subject)?.relation(for: subject)
    }

    /// The relation members the container's own listing does not hold (`38 §6`).
    /// Streams batches; the caller stops consuming when its scope changes,
    /// which is what cancels the provider's walk.
    func relatedObjects(to object: WPObject) -> AsyncStream<[WPObject]> {
        let subject = relationSubject(object)
        guard let provider = registry.provider(for: subject) else {
            return AsyncStream { $0.finish() }
        }
        return provider.relatedObjects(to: subject)
    }

    private func relationSubject(_ object: WPObject) -> WPObject {
        (object as? WPShadow)?.target ?? object
    }

    /// The `<WP_TEMPLATES>` children accepted by this destination, used by the
    /// empty-area New submenu. The system folder is the single source of truth.
    func acceptedTemplates(for container: WPObject & WPContainer) async -> [WPObject] {
        guard let handle = try? await handleRegistry.handle(forWellKnown: .templates),
            let templatesFolder = try? await classManager.awaken(handle),
            let templatesContainer = templatesFolder as? (WPObject & WPContainer),
            let templates = try? await contents(of: templatesContainer)
        else { return [] }

        var accepted: [WPObject] = []
        for template in templates where template.capabilities.contains(.template) {
            if case .createFromTemplate = await dropProposal(
                sourceURI: template.uri, createShadow: false, into: container)
            {
                accepted.append(template)
            }
        }
        return accepted.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    func rename(_ object: WPObject, to newName: String) async throws -> WPObject {
        if let shadow = object as? WPShadow {
            return try await shadows.rename(shadow, to: newName)
        }
        if let tag = object as? WPTag {
            try await tags.validateRename(of: tag, to: newName)
            let renamed = try await abstractObjects.rename(recordID: tag.recordID, to: newName)
            // Same reason as a newly created tag: every open window's Tag
            // submenu is a cached list of names (`27 §16`).
            reloadOpenContainers()
            return renamed
        }
        if let abstract = object as? WPAbstract {
            return try await abstractObjects.rename(recordID: abstract.recordID, to: newName)
        }
        guard let provider = registry.provider(for: object) else {
            throw ProviderError.unresolvable(object.uri)
        }
        let durableHandle: WPHandle?
        if let handle = object.handle {
            durableHandle = handle
        } else if let file = object as? WPFileSystem {
            durableHandle = try await handleRegistry.handle(for: .fileSystem(
                bookmark: nil, path: file.fileURL.standardizedFileURL.path))
        } else {
            durableHandle = nil
        }
        let renamed = try await provider.rename(object, to: newName)
        if let handle = durableHandle, let file = renamed as? WPFileSystem {
            let bookmark = try? file.fileURL.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
            try await handleRegistry.rebind(handle, to: .fileSystem(
                bookmark: bookmark, path: file.fileURL.standardizedFileURL.path))
            do {
                var info = try ExtendedAttributeStore.classInfo(at: file.fileURL)
                info.handle = handle.rawValue
                try ExtendedAttributeStore.write(info, at: file.fileURL)
            } catch {
                logger.error("Renamed object registry was rebound but its classinfo EA could not be refreshed: \(error.localizedDescription, privacy: .public)")
            }
            await classManager.makeDormant(object.uri)
            await classManager.makeDormant(file.uri)
            await classManager.makeShadowsDormant(targeting: handle)
            return try await classManager.awaken(handle)
        }
        return renamed
    }

    func createDesktopShadow(of object: WPObject) async throws -> WPObject {
        guard let desktop else {
            throw ProviderError.unsupportedOperation("create shadow")
        }
        return try await shadows.createShadow(of: object, in: desktop)
    }

    func createShadowInteractively(
        of object: WPObject,
        currentContainer: WPObject & WPContainer
    ) async throws -> InteractiveShadowCreation? {
        guard object.capabilities.contains(.shadowable) else {
            throw ProviderError.unsupportedOperation("create shadow")
        }
        var destinations: [WPObject & WPContainer] = []
        if let desktop { destinations.append(desktop) }
        destinations.append(contentsOf: windowControllers.values.compactMap { $0.first?.container }
            .filter { !($0 is WPTransient) })
        var seen = Set<ObjectURI>()
        destinations = destinations.filter { seen.insert($0.uri).inserted }

        let alert = NSAlert()
        alert.messageText = "Create Shadow"
        alert.informativeText = "Choose a durable folder for the new shadow."
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for destination in destinations {
            let role = destination is WPDesktop ? "Desktop" : destination.title
            popup.addItem(withTitle: role)
        }
        popup.addItem(withTitle: "Local folder path…")
        if let index = destinations.firstIndex(where: { $0.uri == currentContainer.uri }) {
            popup.selectItem(at: index)
        }
        let path = NSTextField(string: "")
        path.placeholderString = "/exact/path/to/folder"
        let stack = NSStackView(views: [popup, path])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 360, height: 54)
        alert.accessoryView = stack
        guard alert.runModal() == .alertFirstButtonReturn else {
            return nil
        }

        let destination: WPObject & WPContainer
        if popup.indexOfSelectedItem < destinations.count {
            destination = destinations[popup.indexOfSelectedItem]
        } else {
            let raw = path.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                throw ProviderError.operationFailed("Enter an exact local folder path.")
            }
            let url = URL(filePath: raw).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                throw ProviderError.operationFailed("That path is not an openable local folder.")
            }
            let resolvedObject = try await runtime.resolve(ObjectURI(fileURL: url))
            guard let resolved = resolvedObject as? (WPObject & WPContainer) else {
                throw ProviderError.operationFailed("That path is not an openable local folder.")
            }
            destination = resolved
        }
        let shadow = try await shadows.createShadow(of: object, in: destination)
        return InteractiveShadowCreation(shadow: shadow, destination: destination)
    }

    func placeInteractiveShadowCreation(
        _ creation: InteractiveShadowCreation
    ) async throws {
        if let openDestination = windowControllers[creation.destination.uri]?.first {
            try await openDestination.placeCreatedShadow(creation.shadow)
            return
        }

        // A closed destination uses the same saved-first flow model as a live
        // canvas, with its remembered width (or the V2 720-point default).
        let existing = try await contents(of: creation.destination)
            .filter { $0.uri != creation.shadow.uri }
        let settings = try await presentation.refresh(creation.destination)
        let saved = presentation.positions(in: creation.destination, for: existing)
        let layout = IconGridLayout(iconSize: CGFloat(settings.iconSize))
        let width = settings.windowFrame?.cgRect.width ?? 720
        let columns = layout.visibleColumns(for: width)
        let simulated = layout.flow(
            existing.map(\.uri), manualPositions: saved, columns: columns)
        let occupied = layout.occupiedSlots(for: simulated.values)
        let position = layout.origin(for: layout.firstAvailableSlot(
            columns: columns, occupied: occupied))
        try await presentation.recordPositions(
            [(creation.shadow, position)], in: creation.destination)
    }

    func delete(_ object: WPObject) async throws {
        if let abstract = object as? WPAbstract {
            if let shadow = abstract as? WPShadow {
                try await shadows.remove(shadow)
            } else if let tag = abstract as? WPTag {
                try await tags.deleteTag(tag)
                // A deleted tag must leave every open window's Tag submenu, and
                // its former members must lose the pill (`27 §16`).
                reloadOpenContainersAfterTagMutation()
            } else {
                try await destroy(abstract)
            }
            return
        }
        guard let provider = registry.provider(for: object) else {
            throw ProviderError.unresolvable(object.uri)
        }
        try await provider.delete(object)
        if let handle = object.handle {
            try await snapshots.delete(handle)
        }
        await classManager.makeDormant(object.uri)
    }

    /// Rename initiated from the Icon page (instant-apply). Reuses `rename` and
    /// keeps the open properties window in sync. Container views refresh through
    /// the existing fan-out: abstract objects via `abstractObjectChanged`,
    /// filesystem objects via the folder watcher.
    func renameFromProperties(_ object: WPObject, to newName: String) async {
        do {
            let renamed = try await rename(object, to: newName)
            if renamed.uri != object.uri,
                let controller = notebookControllers.removeValue(forKey: object.uri)
            {
                notebookControllers[renamed.uri] = controller
            }
            notebookControllers[renamed.uri]?.objectRenamed(to: renamed)
        } catch {
            presentError("Could not rename \(object.title)", error)
        }
    }

    /// URI-keyed snapshot consumed by container canvases when they populate.
    /// `windowControllers` remains the single source of open-window truth.
    var openContainerURIs: Set<ObjectURI> {
        Set(windowControllers.keys)
    }

    func openParent(of container: WPObject & WPContainer) async throws {
        guard let locating = container as? any WPParentLocating,
              let parentURI = locating.parentURI
        else { throw ProviderError.unsupportedOperation("Open Parent") }
        let parent = try await runtime.resolve(parentURI)
        guard let parentContainer = parent as? (WPObject & WPContainer) else {
            throw ProviderError.notAContainer(parent.uri)
        }
        await openContainer(parentContainer)
    }

    func canOpenParent(of container: WPObject & WPContainer) -> Bool {
        (container as? any WPParentLocating)?.parentURI != nil
    }

    /// Opens `container`'s window, or raises one if already open. `viewMode`
    /// is an "Open As" override: it raises the window already showing that
    /// view, and otherwise opens an **additional** window seeded with it, so
    /// several views of one container can be on screen together
    /// (`ContainerWindowRouting`). A plain open raises the container's first
    /// window; on a fresh window the override seeds the initial view instead
    /// of the resolved default.
    private func openContainer(
        _ container: WPObject & WPContainer, viewMode: ContainerViewMode? = nil
    ) async {
        if raiseExistingWindow(for: container, viewMode: viewMode) { return }
        // Hydrate the presentation cache before building the window so a
        // transient container (IMAP mailbox, Slurm partition, …) restores its
        // persisted Details layout/view/frame at open, not after its first —
        // potentially slow, remote — reload. The reservation guard keeps a
        // second open request from racing a duplicate window during the await.
        guard !openingContainers.contains(container.uri) else { return }
        openingContainers.insert(container.uri)
        await presentation.preload(container)
        openingContainers.remove(container.uri)
        if raiseExistingWindow(for: container, viewMode: viewMode) { return }
        let siblings = windowControllers[container.uri] ?? []
        let controller = ContainerWindowController(
            container: container, workspace: self, initialViewModeOverride: viewMode,
            cascadeFrom: siblings.last?.window?.frame)
        windowControllers[container.uri, default: []].append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        notifyOpenStateChanged(container.uri)
        controller.startInitialLoad()
        // Observation is per container, not per window: only the first window
        // starts it, and only the last window's close ends it.
        if siblings.isEmpty {
            Task { await registry.provider(for: container)?.beginObserving(container) }
        }
    }

    /// Applies `ContainerWindowRouting` to the container's open windows.
    /// Returns true when an existing window was raised; false means the
    /// caller should open a new window.
    private func raiseExistingWindow(
        for container: WPObject & WPContainer, viewMode: ContainerViewMode?
    ) -> Bool {
        let windows = windowControllers[container.uri] ?? []
        switch ContainerWindowRouting.action(
            existingModes: windows.map(\.displayedViewMode), requested: viewMode)
        {
        case .raise(let index):
            let existing = windows[index]
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return true
        case .create:
            return false
        }
    }

    func containerWindowDidClose(_ controller: ContainerWindowController) {
        let container = controller.container
        var remaining = windowControllers[container.uri] ?? []
        remaining.removeAll { $0 === controller }
        windowControllers[container.uri] = remaining.isEmpty ? nil : remaining
        // The container-level teardown belongs to its *last* window: while a
        // sibling view is still open the object must stay awake, observed,
        // and hatched open in its parent.
        guard remaining.isEmpty else { return }
        // An Analysis still filtering when its last window closes is cancelled
        // (owner decision, `54 §8.4`): no invisible background inference. A
        // *completed* run keeps its held listing, so reopening is instant.
        analysisRuns?.windowClosed(container.uri)
        notifyOpenStateChanged(container.uri)
        if container.uri == desktop?.uri {
            desktopOpenRequested = false
        } else {
            Task { await classManager.makeDormant(container.uri) }
        }
        Task { await registry.provider(for: container)?.endObserving(container) }
    }

    private func notifyOpenStateChanged(_ uri: ObjectURI) {
        let isOpen = !(windowControllers[uri]?.isEmpty ?? true)
        for controller in windowControllers.values.joined() {
            controller.openStateChanged(for: uri, isOpen: isOpen)
        }
    }

    private func containerContentsChanged(_ uri: ObjectURI) {
        windowControllers[uri]?.forEach { $0.reloadContents() }
        // An open WarpCenter cascade level showing this container re-reads in
        // place (`WarpCenter/00-Basics.md §16`) — the same signal that reloads
        // a window, so a mailbox level learns of new mail exactly when the Mail
        // View does. Deliberately `warpCenter?`, never `makeWarpCenterIfNeeded`:
        // a change must not conjure the panel, and with no menu open this is a
        // no-op over an empty array.
        warpCenter?.containerContentsChanged(key: uri.rawValue)
        // Every People mutation already reports here, so the directory rides
        // this funnel instead of adding a signalling surface (`40 §5.3`).
        peopleDirectory.containerContentsChanged(uri)
    }

    private func providerActivityChanged(
        _ token: ProviderActivityToken, message: String?
    ) {
        windowControllers[token.containerURI]?.forEach {
            $0.setProviderActivity(token, message: message)
        }
    }

    private func providerOperationChanged(
        _ token: ProviderOperationToken,
        update: ProviderOperationUpdate?,
        cancellationHandler: (@Sendable () -> Void)?
    ) {
        if let cancellationHandler {
            operationCancellationHandlers[token.id] = cancellationHandler
        }
        if update == nil {
            operationCancellationHandlers[token.id] = nil
        }
        // A detection pass reads the displayed message through the provider's
        // ordinary `textContent`, which reports phases like any other operation
        // (`42 §11`). Those phases must not **raise the Operations window**: the
        // owner did not ask for this work by name, and a selection change may no
        // more pop a window than it may raise a dialog (`42 §14.5`). An already
        // open panel still logs them.
        let isAutomatic = detections?.isPassInFlight == true
        if operationWindowController == nil, update != nil, !isAutomatic {
            operationWindowController = OperationWindowController { [weak self] tokenID in
                self?.cancelProviderOperation(tokenID)
            }
        }
        operationWindowController?.setOperation(
            token, update: update, presenting: !isAutomatic)
    }

    private func cancelProviderOperation(_ tokenID: UUID) {
        operationCancellationHandlers[tokenID]?()
        operationCancellationHandlers[tokenID] = nil
        operationWindowController?.markCancellationRequested(tokenID)
    }

    func containerSettingsChanged(_ uri: ObjectURI) {
        windowControllers[uri]?.forEach { $0.applyPersistedFolderSettings() }
    }

    // MARK: - Abstract lifecycle operations (broad UI gestures are deferred)

    func relocate(_ object: WPAbstract, to destination: WPObject & WPContainer) async throws
        -> WPObject
    {
        if let shadow = object as? WPShadow {
            return try await shadows.relocate(shadow, to: destination)
        }
        let handle = try await creation.ensureHandle(for: destination)
        return try await abstractObjects.relocate(recordID: object.recordID, to: handle)
    }

    func copy(_ object: WPAbstract, to destination: WPObject & WPContainer) async throws
        -> WPObject
    {
        guard let descriptor = await classManager.descriptor(for: object.className),
              let provider = registry.provider(id: descriptor.providerID)
        else { throw WPSRuntimeError.unknownClass(object.className) }
        let handle = try await creation.ensureHandle(for: destination)
        return try await abstractObjects.copy(
            recordID: object.recordID,
            to: handle,
            clonePayload: { payload in
                try await provider.cloneAbstractPayload(
                    payload, forClass: object.className)
            })
    }

    func destroy(_ object: WPAbstract) async throws {
        guard let descriptor = await classManager.descriptor(for: object.className),
              let provider = registry.provider(id: descriptor.providerID)
        else { throw WPSRuntimeError.unknownClass(object.className) }
        try await abstractObjects.destroy(
            recordID: object.recordID,
            preflight: { className, payload in
                try await provider.preflightDestroyAbstract(
                    recordID: object.recordID, className: className, payload: payload)
            },
            cleanup: { className, payload in
                try await provider.cleanupDestroyedAbstract(
                    recordID: object.recordID, className: className, payload: payload)
            })
        if let handle = object.handle {
            try await snapshots.delete(handle)
        }
    }

    private func abstractObjectChanged(_ change: WPAbstractChange) async {
        var affected = Set<ObjectURI>()
        for handle in [change.oldLocation, change.newLocation].compactMap({ $0 }) {
            if let identity = try? await handleRegistry.identity(of: handle) {
                affected.insert(identity.uri)
            }
        }
        // A tag's virtual by-type groups are not located anywhere, so the
        // record's location handle never names them: reload them alongside the
        // tag whose membership just changed (`30 §4`).
        for (uri, controllers) in windowControllers {
            guard let group = controllers.first?.container as? WPTagGroup,
                  affected.contains(WPIdentity.abstract(recordID: group.tagRecordID).uri)
            else { continue }
            affected.insert(uri)
        }
        for uri in affected { containerContentsChanged(uri) }
        if change.kind != .relocated {
            invalidateObjectCommands(for: change.objectURI)
            containerSettingsChanged(change.objectURI)
            if change.kind == .destroyed {
                windowControllers[change.objectURI]?.forEach { $0.close() }
                notebookControllers[change.objectURI]?.close()
            } else if let replacement = try? await runtime.resolve(change.objectURI) {
                notebookControllers[change.objectURI]?.objectRenamed(to: replacement)
            }
        }
    }

    func presentError(_ title: String, _ error: Error) {
        // `localizedDescription` alone hides which decode/store failed; the
        // reflected error carries the coding path and case payload to the log
        // without changing the alert the user sees.
        logger.error("\(title, privacy: .public): \(error.localizedDescription, privacy: .public) [\(String(reflecting: error), privacy: .public)]")
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.alertStyle = .warning
        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
