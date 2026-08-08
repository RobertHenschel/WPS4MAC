import AppKit
import OSLog
import WPSKit

@MainActor
final class ContainerWindowController: NSWindowController, NSWindowDelegate,
    ContainerViewDelegate
{
    let container: WPObject & WPContainer

    /// True for a tag window *and* for one of its virtual by-type group
    /// windows (`30 §6`): both show tag membership, so Remove Tag, the
    /// confirmation wording, and the post-drop no-rename rule must match.
    var isTagContainer: Bool { container is WPTag || container is WPTagGroup }
    private unowned let workspace: WorkspaceController
    private let canvas = IconCanvasView()
    private let detailsView = DetailsListView()
    private let paneDetailsView = DetailsListView()
    private let scrollView = NSScrollView()
    private let paneSplitView = NSSplitView()
    private let paneSurfaceView = NSView()
    private var paneSurfaceConstraints: [NSLayoutConstraint] = []
    /// The horizontal split that puts the detection panel beside the reading
    /// pane (`42 §8.1`): `[paneSurfaceView | detection panel]`. It is what
    /// `paneSplitView` actually arranges in `.split` mode, so every site that
    /// re-parents `paneSurfaceView` routes through it — a full-window pane still
    /// takes the surface view out and hosts it directly, leaving the panel
    /// behind in the hidden split.
    private let detectionSplitView = NSSplitView()
    /// nil only if the engine does not exist yet (it is built during startup,
    /// before any window opens), in which case no panel is composed at all.
    private let detectionPanel: DetectionPanelController?
    private var hasAppliedInitialDetectionWidth = false
    /// The view currently shown. Provider panes are loaded asynchronously
    /// before the initial contents load, then created lazily on first use.
    private var currentViewMode: ContainerViewMode = .icon
    private var pendingViewMode: ContainerViewMode?
    private var providerPanes: [ProviderContainerPane] = []
    private var paneControllers: [String: any ContainerPaneController] = [:]
    private var childPaneDescriptors: [ObjectURI: [ContainerPaneDescriptor]] = [:]
    /// Set once an "Open As" gesture or the empty-area View submenu switches
    /// this specific open window; while true, a Default-view change elsewhere
    /// (the View notebook page) does not retroactively re-switch this window.
    private var hasViewModeOverride = false
    private var providerDetailsColumns: [DetailsColumnDescriptor] = []
    /// Object Class column display names, keyed by `className`, refreshed each
    /// reload (`15-details-view.md §7`).
    private var classDisplayNames: [String: String] = [:]
    private var providerDisplayNames: [String: String] = [:]
    private let contentRootView = NSView()
    private let contentHostView = NSView()
    /// The ⌘F find bar and the one criterion it is expressing. Session-only by
    /// design: nothing about it is persisted, so a folder never reopens
    /// mysteriously half-empty (`36 §5`).
    private let findBar = FindBarView()
    private var findBarHeightConstraint: NSLayoutConstraint!
    private var findFilter: FindFilter?
    /// The relation scope bar and the one scope it is expressing (`38 §7`).
    /// Session-only like the find bar, and for the same reason: a folder must
    /// never reopen mysteriously showing one thread.
    private let relationScopeBar = RelationScopeBarView()
    private var relationScopeBarHeightConstraint: NSLayoutConstraint!
    private var relationScope: RelationScope?
    /// Members fetched from outside this container, keyed by relation key
    /// (`38 §6.3`). Kept apart from `loadedObjects` so a reload — which replaces
    /// that array wholesale — cannot drop them, and doubles as the per-window
    /// cache that makes re-selecting a thread free.
    private var relationMembers: [String: [WPObject]] = [:]
    /// What to call the scoped objects in the bar — the anchor's class display
    /// name ("Message"), captured when the scope is established so the phrasing
    /// survives a reload that no longer lists the anchor.
    private var relationScopeNoun = "Item"
    /// Bumped on every scope change; a batch arriving for a stale generation is
    /// dropped, the `paneShowGeneration` pattern (`34 §6`).
    private var relationScopeGeneration = 0
    /// The scope Escape just dismissed. Without it the scope would reinstate
    /// itself instantly, because the anchor is still selected (`38 §3.6`).
    /// Held as the whole scope, not just its key: with the subject fallback,
    /// members of one displayed thread can carry different primary keys, and
    /// the dismissal must cover all of them (`38 §17`).
    private var relationScopeSuppressed: RelationScope?
    private var relationScopeDebounce: Task<Void, Never>?
    private var relationSearchTask: Task<Void, Never>?
    /// The settle time before a selection scopes (`38 §3.3`, owner-locked).
    /// It does double duty: it stops a member search per row, and it keeps
    /// arrow-key browsing of the whole folder working, since a run of arrow
    /// keys never settles.
    private static let relationScopeSettleDelay = Duration.milliseconds(400)
    private let activityBar = NSVisualEffectView()
    private let activitySpinner = NSProgressIndicator()
    private let activityLabel = NSTextField(labelWithString: "")
    private var activityHeightConstraint: NSLayoutConstraint!
    private let logger = Logger(subsystem: "org.wps.app", category: "container")
    private var folderState: FolderEA
    private var reloadGeneration = 0
    /// Bumped on every `updatePaneShow`, so a slow shadow resolution started
    /// for an earlier selection can never clobber a newer one (`34 §6`).
    private var paneShowGeneration = 0
    private var acceptedTemplates: [WPObject] = []
    private var loadedObjects: [WPObject] = []
    /// The URIs `displayLoadedObjects` last fed to the views — not the same as
    /// `loadedObjects` while a find filter is narrowing the window, and the set
    /// `applyPendingFocus` has to wait for before it can select or edit a row.
    private var displayedObjectURIs: Set<ObjectURI> = []
    /// A creation gesture that asked for selection (and possibly inline rename)
    /// on objects the views have not been given yet. Held until the reload that
    /// actually carries them lands — see `applyPendingFocus`.
    private var pendingFocus: (uris: Set<ObjectURI>, renameURI: ObjectURI?)?
    private var loadedCommands: [ObjectURI: [ProviderObjectCommand]] = [:]
    private var tagLabels: [ObjectURI: [WPSTagLabel]] = [:]
    private var tagSuggestions: [ObjectURI: [WPTagSuggestion]] = [:]
    /// The right-click Tag submenu's two inputs, from the same walk that
    /// produced `tagLabels` (`27 §16`). Cached because a popping menu cannot
    /// await; kept current by every path that refreshes tag presentation, which
    /// now includes tag creation, rename and deletion.
    private var orderedTagMenuEntries: [WPTagMenuEntry] = []
    private var appliedTagRecordIDsByURI: [ObjectURI: Set<String>] = [:]
    /// The tag the shared colour panel is currently editing for this window
    /// ("Other…", `31 §7`); nil whenever this window does not own the panel.
    private var colorPanelTag: WPTag?
    private var containerCommands: [ProviderObjectCommand] = []
    private struct ActivityState { let message: String; let sequence: Int }
    private var activities: [UUID: ActivityState] = [:]
    private var endedActivityTokens: Set<UUID> = []
    private var activitySequence = 0
    private let filePromiseReceiveQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "org.wps.file-promise.receive"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private static let iconSizes = [32, 48, 64]

    /// One rule for both the `minSize` the user feels and the smallest frame a
    /// restore may produce (ADR-0138).
    private static let minimumWindowSize = NSSize(width: 420, height: 280)

    init(
        container: WPObject & WPContainer, workspace: WorkspaceController,
        initialViewModeOverride: ContainerViewMode? = nil,
        cascadeFrom: CGRect? = nil
    ) {
        self.container = container
        self.workspace = workspace
        self.folderState = workspace.folderSettings(for: container)
        self.detectionPanel = workspace.detections.map {
            DetectionPanelController(engine: $0)
        }
        let resolved = initialViewModeOverride ?? workspace.resolvedViewMode(for: container)
        self.currentViewMode = resolved == .icon || resolved == .details ? resolved : .icon
        self.pendingViewMode = resolved
        self.hasViewModeOverride = initialViewModeOverride != nil

        let defaultFrame = CGRect(x: 180, y: 180, width: 720, height: 500)
        // A frame persisted while a layout bug had collapsed the window (the
        // ADR-0138 title-bar-only windows are already in some FolderEAs) must
        // not resurrect the collapse: restore no smaller than the window's own
        // minimum. `minSize` only guards *user* resizing, not `setFrame`.
        let restored = (folderState.windowFrame?.cgRect).map { rect -> CGRect in
            var healed = rect
            healed.size.width = max(healed.width, Self.minimumWindowSize.width)
            healed.size.height = max(healed.height, Self.minimumWindowSize.height)
            return healed
        }
        // An additional window of an already-open container offsets from its
        // newest sibling instead of landing exactly on top of it. Applied
        // here, before the window delegate exists, so the cascade is never
        // mistaken for a user move and persisted into the shared saved frame.
        let frame = cascadeFrom.map { $0.offsetBy(dx: 28, dy: -28) }
            ?? restored ?? defaultFrame
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = container.title
        window.setFrame(frame, display: false)
        window.minSize = Self.minimumWindowSize
        window.tabbingMode = .disallowed

        super.init(window: window)
        window.delegate = self
        canvas.containerDelegate = self
        detailsView.containerDelegate = self
        paneDetailsView.containerDelegate = self
        paneDetailsView.selectionDidChange = { [weak self] _ in
            // The reading pane fills immediately; only the scope waits for the
            // selection to settle (`38 §3.2`/`§3.3`).
            self?.updatePaneShow()
            self?.scheduleRelationScopeUpdate()
        }
        // Both details views color address columns from the one shell snapshot
        // (`40 §6`); Mail View's top list is `paneDetailsView`.
        let resolve: (String) -> String? = { [weak self] address in
            self?.workspace.peopleDirectory.resolvedName(for: address)
        }
        detailsView.resolveAddress = resolve
        paneDetailsView.resolveAddress = resolve
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(peopleDirectoryDidChange(_:)),
            name: WPSNotifications.peopleDirectoryDidChange,
            object: nil)
        installContent(in: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func peopleDirectoryDidChange(_ notification: Notification) {
        detailsView.peopleDirectoryDidChange()
        paneDetailsView.peopleDirectoryDidChange()
    }

    private func installContent(in window: NSWindow) {
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = canvas
        // The details view manages its own internal split-pane scrolling
        // (`DetailsListView`), so it is a plain sibling view rather than
        // another scroll view's document view; the two are toggled via
        // `isHidden` based on the resolved/overridden view mode (`15 §9/§10`).
        scrollView.isHidden = currentViewMode == .details
        detailsView.isHidden = currentViewMode != .details
        paneSplitView.isHidden = true
        // The **host**, never `paneSurfaceView` itself: once the detection split
        // arranges the surface view, hiding it means *collapse it to zero width*,
        // unhiding does not restore that width, and AppKit's divider autosave
        // then persists the collapse — which is exactly how the panel ended up
        // filling the whole lower region (`42 §14.2`).
        paneSurfaceHost.isHidden = true

        rebuildContextMenu()

        contentHostView.translatesAutoresizingMaskIntoConstraints = false
        activityBar.translatesAutoresizingMaskIntoConstraints = false
        activityBar.material = .headerView
        activityBar.blendingMode = .withinWindow
        activityBar.state = .active
        activityBar.isHidden = true
        activitySpinner.translatesAutoresizingMaskIntoConstraints = false
        activitySpinner.style = .spinning
        activitySpinner.controlSize = .small
        activitySpinner.isIndeterminate = true
        activityLabel.translatesAutoresizingMaskIntoConstraints = false
        activityLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        activityLabel.lineBreakMode = .byTruncatingTail
        activityLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let separator = NSBox()
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator

        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        findBar.onFilterChanged = { [weak self] filter in self?.applyFindFilter(filter) }
        findBar.onTargetChanged = { [weak self] columnID in self?.retargetFind(to: columnID) }
        findBar.onClose = { [weak self] in self?.closeFindBar() }

        relationScopeBar.translatesAutoresizingMaskIntoConstraints = false
        relationScopeBar.isHidden = true
        relationScopeBar.onClear = { [weak self] in
            self?.clearRelationScope(suppressingKey: true)
        }

        contentRootView.addSubview(findBar)
        contentRootView.addSubview(relationScopeBar)
        contentRootView.addSubview(contentHostView)
        contentRootView.addSubview(activityBar)
        activityBar.addSubview(separator)
        activityBar.addSubview(activitySpinner)
        activityBar.addSubview(activityLabel)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        detailsView.translatesAutoresizingMaskIntoConstraints = false
        paneSplitView.translatesAutoresizingMaskIntoConstraints = false
        paneSplitView.isVertical = false
        paneSplitView.dividerStyle = .thin
        paneDetailsView.translatesAutoresizingMaskIntoConstraints = false
        paneSurfaceView.translatesAutoresizingMaskIntoConstraints = false
        configureDetectionSplit()
        paneSplitView.addArrangedSubview(paneDetailsView)
        paneSplitView.addArrangedSubview(paneSurfaceHost)
        contentHostView.addSubview(scrollView)
        contentHostView.addSubview(detailsView)
        contentHostView.addSubview(paneSplitView)
        activityHeightConstraint = activityBar.heightAnchor.constraint(equalToConstant: 0)
        findBarHeightConstraint = findBar.heightAnchor.constraint(equalToConstant: 0)
        relationScopeBarHeightConstraint = relationScopeBar.heightAnchor.constraint(
            equalToConstant: 0)
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: contentRootView.topAnchor),
            findBar.leadingAnchor.constraint(equalTo: contentRootView.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: contentRootView.trailingAnchor),
            findBarHeightConstraint,
            relationScopeBar.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            relationScopeBar.leadingAnchor.constraint(equalTo: contentRootView.leadingAnchor),
            relationScopeBar.trailingAnchor.constraint(equalTo: contentRootView.trailingAnchor),
            relationScopeBarHeightConstraint,
            contentHostView.topAnchor.constraint(equalTo: relationScopeBar.bottomAnchor),
            contentHostView.leadingAnchor.constraint(equalTo: contentRootView.leadingAnchor),
            contentHostView.trailingAnchor.constraint(equalTo: contentRootView.trailingAnchor),
            contentHostView.bottomAnchor.constraint(equalTo: activityBar.topAnchor),
            activityBar.leadingAnchor.constraint(equalTo: contentRootView.leadingAnchor),
            activityBar.trailingAnchor.constraint(equalTo: contentRootView.trailingAnchor),
            activityBar.bottomAnchor.constraint(equalTo: contentRootView.bottomAnchor),
            activityHeightConstraint,
            scrollView.topAnchor.constraint(equalTo: contentHostView.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentHostView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentHostView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: contentHostView.bottomAnchor),
            detailsView.topAnchor.constraint(equalTo: contentHostView.topAnchor),
            detailsView.leadingAnchor.constraint(equalTo: contentHostView.leadingAnchor),
            detailsView.trailingAnchor.constraint(equalTo: contentHostView.trailingAnchor),
            detailsView.bottomAnchor.constraint(equalTo: contentHostView.bottomAnchor),
            paneSplitView.topAnchor.constraint(equalTo: contentHostView.topAnchor),
            paneSplitView.leadingAnchor.constraint(equalTo: contentHostView.leadingAnchor),
            paneSplitView.trailingAnchor.constraint(equalTo: contentHostView.trailingAnchor),
            paneSplitView.bottomAnchor.constraint(equalTo: contentHostView.bottomAnchor),
            separator.topAnchor.constraint(equalTo: activityBar.topAnchor),
            separator.leadingAnchor.constraint(equalTo: activityBar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: activityBar.trailingAnchor),
            activitySpinner.leadingAnchor.constraint(equalTo: activityBar.leadingAnchor, constant: 10),
            activitySpinner.centerYAnchor.constraint(equalTo: activityBar.centerYAnchor, constant: 1),
            activityLabel.leadingAnchor.constraint(equalTo: activitySpinner.trailingAnchor, constant: 7),
            activityLabel.trailingAnchor.constraint(lessThanOrEqualTo: activityBar.trailingAnchor, constant: -10),
            activityLabel.centerYAnchor.constraint(equalTo: activityBar.centerYAnchor, constant: 1),
        ])
        window.contentView = contentRootView
    }

    // MARK: - Detection panel (`42 §8`)

    /// The panel's width for *this* container (owner decision, `42 §14.3`): each
    /// Mail View remembers what was dragged for its own mailbox or tag group. The
    /// container URI is stable across launches, which is what makes it a key.
    ///
    /// **Deliberately not `NSSplitView.autosaveName`.** AppKit's divider
    /// autosaving restores too late here — a reopened window lays out to an equal
    /// split first, AppKit persists *that*, and the width the owner dragged is
    /// gone (`42 §14.4`). One number we write and read ourselves is both simpler
    /// and deterministic.
    private var detectionWidthDefaultsKey: String {
        "org.wps.detection.panelWidth." + container.uri.rawValue
    }

    /// nil until this container has a width of its own; 0 means the owner
    /// collapsed the panel, which is a state worth restoring too.
    private var savedDetectionPanelWidth: CGFloat? {
        guard let stored = UserDefaults.standard.object(
            forKey: detectionWidthDefaultsKey) as? Double
        else { return nil }
        return CGFloat(stored)
    }

    /// What `paneSplitView` arranges below the details list: the detection split
    /// when this window has a panel, otherwise the bare surface view. Every
    /// re-parenting site asks for this rather than naming a view, so switching
    /// Icon ↔ Details ↔ Mail View can neither orphan the panel nor leave the
    /// surface view parented twice.
    private var paneSurfaceHost: NSView {
        detectionPanel == nil ? paneSurfaceView : detectionSplitView
    }

    private func configureDetectionSplit() {
        guard let detectionPanel else { return }
        detectionSplitView.translatesAutoresizingMaskIntoConstraints = false
        detectionSplitView.isVertical = true
        detectionSplitView.dividerStyle = .thin
        detectionSplitView.delegate = detectionPanel
        detectionSplitView.identifier = NSUserInterfaceItemIdentifier(
            "org.wps.detection.split")
        // Persisting the width is ours, not `autosaveName`'s (see
        // `detectionWidthDefaultsKey`). Every divider change the owner makes
        // arrives here; writes are ignored until this window has applied its own
        // saved width, so the equal split AppKit lays out first can never
        // overwrite it.
        detectionPanel.onPanelWidthChanged = { [weak self] width in
            guard let self, hasAppliedInitialDetectionWidth else { return }
            guard savedDetectionPanelWidth != width else { return }
            UserDefaults.standard.set(Double(width), forKey: detectionWidthDefaultsKey)
        }
        paneSurfaceView.identifier = NSUserInterfaceItemIdentifier("org.wps.pane.surface")
        // The card's Check availability button (`43 §9.1`). The workspace owns the
        // one Scheduling Window and the availability service, exactly as it owns
        // the one detection engine.
        detectionPanel.onCheckAvailability = { [weak self] card, messageTitle in
            self?.workspace.presentSchedulingWindow(card: card, messageTitle: messageTitle)
        }
        detectionPanel.view.identifier = NSUserInterfaceItemIdentifier("org.wps.detection.panel")
        detectionSplitView.addArrangedSubview(paneSurfaceView)
        detectionSplitView.addArrangedSubview(detectionPanel.view)
        // The panel keeps its width as the window resizes; the reading pane
        // absorbs the difference.
        detectionSplitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        detectionSplitView.setHoldingPriority(.defaultHigh, forSubviewAt: 1)
    }

    /// Restores `paneSurfaceView` into the detection split after a full-window
    /// pane borrowed it.
    private func restorePaneSurfaceIntoDetectionSplit() {
        guard detectionPanel != nil, paneSurfaceView.superview !== detectionSplitView else {
            return
        }
        NSLayoutConstraint.deactivate(paneSurfaceConstraints)
        paneSurfaceConstraints.removeAll()
        paneSurfaceView.removeFromSuperview()
        detectionSplitView.insertArrangedSubview(paneSurfaceView, at: 0)
        detectionSplitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        detectionSplitView.setHoldingPriority(.defaultHigh, forSubviewAt: 1)
        hasAppliedInitialDetectionWidth = false
    }

    /// Applies this container's saved panel width — or the 240 pt default the
    /// first time — once the split has a real width to divide. Applying anything
    /// against a width of zero (or one narrower than the panel) is the other way
    /// the reading pane ends up collapsed.
    private func applyInitialDetectionWidthIfNeeded() {
        guard detectionPanel != nil, !hasAppliedInitialDetectionWidth else { return }
        let total = detectionSplitView.bounds.width
        guard total > DetectionPanelView.defaultWidth + 200 else { return }
        hasAppliedInitialDetectionWidth = true
        let saved = savedDetectionPanelWidth ?? DetectionPanelView.defaultWidth
        guard saved >= 1 else {
            // The owner had collapsed the panel; keep it collapsed.
            detectionSplitView.setPosition(total, ofDividerAt: 0)
            return
        }
        let width = min(
            max(saved, DetectionPanelView.minimumWidth),
            max(DetectionPanelView.minimumWidth, total - 200))
        detectionSplitView.setPosition(total - width, ofDividerAt: 0)
    }

    /// Points this window's panel at the object the reading pane is showing.
    /// Detection is fire-and-forget: nothing here delays `show(_:)`, and the
    /// panel exists only for a `.split` pane — a full-window pane (the Light
    /// Table, the Timeline) is untouched (`42 §8.1`).
    private func updateDetectionPanel(for object: WPObject?) {
        guard let detectionPanel, isSplitPaneMode else { return }
        guard let object else {
            detectionPanel.show(.none)
            return
        }
        detectionPanel.show(workspace.detectionTarget(for: object), objectTitle: object.title)
    }

    /// Called only after the workspace has registered this controller by URI,
    /// so the provider's first activity phase cannot race ahead of the window.
    func startInitialLoad() {
        Task {
            await loadContainerPanes()
            await loadContainerCommands()
            reloadContents()
        }
    }

    private func loadContainerPanes() async {
        providerPanes = await workspace.containerPanes(for: container)
        let requested = pendingViewMode ?? currentViewMode
        pendingViewMode = nil
        switchViewMode(to: requested, isOverride: false)
        rebuildContextMenu()
    }

    private var activePaneController: (any ContainerPaneController)? {
        guard case .pane(let id) = currentViewMode else { return nil }
        return paneControllers[id]
    }

    /// The view this window is showing — or is about to show, while a pane
    /// mode waits for `loadContainerPanes`. The open path matches an "Open
    /// As" request against this, raising the window that already shows the
    /// requested view instead of opening a duplicate (`ContainerWindowRouting`).
    var displayedViewMode: ContainerViewMode { pendingViewMode ?? currentViewMode }

    /// Whether the View-menu zoom commands should target the active
    /// full-window pane instead of the icon canvas's discrete size presets.
    var activePaneSupportsZoom: Bool { activePaneController?.supportsZoom == true }

    private func loadContainerCommands() async {
        let commands = await workspace.prefetchObjectCommands(for: [container])
        containerCommands = commands[container.uri] ?? []
        rebuildContextMenu()
    }

    func reloadContents() {
        reloadGeneration += 1
        let generation = reloadGeneration
        Task { await reloadContents(generation: generation) }
    }

    /// Tag membership or suggestion state changed, but this container's
    /// *contents* did not: recompute only the tag maps and repaint.
    ///
    /// This is the difference between a click on a `+ name` pill feeling
    /// instant and feeling slow. The full `reloadContents` re-enumerates
    /// through the provider, and IMAP keeps no cache (ADR-0050), so running it
    /// in every open window re-fetched every open mailbox over the network —
    /// for a change that only ever alters which pills a row draws. Here there
    /// is no provider call at all; `tagColumnData` is a local registry walk.
    func refreshTagPresentation() {
        // Tag data must cover the relation scope's foreign members too — a
        // thread's Sent reply is displayed but is *not* a child of this
        // container, so computing labels for `loadedObjects` alone left its
        // pill permanently blank, even right after the owner tagged it
        // (`38 §18`).
        let subjects = loadedObjects + relationScopeMemberObjects
        guard !subjects.isEmpty else { return }
        let generation = reloadGeneration
        Task {
            do {
                let data = try await workspace.tags.tagColumnData(forDisplayIn: subjects)
                // A full reload started meanwhile owns the window's state now.
                guard generation == reloadGeneration else { return }
                self.tagLabels = data.labels
                self.tagSuggestions = data.suggestions
                self.orderedTagMenuEntries = data.orderedTags
                self.appliedTagRecordIDsByURI = data.appliedRecordIDs
                displayLoadedObjects()
            } catch {
                logger.error(
                    "Could not refresh tags for \(self.container.title, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func reloadContentsNow() async {
        reloadGeneration += 1
        await reloadContents(generation: reloadGeneration)
    }

    private func reloadContents(generation: Int) async {
        do {
            let objects = try await workspace.contents(of: container)
            let templates = await workspace.acceptedTemplates(for: container)
            // Bulk form deliberately: the per-URI one notifies every window,
            // and this loop would then trigger one full re-prefetch + redraw
            // per object. The `prefetchObjectCommands` on the next line is the
            // recompute, and `displayLoadedObjects()` below is the redraw.
            workspace.invalidateObjectCommands(for: objects.map(\.uri))
            let commands = await workspace.prefetchObjectCommands(for: objects)
            let detailsColumns = await workspace.detailsColumns(for: container, children: objects)
            // The active scope's foreign members stay on screen across a
            // reload (the overlay outlives `loadedObjects`), so their tag
            // pills must survive it too (`38 §18`).
            let tagColumnData = try await workspace.tags.tagColumnData(
                forDisplayIn: objects + relationScopeMemberObjects)
            var paneDescriptors: [ObjectURI: [ContainerPaneDescriptor]] = [:]
            for object in objects {
                guard let child = object as? (WPObject & WPContainer) else { continue }
                let descriptors = await workspace.containerPanes(for: child).map(\.descriptor)
                if !descriptors.isEmpty { paneDescriptors[object.uri] = descriptors }
            }
            var displayNames: [String: String] = [:]
            for className in Set(objects.map(\.className)) {
                if let name = await workspace.classManager.displayName(for: className) {
                    displayNames[className] = name
                }
            }
            // The Provider column reads a person-facing name ("IMAP Mail"), which
            // matters most in a heterogeneous listing where several appear.
            var providerNames: [String: String] = [:]
            for providerID in Set(objects.map(\.providerID)) {
                providerNames[providerID] = workspace.providerDisplayName(for: providerID)
            }
            guard generation == reloadGeneration else { return }
            try await workspace.presentation.reconcileAbstractPositions(
                in: container, objects: objects)
            folderState = try await workspace.presentation.refresh(container)
            acceptedTemplates = templates
            // Captured before the swap: an active scope survives a reload, so
            // the only way to notice that its anchor has been trashed, archived
            // or moved away is to compare the two listings (`38 §19`).
            let listedBeforeReload = Set(loadedObjects.map(\.uri))
            loadedObjects = objects
            loadedCommands = commands
            self.tagLabels = tagColumnData.labels
            self.tagSuggestions = tagColumnData.suggestions
            self.orderedTagMenuEntries = tagColumnData.orderedTags
            self.appliedTagRecordIDsByURI = tagColumnData.appliedRecordIDs
            providerDetailsColumns = detailsColumns
            childPaneDescriptors = paneDescriptors
            classDisplayNames = displayNames
            providerDisplayNames = providerNames
            // A group's title carries its member count, and the container object
            // itself is not re-resolved on reload, so the live listing is what
            // keeps the count honest (`30 §3`). A search result group relies on
            // this too, which is what lets resolving one skip a search entirely
            // (`37 §16.7`).
            if let group = container as? WPTagGroup {
                window?.title = "\(group.groupDisplayName) (\(objects.count))"
            } else if let group = container as? WPSearchGroup {
                window?.title = "\(group.groupDisplayName) (\(objects.count))"
            }
            rebuildContextMenu()
            // Before the repaint, so a scope the reload has just invalidated
            // never reaches the views.
            reconcileRelationScopeAfterReload(listedBefore: listedBeforeReload)
            displayLoadedObjects()
        } catch {
            workspace.presentError("Could not refresh \(container.title)", error)
        }
    }

    func setProviderActivity(_ token: ProviderActivityToken, message: String?) {
        if let message {
            guard !endedActivityTokens.contains(token.id) else { return }
            activitySequence += 1
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            activities[token.id] = ActivityState(
                message: trimmed.isEmpty ? "Working…" : trimmed,
                sequence: activitySequence)
        } else {
            activities[token.id] = nil
            endedActivityTokens.insert(token.id)
        }
        updateActivityBar()
    }

    private func updateActivityBar() {
        // A pane that carries the container's activity in a status line of its
        // own (the IMAP Mail View) would otherwise stack the identical
        // "Downloading…" line right below its own bar (`20 §13`).
        let newest = activePaneController?.showsOwnActivityStatus == true
            ? nil : activities.values.max(by: { $0.sequence < $1.sequence })
        guard let current = newest else {
            activitySpinner.stopAnimation(nil)
            activityLabel.stringValue = ""
            activityHeightConstraint.constant = 0
            activityBar.isHidden = true
            contentRootView.layoutSubtreeIfNeeded()
            return
        }
        let suffix = activities.count > 1 ? " (\(activities.count) operations)" : ""
        activityLabel.stringValue = current.message + suffix
        activityBar.isHidden = false
        activityHeightConstraint.constant = 28
        activitySpinner.startAnimation(nil)
        contentRootView.layoutSubtreeIfNeeded()
    }


    private func rebuildContextMenu() {
        let menu = NSMenu()
        if workspace.canOpenParent(of: container) {
            let parent = NSMenuItem(
                title: "Open Parent", action: #selector(openParent(_:)), keyEquivalent: "")
            parent.target = self
            menu.addItem(parent)
            menu.addItem(.separator())
        }
        if !acceptedTemplates.isEmpty {
            let submenu = NSMenu()
            for template in acceptedTemplates {
                let item = NSMenuItem(
                    title: creationMenuTitle(for: template),
                    action: #selector(newFromTemplate(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = template.uri
                submenu.addItem(item)
            }
            let parent = NSMenuItem(title: "New", action: nil, keyEquivalent: "")
            parent.submenu = submenu
            menu.addItem(parent)
            menu.addItem(NSMenuItem.separator())
        }
        let standaloneCommands = containerCommands.filter { !$0.isOpenVariant }
        if !standaloneCommands.isEmpty {
            for command in standaloneCommands {
                let item = NSMenuItem(
                    title: command.title,
                    action: #selector(performContainerCommand(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = ContainerCommandSelection(command)
                item.isEnabled = !workspace.busyCommandObjectURIs.contains(container.uri)
                menu.addItem(item)
            }
            menu.addItem(NSMenuItem.separator())
        }
        let viewSubmenu = NSMenu()
        for mode: ContainerViewMode in [.icon, .details] {
            let item = NSMenuItem(
                title: mode == .details ? "Details View" : "Icon View",
                action: #selector(selectViewMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = currentViewMode == mode ? .on : .off
            viewSubmenu.addItem(item)
        }
        for pane in providerPanes {
            let mode = ContainerViewMode.pane(pane.descriptor.id)
            let item = NSMenuItem(
                title: pane.descriptor.title,
                action: #selector(selectViewMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = currentViewMode == mode ? .on : .off
            viewSubmenu.addItem(item)
        }
        let viewParent = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        viewParent.submenu = viewSubmenu
        menu.addItem(viewParent)
        menu.addItem(NSMenuItem.separator())

        let refreshItem = NSMenuItem(
            title: "Refresh", action: #selector(refresh(_:)), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)
        if container.capabilities.contains(.properties) {
            menu.addItem(NSMenuItem.separator())
            let propertiesItem = NSMenuItem(
                title: "Properties", action: #selector(showContainerProperties(_:)),
                keyEquivalent: "")
            propertiesItem.target = self
            menu.addItem(propertiesItem)
        }
        canvas.menu = menu
        detailsView.menu = menu
        paneDetailsView.menu = menu
    }

    private final class ContainerCommandSelection: NSObject {
        let command: ProviderObjectCommand
        init(_ command: ProviderObjectCommand) { self.command = command }
    }

    private func creationMenuTitle(for template: WPObject) -> String {
        let prefix = "New "
        guard template.title.hasPrefix(prefix), template.title.count > prefix.count else {
            return template.title
        }
        return String(template.title.dropFirst(prefix.count))
    }

    @objc private func newFromTemplate(_ sender: NSMenuItem) {
        guard let uri = sender.representedObject as? ObjectURI else { return }
        createFromTemplate(uri)
    }

    @objc private func performContainerCommand(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? ContainerCommandSelection else { return }
        performCommand(selection.command, on: container)
    }

    @objc func refresh(_ sender: Any?) {
        // A manual refresh should mean what it says, so the active scope's
        // cached members are dropped and re-fetched rather than reused
        // (`38 §6.3`). The scope itself stays: ⌘R is not a request to widen.
        // The anchor is looked for among the *displayed* rows, not just the
        // selected ones: a scope outlives its selection (clicking away inside
        // the window, or a reload that lands with nothing selected), and a ⌘R
        // that silently declined to re-search in those cases is what made
        // Refresh look like it does nothing while scoped (`38 §19`).
        if let scope = relationScope,
            let anchor = (paneDetailsView.selectedObjects + objectsInRelationScope())
                .first(where: { $0.uri == scope.anchorURI })
        {
            relationMembers[scope.key] = nil
            relationScopeGeneration += 1
            startRelationSearch(for: scope, anchor: anchor)
        }
        // An Analysis holds its finished listing so the final publish cannot
        // restart the run and so reopening is instant (`54 §8.3`); ⌘R is the
        // gesture that says "run it again", and it is the only signal that
        // distinguishes a manual refresh from an ordinary reload.
        workspace.prepareManualRefresh(of: container)
        Task {
            do {
                try await workspace.refreshShadowResolutions(in: container)
                await reloadContentsNow()
            } catch {
                workspace.presentError("Could not refresh \(container.title)", error)
            }
        }
    }

    @objc func openParent(_ sender: Any?) {
        Task {
            do { try await workspace.openParent(of: container) }
            catch { workspace.presentError("Could not open parent", error) }
        }
    }

    var canOpenParent: Bool { workspace.canOpenParent(of: container) }

    @objc func showProperties(_ sender: Any?) {
        let selected = selectedObjectsForCurrentMode()
        if selected.isEmpty {
            showContainerProperties(sender)
        } else {
            for object in selected where object.capabilities.contains(.properties) {
                workspace.openNotebook(for: object)
            }
        }
    }

    @objc private func showContainerProperties(_ sender: Any?) {
        workspace.openNotebook(for: container)
    }

    @objc func zoomLarger(_ sender: Any?) {
        if let controller = activePaneController, controller.supportsZoom {
            controller.zoomIn()
            persistPaneZoom(controller)
            return
        }
        guard let size = Self.iconSizes.first(where: { $0 > folderState.iconSize }) else {
            return
        }
        setIconSize(size)
    }

    @objc func zoomSmaller(_ sender: Any?) {
        if let controller = activePaneController, controller.supportsZoom {
            controller.zoomOut()
            persistPaneZoom(controller)
            return
        }
        guard let size = Self.iconSizes.last(where: { $0 < folderState.iconSize }) else {
            return
        }
        setIconSize(size)
    }

    @objc func zoomActualSize(_ sender: Any?) {
        guard let controller = activePaneController, controller.supportsZoom else { return }
        controller.actualSize()
        persistPaneZoom(controller)
    }

    private func persistPaneZoom(_ controller: any ContainerPaneController) {
        guard case .pane(let id) = currentViewMode else { return }
        workspace.presentation.setPaneZoomLevel(controller.zoomLevel, for: container, paneID: id)
    }

    private func setIconSize(_ size: Int) {
        folderState.iconSize = size
        saveFolderState()
        displayLoadedObjects()
    }

    /// Switches this window's displayed view, preserving the current
    /// selection across the swap. `isOverride` marks the switch as an "Open
    /// As"/empty-area View-menu choice, which sticks for this window's
    /// lifetime and is immune to a later Default-view change elsewhere
    /// (`15-details-view.md §9`).
    func switchViewMode(to mode: ContainerViewMode, isOverride: Bool) {
        if isOverride { hasViewModeOverride = true }
        if case .pane(let id) = mode,
           !providerPanes.contains(where: { $0.descriptor.id == id }) {
            pendingViewMode = mode
            return
        }
        if mode == currentViewMode {
            if case .pane(let id) = mode, paneControllers[id] == nil {
                // The initial pane mode is resolved before its lazy controller
                // exists, so it still needs one configuration pass.
            } else {
                return
            }
        }

        let selection = Set(selectedObjectsForCurrentMode().map(\.uri))
        // Automatic scoping belongs to the split pane, so a switch away from it
        // must not leave a silently reduced listing behind in a view that has
        // no scope bar to explain itself — and the icon canvas must never lay
        // out foreign objects (`38 §9.4`). No suppression: this is not the
        // owner dismissing a scope, so the next selection may scope freely.
        clearRelationScope(suppressingKey: false)
        currentViewMode = mode
        configureVisibleMode()
        // Entering or leaving a pane that reports its own activity changes
        // whether the shell's bar belongs on screen, in-flight work and all.
        updateActivityBar()
        displayLoadedObjects()
        selectURIsForCurrentMode(selection)
        if case .pane = mode {
            window?.makeFirstResponder(paneDetailsView)
        } else {
            window?.makeFirstResponder(mode == .details ? detailsView : canvas)
        }
        rebuildContextMenu()
    }

    private func selectedObjectsForCurrentMode() -> [WPObject] {
        switch currentViewMode {
        case .icon: return canvas.selectedObjects
        case .details: return detailsView.selectedObjects
        case .pane(let id):
            guard let pane = providerPanes.first(where: { $0.descriptor.id == id }) else { return [] }
            switch pane.descriptor.presentation {
            case .split: return paneDetailsView.selectedObjects
            case .fullWindow: return paneControllers[id]?.selectedObjects ?? []
            }
        }
    }

    private func selectURIsForCurrentMode(_ uris: Set<ObjectURI>) {
        switch currentViewMode {
        case .icon: canvas.selectURIs(uris)
        case .details: detailsView.selectURIs(uris)
        case .pane(let id):
            guard let pane = providerPanes.first(where: { $0.descriptor.id == id }) else { return }
            switch pane.descriptor.presentation {
            case .split:
                paneDetailsView.selectURIs(uris)
                updatePaneShow()
            case .fullWindow: paneControllers[id]?.selectURIs(uris)
            }
        }
    }

    private func configureVisibleMode() {
        scrollView.isHidden = currentViewMode != .icon
        detailsView.isHidden = currentViewMode != .details
        paneSplitView.isHidden = true
        // Hidden only while `contentHostView` hosts it directly (the leftover of
        // a full-window pane). Inside the detection split, an `isHidden`
        // arranged subview is a *collapsed* one, and the reading pane would come
        // back from Icon view at zero width.
        paneSurfaceView.isHidden = paneSurfaceView.superview === contentHostView
        guard case .pane(let id) = currentViewMode,
              let pane = providerPanes.first(where: { $0.descriptor.id == id })
        else { return }

        let controller: any ContainerPaneController
        if let existing = paneControllers[id] {
            controller = existing
        } else {
            controller = pane.makeController()
            paneControllers[id] = controller
            if controller.supportsZoom,
               let level = workspace.presentation.paneZoomLevel(for: container, paneID: id)
            {
                controller.setZoomLevel(level)
            }
            controller.view.translatesAutoresizingMaskIntoConstraints = false
            paneSurfaceView.addSubview(controller.view)
            NSLayoutConstraint.activate([
                controller.view.topAnchor.constraint(equalTo: paneSurfaceView.topAnchor),
                controller.view.leadingAnchor.constraint(equalTo: paneSurfaceView.leadingAnchor),
                controller.view.trailingAnchor.constraint(equalTo: paneSurfaceView.trailingAnchor),
                controller.view.bottomAnchor.constraint(equalTo: paneSurfaceView.bottomAnchor),
            ])
        }
        for (paneID, other) in paneControllers { other.view.isHidden = paneID != id }
        controller.view.isHidden = false
        paneSurfaceView.isHidden = false

        switch pane.descriptor.presentation {
        case .split:
            restorePaneSurfaceIntoDetectionSplit()
            if paneSurfaceHost.superview !== paneSplitView {
                NSLayoutConstraint.deactivate(paneSurfaceConstraints)
                paneSurfaceConstraints.removeAll()
                paneSurfaceHost.removeFromSuperview()
                paneSplitView.addArrangedSubview(paneSurfaceHost)
            }
            paneSurfaceHost.isHidden = false
            detectionPanel?.view.isHidden = false
            paneSplitView.isHidden = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.paneSplitView.bounds.height > 0 else { return }
                self.paneSplitView.setPosition(
                    self.paneSplitView.bounds.height * 0.52,
                    ofDividerAt: 0)
                self.applyInitialDetectionWidthIfNeeded()
            }
        case .fullWindow:
            if paneSurfaceView.superview !== contentHostView {
                // Only the surface view moves; the panel and its split stay
                // behind in the (hidden) pane split, ready for the way back.
                // Whichever split currently arranges it has to let go first —
                // `paneSplitView` in a window with no panel, the detection split
                // otherwise.
                if let split = paneSurfaceView.superview as? NSSplitView {
                    split.removeArrangedSubview(paneSurfaceView)
                }
                paneSurfaceView.removeFromSuperview()
                // NSSplitView turns `translatesAutoresizingMaskIntoConstraints`
                // back ON for views it arranges. Left on, the view re-enters
                // Auto Layout pinned to its last split frame — 0×0 in a fresh
                // window whose hidden split never laid out — and those required
                // autoresizing constraints fight the edge pins below until
                // AppKit breaks the window's own height chain: the window
                // collapses to its title bar (`33 §20.8`, ADR-0138).
                paneSurfaceView.translatesAutoresizingMaskIntoConstraints = false
                contentHostView.addSubview(paneSurfaceView)
                paneSurfaceConstraints = [
                    paneSurfaceView.topAnchor.constraint(equalTo: contentHostView.topAnchor),
                    paneSurfaceView.leadingAnchor.constraint(equalTo: contentHostView.leadingAnchor),
                    paneSurfaceView.trailingAnchor.constraint(equalTo: contentHostView.trailingAnchor),
                    paneSurfaceView.bottomAnchor.constraint(equalTo: contentHostView.bottomAnchor),
                ]
                NSLayoutConstraint.activate(paneSurfaceConstraints)
            }
        }
    }

    @objc private func selectViewMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let mode = ContainerViewMode(rawValue: raw)
        else { return }
        switchViewMode(to: mode, isOverride: true)
    }

    func openObject(_ object: WPObject) {
        Task {
            do { try await workspace.open(object) }
            catch { workspace.presentError("Could not open \(object.title)", error) }
        }
    }

    func openObjectAs(_ object: WPObject, mode: ContainerViewMode) {
        Task {
            do { try await workspace.open(object, as: mode) }
            catch { workspace.presentError("Could not open \(object.title)", error) }
        }
    }

    func containerPaneDescriptors(for object: WPObject) -> [ContainerPaneDescriptor] {
        childPaneDescriptors[object.uri] ?? []
    }

    func performCommand(_ command: ProviderObjectCommand, on object: WPObject) {
        Task { await workspace.performCommand(command, on: object) }
    }

    func summarizeObject(_ object: WPObject) {
        Task { await workspace.summarize(object) }
    }

    func showProperties(for object: WPObject) {
        Task {
            do {
                workspace.openNotebook(for: try await workspace.resolvedShadowTarget(for: object))
            } catch {
                workspace.presentError("Could not open properties", error)
            }
        }
    }

    func setTagColor(_ color: WPSColor?, for tag: WPTag) {
        Task {
            do { try await workspace.setTagColor(color, on: tag) }
            catch { workspace.presentError("Could not set the color of \(tag.title)", error) }
        }
    }

    /// "Other…": the shared colour panel, instant-apply like every V2 page.
    /// `NSColorPanel` does not retain its target, so the reference is dropped
    /// when this window closes (`windowWillClose`) as well as when another
    /// window claims the panel.
    func chooseTagColor(for tag: WPTag) {
        colorPanelTag = tag
        Self.colorPanelOwner = self
        let panel = NSColorPanel.shared
        panel.setTarget(self)
        panel.setAction(#selector(tagColorPanelChanged(_:)))
        panel.isContinuous = true
        panel.color = (tag.payload.color ?? WPSTagPalette.base).nsColor
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func tagColorPanelChanged(_ sender: NSColorPanel) {
        guard let tag = colorPanelTag, let picked = WPSColor(nsColor: sender.color) else { return }
        // A very dark or very washed-out pick would collapse the two-tone glyph,
        // so it is clamped into the range where it still reads — silently, and
        // before the write, so the stored value is the one being shown
        // (`31 §11`).
        setTagColor(WPSTagPalette.clamped(picked), for: tag)
    }

    /// `NSColorPanel` exposes no target getter, so the last window to claim it
    /// is tracked here; a window that has since lost the panel must not clear
    /// the new owner's target on its way out.
    private static weak var colorPanelOwner: ContainerWindowController?

    private func releaseColorPanel() {
        colorPanelTag = nil
        guard Self.colorPanelOwner === self else { return }
        Self.colorPanelOwner = nil
        NSColorPanel.shared.setTarget(nil)
        NSColorPanel.shared.setAction(nil)
    }

    /// A container window opened or closed elsewhere; invalidate only the
    /// matching child icon instead of re-enumerating this folder.
    func openStateChanged(for uri: ObjectURI, isOpen: Bool) {
        canvas.refreshOpenState(for: uri, isOpen: isOpen)
        detailsView.refreshOpenState(for: uri, isOpen: isOpen)
    }

    func commandStateChanged(for uri: ObjectURI) {
        if uri == container.uri {
            Task { await loadContainerCommands() }
            return
        }
        guard loadedObjects.contains(where: { $0.uri == uri }) else { return }
        Task {
            loadedCommands = await workspace.prefetchObjectCommands(for: loadedObjects)
            displayLoadedObjects()
        }
    }

    func positionsDidChange(_ positions: [(WPObject, CGPoint)]) {
        folderState.sortKey = ObjectSortRules.manualKey
        Task {
            do {
                _ = try await workspace.presentation.update(container) {
                    $0.sortKey = ObjectSortRules.manualKey
                }
                try await workspace.presentation.recordPositions(
                    positions, in: container)
            } catch {
                workspace.presentError("Could not save icon positions", error)
            }
        }
    }

    func dragImage(for template: WPObject, size: CGFloat) async -> NSImage? {
        await workspace.templateProductIcon(for: template, size: size)
    }

    func icon(for object: WPObject, size: CGFloat, isOpen: Bool) async -> NSImage? {
        await workspace.icon(for: object, size: size, isOpen: isOpen)
    }

    func createShadow(of object: WPObject) {
        Task {
            do {
                guard let creation = try await workspace.createShadowInteractively(
                    of: object, currentContainer: container)
                else { return }
                do {
                    try await workspace.placeInteractiveShadowCreation(creation)
                } catch {
                    workspace.presentError(
                        "The shadow was created, but its icon position could not be saved",
                        error)
                }
            }
            catch { workspace.presentError("Could not create a shadow", error) }
        }
    }

    func removeShadow(_ shadow: WPShadow) {
        let removingTag = isTagContainer
        let alert = NSAlert()
        alert.messageText = "Remove \(shadow.title)?"
        alert.informativeText = removingTag
            ? "The tagged object will not be changed."
            : "The original object will not be changed."
        alert.addButton(withTitle: removingTag ? "Remove Tag" : "Remove Shadow")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do { try await workspace.shadows.remove(shadow) }
            catch { workspace.presentError("Could not remove shadow", error) }
            await reloadContentsNow()
        }
    }

    func deleteObject(_ object: WPObject) {
        let alert = NSAlert()
        alert.messageText = "Delete \(object.title)?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do { try await workspace.delete(object) }
            catch { workspace.presentError("Could not delete \(object.title)", error) }
            await reloadContentsNow()
        }
    }

    func dropProposal(for uri: ObjectURI, createShadow: Bool) async -> DropOperation {
        await workspace.dropProposal(
            sourceURI: uri, createShadow: createShadow, into: container)
    }

    func performDrop(of uris: [ObjectURI], createShadow: Bool, at position: CGPoint?) {
        createFromObjectDrag(uris, createShadow: createShadow, at: position)
    }

    func filePromise(for object: WPObject) -> WPSFilePromise? {
        workspace.filePromise(for: object)
    }

    var acceptsFilePromises: Bool { container is WPFileSystem }

    func receiveFilePromises(_ receivers: [NSFilePromiseReceiver]) {
        guard let folder = container as? WPFileSystem, !receivers.isEmpty else { return }
        let reader = WPSFilePromisePasteboard.receiverCallback { [weak self] message in
            guard let self else { return }
            if let message {
                self.workspace.presentError(
                    "Could not copy the promised file",
                    ProviderError.operationFailed(message))
            } else {
                self.reloadContents()
            }
        }
        for receiver in receivers {
            receiver.receivePromisedFiles(
                atDestination: folder.fileURL, options: [:],
                operationQueue: filePromiseReceiveQueue, reader: reader)
        }
    }

    func dropProposal(
        forExternal candidates: [ExternalDropContent], onto targetURI: ObjectURI?
    ) async -> ExternalDropProposal? {
        await workspace.dropProposal(
            forExternal: candidates, onto: targetURI, in: container)
    }

    func performDrop(
        ofExternal candidates: [ExternalDropContent], onto targetURI: ObjectURI?, at position: CGPoint?
    ) {
        Task {
            let created: WPObject?
            do {
                created = try await workspace.performDrop(
                    ofExternal: candidates, onto: targetURI, in: container)
            } catch {
                workspace.presentError("Could not accept the dropped content", error)
                return
            }
            guard let created else {
                // Item-targeted drops mutate the target in place; there is no
                // new object to place or rename, just a refresh.
                reloadContents()
                return
            }
            await placeAndFocusCreatedObject(
                created, at: position, startRename: !isTagContainer)
        }
    }

    private func createFromTemplate(_ uri: ObjectURI) {
        createFromObjectDrag([uri], createShadow: false, at: nil)
    }

    private func createFromObjectDrag(
        _ uris: [ObjectURI], createShadow: Bool, at position: CGPoint?
    ) {
        guard !uris.isEmpty else { return }
        Task {
            let outcome: ObjectDropOutcome
            do {
                outcome = try await workspace.performDrop(
                    sourceURIs: uris, createShadow: createShadow, into: container)
            } catch {
                workspace.presentError("Could not complete the drop", error)
                return
            }
            guard !outcome.objects.isEmpty else { return }

            // Tagging places and focuses the new member shadows but must not
            // start an inline rename on them (`27 §8`) — in a tag window or in
            // one of its by-type group windows (`30 §6`). A multi-object drop
            // never renames either: there is no single object to name. Nor does
            // a **move**: relocating an object into this folder places it, but
            // it kept the name it already had, so popping an editor on it was
            // the reported "it lands in rename state" wart (ADR-0171).
            await placeAndFocusCreatedObjects(
                outcome.objects, at: position,
                startRename: !isTagContainer && outcome.isSingleCreation)
        }
    }

    /// Snaps a newly created object into an available spatial slot near
    /// `position` (or the first free slot when `position` is nil, e.g. a
    /// non-spatial-origin creation), records that position, reloads, and
    /// starts inline rename. Shared by template tear-off/shadow creation
    /// (`createFromObjectDrag`) and external-content creation (a dropped
    /// link becoming a `WPUrl`, `17-url.md §12`).
    private func placeAndFocusCreatedObject(
        _ created: WPObject, at position: CGPoint?, startRename: Bool = true
    ) async {
        await placeAndFocusCreatedObjects([created], at: position, startRename: startRename)
    }

    /// The batch form: one presentation update, one `recordPositions` write and
    /// one reload for the whole drop, however many objects it created. Doing
    /// this per object made an N-message tag drop cost N full re-enumerations
    /// of every open window — the shape of the ADR-0096 beachball.
    ///
    /// Each object is snapped in turn, excluding itself but seeing the ones
    /// already placed, so a multi-object drop fills consecutive free slots
    /// instead of stacking every icon on one.
    private func placeAndFocusCreatedObjects(
        _ created: [WPObject], at position: CGPoint?, startRename: Bool = true
    ) async {
        guard !created.isEmpty else { return }
        do {
            var placed: [(WPObject, CGPoint)] = []
            for object in created {
                let reserved = placed.map(\.1)
                let snapped = position.map {
                    canvas.availableGridOrigin(
                        near: $0, excluding: object.uri, alsoOccupying: reserved)
                } ?? canvas.firstAvailableGridOrigin(
                    excluding: object.uri, alsoOccupying: reserved)
                placed.append((object, snapped))
            }
            folderState.sortKey = ObjectSortRules.manualKey
            _ = try await workspace.presentation.update(container) {
                $0.sortKey = ObjectSortRules.manualKey
            }
            try await workspace.presentation.recordPositions(placed, in: container)
            await reloadContentsNow()
            focusCreatedObjects(created, startRename: startRename)
        } catch {
            await reloadContentsNow()
            focusCreatedObjects(created, startRename: false)
            workspace.presentError(
                created.count == 1
                    ? "The drop succeeded, but its icon position could not be saved"
                    : "The drop succeeded, but the icon positions could not be saved",
                error)
        }
    }

    /// Records the intent to select the just-created/dropped objects — and to
    /// start inline rename on a single renameable one — then applies it as soon
    /// as the views actually hold those rows.
    ///
    /// The deferral is not defensive padding. Creating an **abstract** object
    /// (a tag, a Search Folder, LLM Settings) fires
    /// `WPAbstractObjectService`'s change observer, and
    /// `WorkspaceController.abstractObjectChanged` answers it by calling
    /// `reloadContents()` on this very window. That reload bumps
    /// `reloadGeneration` *while* the creating path's own `reloadContentsNow()`
    /// is still awaiting, so the creating reload loses its
    /// `guard generation == reloadGeneration` race and returns before
    /// `displayLoadedObjects()`. Focusing immediately therefore looked for a
    /// row that no view had been given yet: the new tag appeared a moment later
    /// with no editor on it — the "New Tag doesn't open in edit mode" symptom.
    /// Filesystem creations (New Folder) never notified, which is why only
    /// abstracts were affected.
    ///
    /// Rename only ever applies to a single created object; the caller enforces
    /// that.
    private func focusCreatedObjects(_ objects: [WPObject], startRename: Bool) {
        guard let first = objects.first else { return }
        let uris = Set(objects.map(\.uri))
        let canRename = startRename && objects.count == 1
            && first.capabilities.contains(.rename)
        pendingFocus = (uris, canRename ? first.uri : nil)
        applyPendingFocus()
    }

    /// Applies a pending focus request in whichever view is currently showing —
    /// the icon canvas and Details view stay behaviorally equivalent (`15 §5`).
    /// Called once per `displayLoadedObjects`, so the request survives however
    /// many reloads the creation triggered.
    private func applyPendingFocus() {
        guard let pending = pendingFocus else { return }
        // A rename needs its own row present; a plain selection settles for
        // whichever of the dropped objects this window is showing (a find
        // filter may legitimately be hiding the rest).
        let renameReady = pending.renameURI.map(displayedObjectURIs.contains) ?? true
        guard renameReady, !pending.uris.isDisjoint(with: displayedObjectURIs) else { return }
        pendingFocus = nil
        let uris = pending.uris
        let renameURI = pending.renameURI
        if currentViewMode == .details {
            detailsView.selectURIs(uris)
            if let renameURI { detailsView.beginLabelEdit(for: renameURI) }
        } else if case .pane(let id) = currentViewMode,
                  let providerPane = providerPanes.first(where: { $0.descriptor.id == id }),
                  case .split = providerPane.descriptor.presentation {
            paneDetailsView.selectURIs(uris)
            if let renameURI { paneDetailsView.beginLabelEdit(for: renameURI) }
        } else if currentViewMode == .icon {
            canvas.selectURIs(uris)
            if let renameURI { canvas.beginLabelEdit(for: renameURI) }
        } else {
            activePaneController?.selectURIs(uris)
        }
    }

    /// Places a known new shadow in this open destination without changing its
    /// sort mode. In sorted modes the point remains a dormant Manual hint.
    func placeCreatedShadow(_ shadow: WPShadow) async throws {
        let position = canvas.firstAvailableGridOrigin(excluding: shadow.uri)
        do {
            try await workspace.presentation.recordPositions(
                [(shadow, position)], in: container)
        } catch {
            await reloadContentsNow()
            focusCreatedObjects([shadow], startRename: false)
            throw error
        }
        await reloadContentsNow()
        focusCreatedObjects([shadow], startRename: false)
    }

    func renameObject(_ object: WPObject, to newName: String) {
        Task {
            do {
                let renamed = try await workspace.rename(object, to: newName)
                try await workspace.presentation.transferNativePosition(
                    from: object, to: renamed, in: container)
            } catch {
                workspace.presentError("Could not rename \(object.title)", error)
            }
            await reloadContentsNow()
        }
    }

    func detailsSplitPositionChanged(_ splitX: CGFloat) {
        Task {
            do {
                _ = try await workspace.presentation.update(container) { settings in
                    var details = settings.details ?? DetailsViewEA()
                    details.splitX = Double(splitX)
                    settings.details = details
                }
                folderState = workspace.folderSettings(for: container)
            } catch {
                logger.error(
                    "Could not persist the Details-view divider position: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    var tagMenuEntries: [WPTagMenuEntry] { orderedTagMenuEntries }

    /// A shadow row answers for its target as well as for itself: the walk keys
    /// membership under both URIs (`32 §5`), and only the shadow's own URI is
    /// certain to be present, so try it first.
    func appliedTagRecordIDs(for object: WPObject) -> Set<String> {
        if let applied = appliedTagRecordIDsByURI[object.uri] { return applied }
        if let target = (object as? WPShadow)?.target {
            return appliedTagRecordIDsByURI[target.uri] ?? []
        }
        return []
    }

    /// The Tag submenu's write path. The whole batch is one workspace call so
    /// the membership refresh fires once, and the coarse post-mutation reload it
    /// ends with is what repaints this window's pills and checkmarks — no local
    /// bookkeeping here that could drift from the store (`27 §16`).
    func setTag(recordID: String, on objects: [WPObject], apply: Bool) {
        Task { await workspace.setTag(recordID: recordID, on: objects, apply: apply) }
    }

    /// Applying a suggestion goes through the ordinary tag path, so the
    /// `lastUsedAt` bump, idempotence, and the post-mutation coarse reload that
    /// repaints every open window are all inherited (`32 §6`). The pill turns
    /// solid on that reload; the tag's own window gains the member.
    func applySuggestedTag(recordID: String, to object: WPObject) {
        Task {
            do {
                guard let tag = try await workspace.tags.tag(withRecordID: recordID) else { return }
                _ = try await workspace.applyTag(tag, to: object)
            } catch {
                workspace.presentError("Could not apply the tag", error)
            }
        }
    }

    func dismissSuggestedTag(recordID: String, for object: WPObject) {
        Task {
            do {
                guard let tag = try await workspace.tags.tag(withRecordID: recordID) else { return }
                try await workspace.tags.dismissSuggestion(of: tag, for: object)
                workspace.reloadOpenContainers()
            } catch {
                workspace.presentError("Could not dismiss the suggestion", error)
            }
        }
    }

    func tagsColumnVisibilityChanged(_ visible: Bool) {
        Task {
            do {
                _ = try await workspace.presentation.update(container) { settings in
                    var details = settings.details ?? DetailsViewEA()
                    details.suppressTagsAutoReveal = visible ? nil : true
                    settings.details = details
                }
                folderState = workspace.folderSettings(for: container)
            } catch {
                logger.error(
                    "Could not persist the Tags-column suggestion opt-out: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func detailsColumnsChanged(left: [DetailsViewEA.Column], right: [DetailsViewEA.Column]) {
        Task {
            do {
                _ = try await workspace.presentation.update(container) { settings in
                    var details = settings.details ?? DetailsViewEA()
                    details.left = left
                    details.right = right
                    settings.details = details
                }
                folderState = workspace.folderSettings(for: container)
            } catch {
                logger.error(
                    "Could not persist the Details-view column layout: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func detailsSortChanged(_ criteria: [DetailsViewEA.SortCriterion]) {
        Task {
            do {
                _ = try await workspace.presentation.update(container) { settings in
                    var details = settings.details ?? DetailsViewEA()
                    details.setSortCriteria(criteria)
                    settings.details = details
                }
                folderState = workspace.folderSettings(for: container)
            } catch {
                logger.error(
                    "Could not persist the Details-view sort: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func windowDidMove(_ notification: Notification) { persistWindowFrame() }
    func windowDidResize(_ notification: Notification) { persistWindowFrame() }

    private func persistWindowFrame() {
        guard let frame = window?.frame else { return }
        folderState.windowFrame = EARect(frame)
        saveFolderState()
    }

    private func saveFolderState() {
        let state = folderState
        Task {
            do {
                _ = try await workspace.presentation.update(container) { current in
                    // This window owns every field *except* the notebook frame,
                    // which the object's properties notebook writes on its own
                    // moves (`09 §12`). Replacing the whole struct with this
                    // window's copy would silently discard a notebook frame
                    // saved since the copy was taken.
                    let notebookFrame = current.notebookFrame
                    current = state
                    current.notebookFrame = notebookFrame
                }
            } catch {
                logger.error("Could not persist folder metadata: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Re-reads the shared folder EA after a notebook page writes it, then
    /// updates this open window without asking the provider to enumerate again.
    func applyPersistedFolderSettings() {
        Task {
            folderState = (try? await workspace.presentation.refresh(container)) ?? folderState
            // The View page's Default-view radio applies live to this window,
            // unless "Open As"/the empty-area View submenu already overrode it
            // for this window's lifetime (`15 §9`).
            if !hasViewModeOverride {
                let resolved = workspace.resolvedViewMode(for: container)
                if resolved != currentViewMode {
                    switchViewMode(to: resolved, isOverride: false)
                }
            }
            displayLoadedObjects()
        }
    }

    /// Whether this window lists other providers' live objects rather than its
    /// own children — a Search Folder or one of its result groups (`37 §16.5`).
    /// The Details view's universal-column and default-sort defaults are
    /// container-aware on exactly this (`48 §6`), the same marker the shell
    /// already branches on to ask providers for their columns here.
    private var isLiveResultContainer: Bool { container is any WPLiveResultContainer }

    /// This container's effective order (`53 §5`): the persisted key when there
    /// is one, else the class's declared `defaultSort` column, else manual.
    /// Reads `providerDetailsColumns`, which every reload already loads for the
    /// Details view — in icon view too — so this costs no extra fetch.
    private var resolvedSort: ObjectSortRules.ResolvedSort {
        ObjectSortRules.resolve(
            sortKey: folderState.sortKey,
            ascending: folderState.sortAscending,
            columns: providerDetailsColumns,
            isLiveResultContainer: isLiveResultContainer)
    }

    private func displayLoadedObjects() {
        // The one place all four surfaces are fed, and therefore the one place
        // the find filter has to be applied: no view — and no provider — knows
        // a filter exists (`36 §4`). The relation scope reduces one step
        // earlier, so ⌘F narrows *within* the thread and its `N of M` reads
        // against the thread rather than the folder (`38 §5`).
        let scopedObjects = objectsInRelationScope()
        let isFiltering = findFilter.map { !$0.isInert } ?? false
        let visibleObjects = isFiltering ? scopedObjects.filter(matchesFindFilter) : scopedObjects
        if !findBar.isHidden {
            findBar.setCount(matching: visibleObjects.count, of: scopedObjects.count)
        }
        updateRelationScopeCount(scoped: scopedObjects)

        // The container's order is now a projection of its class's details
        // columns (`53 §7`), so an IMAP mailbox opens newest-first from IMAP's
        // own `defaultSort` declaration with nothing configured and no
        // IMAP-specific code here. `.manual` keeps the historical path: the
        // listing untouched and saved icon positions honoured.
        let resolvedSort = resolvedSort
        let objects: [WPObject]
        switch resolvedSort {
        case .manual:
            objects = visibleObjects
        case .key(let key):
            objects = ObjectSortRules.ordered(visibleObjects, by: key)
        }
        // While filtered the canvas is fed no saved positions at all, so
        // `IconGridLayout.flow` packs the survivors row-major from the top
        // left. Nothing is written: `folderState.sortKey` and the stored
        // positions are untouched and come back when the filter clears
        // (`36 §4`). A relation scope is a reduced listing for the same
        // purposes — and can additionally contain objects that are not children
        // of this container at all, which must never be given saved positions.
        let isReduced = isFiltering || relationScope != nil
        let positions = resolvedSort == .manual && !isReduced
            ? workspace.presentation.positions(in: container, for: objects)
            : [:]
        canvas.isTemporaryLayout = isReduced
        canvas.setObjects(
            objects,
            iconSize: CGFloat(folderState.iconSize),
            manualPositions: positions,
            openObjectURIs: workspace.openContainerURIs,
            objectCommands: loadedCommands,
            summarizableObjects: workspace.summarizableObjectURIs,
            busyCommandObjects: workspace.busyCommandObjectURIs)
        detailsView.setObjects(
            visibleObjects,
            providerColumns: providerDetailsColumns,
            openObjectURIs: workspace.openContainerURIs,
            details: folderState.details,
            revealColumnID: relationScope?.contextColumnID,
            isLiveResultContainer: isLiveResultContainer,
            classDisplayNames: classDisplayNames,
            providerDisplayNames: providerDisplayNames,
            tagLabels: tagLabels,
            tagSuggestions: tagSuggestions,
            objectCommands: loadedCommands,
            summarizableObjects: workspace.summarizableObjectURIs,
            busyCommandObjects: workspace.busyCommandObjectURIs)
        paneDetailsView.setObjects(
            visibleObjects,
            providerColumns: providerDetailsColumns,
            openObjectURIs: workspace.openContainerURIs,
            details: folderState.details,
            revealColumnID: relationScope?.contextColumnID,
            isLiveResultContainer: isLiveResultContainer,
            classDisplayNames: classDisplayNames,
            providerDisplayNames: providerDisplayNames,
            tagLabels: tagLabels,
            tagSuggestions: tagSuggestions,
            objectCommands: loadedCommands,
            summarizableObjects: workspace.summarizableObjectURIs,
            busyCommandObjects: workspace.busyCommandObjectURIs)
        if let pane = activePaneController {
            // A full-window pane (the Galerie Light Table) reduces through the
            // `setObjects` it already implements — no provider change (`36 §4`).
            pane.setObjects(visibleObjects)
            updatePaneShow()
        }
        displayedObjectURIs = Set(visibleObjects.map(\.uri))
        applyPendingFocus()
    }

    /// The single feed into a split pane's `show(_:)` (`34 §6`).
    ///
    /// In a mailbox window the selected row *is* the provider's own object and
    /// goes straight through. In a tag group window every row is a `WPShadow`
    /// of one, and providers never see `WPShadowService`, so the shell resolves
    /// the target here. `shadow.target` is usually already populated (a group
    /// listing enqueues its members for background resolution, `30 §4`), so the
    /// common path stays synchronous; a cold shadow falls back to one
    /// interactive resolve behind a placeholder.
    private func updatePaneShow() {
        guard let controller = activePaneController else { return }
        let selection = paneDetailsView.selectedObjects
        paneShowGeneration += 1
        switch ContainerPaneRouting.showPlan(for: selection) {
        case .placeholder:
            controller.show(nil)
            updateDetectionPanel(for: nil)
        case .direct:
            let object = selection[0]
            let target = (object as? WPShadow)?.target ?? object
            controller.show(target)
            // The detection panel is fed the same resolved target the reading
            // pane gets, from all three arms, so a tag-group Mail View detects
            // on the real message (`42 §8.3`).
            updateDetectionPanel(for: target)
        case .resolve:
            guard let shadow = selection[0] as? WPShadow else { return }
            let generation = paneShowGeneration
            controller.show(nil)
            updateDetectionPanel(for: nil)
            Task { [weak self] in
                guard let workspace = self?.workspace else { return }
                let target = await workspace.shadows.resolveTarget(of: shadow)
                guard let self,
                    ContainerPaneRouting.resolutionIsCurrent(
                        startedGeneration: generation,
                        currentGeneration: self.paneShowGeneration,
                        shadowURI: shadow.uri,
                        selection: self.paneDetailsView.selectedObjects),
                    let controller = self.activePaneController
                else { return }
                // A failed live resolve (server down, tunnel closed) yields nil
                // and simply leaves the placeholder; `resolveTarget` does not
                // staleify the shadow, so browsing never marks a tagged object
                // gone (plan 29 / ADR-0084).
                if let target {
                    controller.show(target)
                    self.updateDetectionPanel(for: target)
                }
            }
        }
    }

    // MARK: - Relation scope (`38-thread-scope-in-mail-view.md`)

    /// Automatic scoping is a **split-pane** behavior only (owner decision
    /// `38 §14.6`): there, selecting a row already means "show this below", so
    /// narrowing follows naturally. In Icon view or a plain Details window a
    /// single click is ordinary browsing and must not hide most of the listing.
    private var isSplitPaneMode: Bool {
        guard case .pane(let id) = currentViewMode,
            let pane = providerPanes.first(where: { $0.descriptor.id == id }),
            case .split = pane.descriptor.presentation
        else { return false }
        return true
    }

    /// The active scope's foreign members — objects on screen that are not
    /// children of this container, and therefore invisible to every
    /// `loadedObjects`-shaped computation unless explicitly included.
    private var relationScopeMemberObjects: [WPObject] {
        relationScope.flatMap { relationMembers[$0.key] } ?? []
    }

    /// The rows the window may show: everything, or one relation's members —
    /// this container's own matching rows plus the ones fetched from elsewhere.
    private func objectsInRelationScope() -> [WPObject] {
        guard let scope = relationScope else { return loadedObjects }
        let local = loadedObjects.filter { matchesRelationScope($0, scope: scope) }
        let foreign = (relationMembers[scope.key] ?? []).filter {
            matchesRelationScope($0, scope: scope)
        }
        return RelationScoping.union(local: local, foreign: foreign) { $0.uri }
    }

    /// Resolved exactly as a Details cell resolves it, so a shadow answers for
    /// its target and an `internalOnly` key column works without ever being
    /// rendered — the same lookup `matchesFindFilter` uses.
    private func matchesRelationScope(_ object: WPObject, scope: RelationScope) -> Bool {
        scope.contains(
            relationColumnValue(for: object, columnID: scope.keyColumnID),
            secondaryValue: scope.secondaryKeyColumnID.map {
                relationColumnValue(for: object, columnID: $0)
            } ?? .none,
            corroborationValue: scope.corroborationColumnID.map {
                relationColumnValue(for: object, columnID: $0)
            } ?? .none)
    }

    private func relationColumnValue(for object: WPObject, columnID: String) -> DetailsValue {
        DetailsListColumn.value(
            for: object, columnID: columnID,
            classDisplayNames: classDisplayNames,
            providerDisplayNames: providerDisplayNames, tagLabels: tagLabels)
    }

    /// Restarts the settle timer. Every selection change lands here; only the
    /// last one in a run of them ever scopes.
    private func scheduleRelationScopeUpdate() {
        relationScopeDebounce?.cancel()
        guard isSplitPaneMode else { return }
        relationScopeDebounce = Task { [weak self] in
            try? await Task.sleep(for: Self.relationScopeSettleDelay)
            guard !Task.isCancelled else { return }
            self?.applyRelationScopeForSettledSelection()
        }
    }

    private func applyRelationScopeForSettledSelection() {
        guard isSplitPaneMode else { return }
        let selection = paneDetailsView.selectedObjects
        let anchor = selection.count == 1 ? selection[0] : nil
        let relation = anchor.flatMap { workspace.relation(for: $0) }
        var keyValue = DetailsValue.none
        var secondaryKeyValue = DetailsValue.none
        var corroborationValue = DetailsValue.none
        if let anchor, let relation {
            keyValue = relationColumnValue(for: anchor, columnID: relation.keyColumnID)
            if let secondaryColumnID = relation.secondaryKeyColumnID {
                secondaryKeyValue = relationColumnValue(
                    for: anchor, columnID: secondaryColumnID)
            }
            if let corroborationColumnID = relation.corroborationColumnID {
                corroborationValue = relationColumnValue(
                    for: anchor, columnID: corroborationColumnID)
            }
        }
        // nil means "leave whatever is on screen alone" — a multi-selection, a
        // class with no relation, a keyless object, or the key Escape dismissed.
        guard let scope = RelationScoping.scope(
            relation: relation, anchorURI: anchor?.uri, keyValue: keyValue,
            secondaryKeyValue: secondaryKeyValue,
            corroborationValue: corroborationValue,
            selectionCount: selection.count,
            suppressed: relationScopeSuppressed)
        else { return }
        // Selecting another message of the *same* thread changes only the
        // reading pane: the group is unchanged, so nothing re-runs — including
        // a member joined through the subject fallback, whose primary key
        // legitimately differs (`38 §17`).
        guard !RelationScoping.sameGroup(relationScope, scope) else { return }
        guard let anchor else { return }

        relationScope = scope
        relationScopeSuppressed = nil
        relationScopeGeneration += 1
        relationScopeNoun = classDisplayNames[anchor.className] ?? "Item"
        relationScopeBar.present(
            relationName: scope.relationName, anchorTitle: anchor.title,
            clearTitle: "Show All \(relationScopeNoun)s")
        relationScopeBar.isHidden = false
        relationScopeBarHeightConstraint.constant = 30
        contentRootView.layoutSubtreeIfNeeded()
        displayLoadedObjects()
        startRelationSearch(for: scope, anchor: anchor)
    }

    /// Asks the provider for the members this container does not list, folding
    /// each batch in as it arrives (`38 §6.3`). A cached answer is reused
    /// without a request at all.
    private func startRelationSearch(for scope: RelationScope, anchor: WPObject) {
        relationSearchTask?.cancel()
        relationSearchTask = nil
        guard relationMembers[scope.key] == nil else {
            relationScopeBar.setSearching(false)
            // Cached members were last given tag labels when *their* scope was
            // active; recompute so a tag applied in between shows up.
            refreshTagPresentation()
            return
        }
        relationScopeBar.setSearching(true)
        let generation = relationScopeGeneration
        relationSearchTask = Task { [weak self] in
            guard let self else { return }
            var members: [WPObject] = []
            var seen = Set<ObjectURI>()
            var completed = true
            for await batch in self.workspace.relatedObjects(to: anchor) {
                if Task.isCancelled { completed = false; break }
                // A stale generation means the owner moved on; stop consuming,
                // which is what cancels the provider's walk.
                guard generation == self.relationScopeGeneration else {
                    completed = false
                    break
                }
                members += batch.filter { seen.insert($0.uri).inserted }
                self.relationMembers[scope.key] = members
                self.displayLoadedObjects()
                // A freshly found foreign member may already be tagged — its
                // pill must appear with it, not on the next tag change
                // (`38 §18`). A local registry walk, so per-batch is cheap.
                self.refreshTagPresentation()
            }
            guard generation == self.relationScopeGeneration else { return }
            // Only a walk that ran to completion is cached — including an empty
            // one, so a thread with genuinely nothing elsewhere is not
            // re-searched on every visit. An abandoned walk must **not** be
            // cached: caching it would pin a partial answer for the rest of the
            // window's life and make a transient failure look permanent.
            if completed {
                self.relationMembers[scope.key] = members
            } else {
                self.relationMembers[scope.key] = nil
            }
            self.relationScopeBar.setSearching(false)
            self.displayLoadedObjects()
        }
    }

    /// Keeps an active scope honest across a reload of this container (`38 §19`).
    ///
    /// Moving the anchor out — Move to Trash, Archive, any provider command
    /// that relocates it — used to leave the window narrowed to a message it no
    /// longer lists, and *showing* it: the member search walks the anchor's own
    /// mailbox too, so the overlay holds a copy of it, which the local-first
    /// union hides only for as long as the container still lists it. The moment
    /// the reload drops the real row, that copy surfaces as a ghost — beside
    /// the message's new location if the walk had reached it, which is the
    /// duplicate the owner reported (INBOX and INBOX.Trash, same message).
    ///
    /// So the ghost is always dropped, and when this container has nothing left
    /// in the group the whole scope goes with it: the window widens back to the
    /// folder exactly as Escape does — the same `clearRelationScope`, so the
    /// four ways out of a scope cannot drift.
    ///
    /// The survivor count is deliberately over `loadedObjects` alone and not
    /// over `objectsInRelationScope()`: a moved message keeps its thread key,
    /// so the copy the member search finds in Trash would otherwise be counted
    /// as a survivor and hold the window narrowed to the message the owner just
    /// trashed — the reported bug with one fewer row.
    private func reconcileRelationScopeAfterReload(listedBefore: Set<ObjectURI>) {
        guard let scope = relationScope else { return }
        let survivingLocal = Set(
            loadedObjects.lazy
                .filter { self.matchesRelationScope($0, scope: scope) }
                .map(\.uri))
        switch RelationScoping.reloadOutcome(
            scope: scope, listedBefore: listedBefore,
            listedAfter: Set(loadedObjects.map(\.uri)),
            survivingLocalURIs: survivingLocal)
        {
        case .keep:
            return
        case .dropAnchorGhost:
            // `relationMembers` is also the per-window cache, so this is what
            // stops the ghost coming back when the thread is revisited.
            relationMembers[scope.key]?.removeAll { $0.uri == scope.anchorURI }
        case .clear:
            // The cached members were collected while the anchor still lived
            // here; a later visit must search again rather than reuse them.
            relationMembers[scope.key] = nil
            // **No suppression**, unlike Escape: nothing that could re-scope
            // this group is left on screen to re-scope from, and the owner did
            // not dismiss anything — finding the thread again later must work.
            clearRelationScope(suppressingKey: false)
        }
    }

    /// Escape, ✕, and **Show All …** are one path (`38 §7`). `suppressingKey`
    /// is what stops the still-selected anchor from re-scoping immediately.
    @discardableResult
    private func clearRelationScope(suppressingKey: Bool) -> Bool {
        guard let scope = relationScope else { return false }
        relationScopeDebounce?.cancel()
        relationScopeDebounce = nil
        relationSearchTask?.cancel()
        relationSearchTask = nil
        relationScopeGeneration += 1
        relationScopeSuppressed = suppressingKey ? scope : nil
        relationScope = nil
        relationScopeBar.isHidden = true
        relationScopeBarHeightConstraint.constant = 0
        contentRootView.layoutSubtreeIfNeeded()
        displayLoadedObjects()
        return true
    }

    /// Escape from a container view: clears the scope if there is one, and
    /// reports whether it consumed the keystroke so the view can otherwise pass
    /// it up the responder chain.
    func escapePressed() -> Bool {
        clearRelationScope(suppressingKey: true)
    }

    private func updateRelationScopeCount(scoped: [WPObject]) {
        guard relationScope != nil else { return }
        let localURIs = Set(loadedObjects.map(\.uri))
        let foreign = scoped.filter { !localURIs.contains($0.uri) }.count
        relationScopeBar.setCount(
            RelationScoping.countPhrase(
                total: scoped.count, foreign: foreign, noun: relationScopeNoun))
    }

    // MARK: - Find (`36-find-and-filter.md`)

    /// The value the find filter tests, resolved exactly as a Details cell
    /// resolves it — universal columns straight off `WPObject`, everything else
    /// through `detailsValue(for:)`, and a shadow through its target/snapshot.
    private func matchesFindFilter(_ object: WPObject) -> Bool {
        guard let findFilter else { return true }
        let value = DetailsListColumn.value(
            for: object, columnID: findFilter.columnID,
            classDisplayNames: classDisplayNames,
            providerDisplayNames: providerDisplayNames, tagLabels: tagLabels)
        return findFilter.matches(
            value, displayText: DetailsListView.displayString(for: value))
    }

    /// ⌘F / Edit ▸ Find…. Opens the bar at the current criterion's column, or
    /// at Title, and focuses it; a second ⌘F re-focuses rather than closing.
    @objc func showFindBar(_ sender: Any?) {
        guard findBar.isHidden else {
            findBar.focusEditor()
            return
        }
        let fields = findFields()
        let targetID = findFilter?.columnID ?? DetailsUniversalColumn.title.id
        presentFindBar(fields: fields, targetID: targetID)
    }

    /// The Details header's "Find in …" (`36 §6`). Reached from both the
    /// standalone Details view and the split pane's top list, because they are
    /// the same class with this controller as their delegate.
    func findRequested(columnID: String, columnTitle: String) {
        let fields = findFields()
        guard fields.contains(where: { $0.columnID == columnID }) else { return }
        if findBar.isHidden {
            presentFindBar(fields: fields, targetID: columnID)
        } else {
            findBar.setTarget(columnID: columnID, seed: findSeed(forColumnID: columnID))
            findBar.focusEditor()
        }
    }

    private func presentFindBar(fields: [FindField], targetID: String) {
        findBar.present(
            fields: fields, targetID: targetID, seed: findSeed(forColumnID: targetID))
        findBar.isHidden = false
        findBarHeightConstraint.constant = 30
        contentRootView.layoutSubtreeIfNeeded()
        findBar.setCount(matching: loadedObjects.count, of: loadedObjects.count)
        displayLoadedObjects()
        findBar.focusEditor()
    }

    private func closeFindBar() {
        findFilter = nil
        findBar.isHidden = true
        findBarHeightConstraint.constant = 0
        contentRootView.layoutSubtreeIfNeeded()
        window?.makeFirstResponder(firstResponderForCurrentMode())
        displayLoadedObjects()
    }

    private func applyFindFilter(_ filter: FindFilter) {
        findFilter = filter
        displayLoadedObjects()
    }

    private func retargetFind(to columnID: String) {
        findBar.setTarget(columnID: columnID, seed: findSeed(forColumnID: columnID))
    }

    private func firstResponderForCurrentMode() -> NSView {
        switch currentViewMode {
        case .icon: return canvas
        case .details: return detailsView
        case .pane: return paneDetailsView
        }
    }

    /// Title first — ⌘F must always be able to search titles even when the
    /// owner has hidden the Title column — then this window's visible Details
    /// columns, deduplicated (`36 §5`).
    private func findFields() -> [FindField] {
        let title = DetailsUniversalColumn.title
        var fields = [FindField(columnID: title.id, title: title.title, kind: .text)]
        var seen: Set<String> = [title.id]
        for column in detailsView.findableColumns where seen.insert(column.id).inserted {
            fields.append(
                FindField(columnID: column.id, title: column.title, kind: column.kind))
        }
        return fields
    }

    /// Seeds a newly targeted column: an empty pattern for text, and for a
    /// range column the outward-rounded min/max actually present in the
    /// listing, so opening Find never blanks the window (`36 §7`/`§8`).
    private func findSeed(forColumnID columnID: String) -> FindSeed {
        let kind = findFields().first { $0.columnID == columnID }?.kind
        let values = loadedObjects.map {
            DetailsListColumn.value(
                for: $0, columnID: columnID,
                classDisplayNames: classDisplayNames,
            providerDisplayNames: providerDisplayNames, tagLabels: tagLabels)
        }
        switch kind {
        case .date:
            let dates = values.compactMap { value -> Date? in
                guard case .date(let date) = value else { return nil }
                return date
            }
            let lower = dates.min() ?? Date()
            let upper = dates.max() ?? Date()
            return .dateRange(
                lower: FindDateBounds.text(for: lower),
                upper: FindDateBounds.text(for: upper))
        case .number, .byteSize:
            let numbers = values.compactMap { value -> Double? in
                switch value {
                case .number(let number, _): return number
                case .byteSize(let bytes): return Double(bytes)
                default: return nil
                }
            }
            let lower = numbers.min() ?? 0
            let upper = numbers.max() ?? 0
            let isByteSize = kind == .byteSize
            func text(_ value: Double, roundingUp: Bool) -> String {
                isByteSize
                    ? FindNumberBounds.byteSizeText(value, roundingUp: roundingUp)
                    : FindNumberBounds.numberText(value, roundingUp: roundingUp)
            }
            return .numberRange(
                lower: text(lower, roundingUp: false), upper: text(upper, roundingUp: true))
        default:
            // Retargeting keeps whatever is typed only when the kind of editor
            // does not change; a fresh column starts empty, i.e. inert.
            return .pattern("")
        }
    }

    func windowWillClose(_ notification: Notification) {
        // Stops an in-flight member walk from holding the provider's shared
        // connection for a window nobody is looking at any more (`38 §6.3`).
        relationScopeDebounce?.cancel()
        relationSearchTask?.cancel()
        relationMembers.removeAll()
        activities.removeAll()
        updateActivityBar()
        releaseColorPanel()
        workspace.containerWindowDidClose(self)
    }
}
