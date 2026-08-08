import AppKit
import WPSKit

/// Builds the standard per-object right-click menu — Open/Open As, Open
/// Original (shadows), provider commands, Rename, Tag, Properties, Create
/// Shadow…/Remove Shadow/Delete — shared by `IconCanvasView` and
/// `DetailsListView` so the two views' object behavior never forks
/// (`15-details-view.md §5`).
///
/// One instance is built fresh per menu popup and set as the target of its
/// own items; AppKit retains the returned `NSMenu` (and, through its items,
/// this object) for the popup's lifetime, so no separate storage is needed.
@MainActor
final class ObjectContextMenu: NSObject {
    private let object: WPObject
    /// Every object the menu's *selection-wide* items act on — today the Tag
    /// submenu — with the right-clicked object included. The single-object verbs
    /// keep using `object`, which is how they have always behaved.
    private let selection: [WPObject]
    private let commands: [ProviderObjectCommand]
    private let canSummarize: Bool
    private let isBusy: Bool
    private weak var delegate: (any ContainerViewDelegate)?
    private let beginRename: (ObjectURI) -> Void

    init(
        object: WPObject,
        selection: [WPObject] = [],
        commands: [ProviderObjectCommand],
        canSummarize: Bool = false,
        isBusy: Bool,
        delegate: any ContainerViewDelegate,
        beginRename: @escaping (ObjectURI) -> Void
    ) {
        self.object = object
        // A view that has no selection concept still gets a working Tag
        // submenu for the clicked object.
        self.selection = selection.isEmpty ? [object] : selection
        self.commands = commands
        self.canSummarize = canSummarize
        self.isBusy = isBusy
        self.delegate = delegate
        self.beginRename = beginRename
        super.init()
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()

        // A container — or a shadow whose resolved target is a container —
        // offers Open As (Icon/Details/provider panes, then any open-variant
        // commands — `33 §20.1`) instead of a plain Open. The shadow's own
        // capabilities never include `.container`, so its live `target` is
        // what decides (nil target ⇒ stale ⇒ plain Open). The composition
        // rule itself is the pure `OpenAsMenuModel`.
        let opensAsContainer = object.capabilities.contains(.container)
            || ((object as? WPShadow)?.target?.capabilities.contains(.container) ?? false)

        switch OpenAsMenuModel.plan(
            opensAsContainer: opensAsContainer,
            paneEntries: (delegate?.containerPaneDescriptors(for: object) ?? [])
                .map { (id: $0.id, title: $0.title) },
            openVariants: commands.filter(\.isOpenVariant))
        {
        case .openAs(let entries):
            let submenu = NSMenu()
            for entry in entries {
                switch entry {
                case .mode(let mode, let title):
                    let item = NSMenuItem(
                        title: title, action: #selector(openAs(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = mode.rawValue
                    item.isEnabled = !isBusy
                    submenu.addItem(item)
                case .separator:
                    submenu.addItem(.separator())
                case .command(let command):
                    submenu.addItem(commandMenuItem(command))
                }
            }
            let openAsItem = NSMenuItem(title: "Open As", action: nil, keyEquivalent: "")
            openAsItem.submenu = submenu
            menu.addItem(openAsItem)
        case .plainOpen:
            let openItem = NSMenuItem(
                title: "Open", action: #selector(open(_:)), keyEquivalent: "")
            openItem.target = self
            openItem.isEnabled = !isBusy
            menu.addItem(openItem)
        case .openVariants(let variants):
            let submenu = NSMenu()
            for command in variants {
                submenu.addItem(commandMenuItem(command))
            }
            let openItem = NSMenuItem(title: "Open", action: nil, keyEquivalent: "")
            openItem.submenu = submenu
            menu.addItem(openItem)
        }

        if object is WPShadow {
            let original = NSMenuItem(
                title: "Open Original", action: #selector(open(_:)), keyEquivalent: "")
            original.target = self
            menu.addItem(original)
        }

        if canSummarize {
            menu.addItem(.separator())
            let summarize = NSMenuItem(
                title: "Summarize", action: #selector(summarizeAction(_:)), keyEquivalent: "")
            summarize.target = self
            summarize.isEnabled = !isBusy
            menu.addItem(summarize)
        }

        let standalone = commands.filter { !$0.isOpenVariant }
        if !standalone.isEmpty {
            menu.addItem(.separator())
            for command in standalone {
                menu.addItem(commandMenuItem(command))
            }
        }

        if object.capabilities.contains(.rename) {
            menu.addItem(.separator())
            let rename = NSMenuItem(
                title: "Rename", action: #selector(renameAction(_:)), keyEquivalent: "")
            rename.target = self
            menu.addItem(rename)
        }
        if let tagItem = tagMenuItem() {
            menu.addItem(.separator())
            menu.addItem(tagItem)
        }
        if let tag = colorableTag {
            menu.addItem(.separator())
            let color = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
            color.submenu = colorSubmenu(for: tag)
            menu.addItem(color)
        }
        if object.capabilities.contains(.properties) {
            menu.addItem(.separator())
            let properties = NSMenuItem(
                title: "Properties", action: #selector(showPropertiesAction(_:)), keyEquivalent: "")
            properties.target = self
            menu.addItem(properties)
        }
        if object.capabilities.contains(.shadowable), !(object is WPShadow) {
            menu.addItem(.separator())
            let shadow = NSMenuItem(
                title: "Create Shadow…", action: #selector(createShadowAction(_:)), keyEquivalent: "")
            shadow.target = self
            menu.addItem(shadow)
        }
        if object is WPShadow {
            menu.addItem(.separator())
            let remove = NSMenuItem(
                title: delegate?.isTagContainer == true ? "Remove Tag" : "Remove Shadow",
                action: #selector(removeShadowAction(_:)), keyEquivalent: "")
            remove.target = self
            menu.addItem(remove)
        } else if object.capabilities.contains(.delete) {
            menu.addItem(.separator())
            let delete = NSMenuItem(
                title: "Delete", action: #selector(deleteAction(_:)), keyEquivalent: "")
            delete.target = self
            menu.addItem(delete)
        }
        return menu
    }

    /// The **Tag** submenu (`27 §16`), or nil when there is nothing to offer —
    /// no taggable object in the selection, or no Tags folder yet.
    ///
    /// Built synchronously from the window's last tag walk, so opening the menu
    /// costs no I/O and cannot be slow on a mailbox of thousands of rows. It is
    /// the non-drag tagging gesture the owner asked for, reversing `27`
    /// decision 3 (ADR-0125).
    private func tagMenuItem() -> NSMenuItem? {
        guard let delegate else { return nil }
        let subjects = taggableSelection
        guard !subjects.isEmpty else { return nil }
        let entries = delegate.tagMenuEntries

        let submenu = NSMenu()
        if entries.isEmpty {
            // A real affordance rather than a missing menu: the owner is told
            // where tags come from, since creation is still template-only
            // (`27` decision 7).
            let empty = NSMenuItem(
                title: "No Tags \u{2014} Create One in the Tags Folder",
                action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            let items = TagMenuModel.items(
                entries: entries,
                appliedRecordIDs: subjects.map { delegate.appliedTagRecordIDs(for: $0) })
            for item in items {
                let menuItem = NSMenuItem(
                    title: item.entry.label.name,
                    action: #selector(toggleTagAction(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = TagToggleRequest(
                    recordID: item.entry.recordID, apply: item.applies, objects: subjects)
                // The same swatch the Color submenu and the tag's own icon use,
                // so the menu can never disagree with what the tag looks like.
                menuItem.image = WPSStockIcon.tagImage(
                    size: Self.swatchSize, color: item.entry.label.color)
                switch item.state {
                case .on: menuItem.state = .on
                case .mixed: menuItem.state = .mixed
                case .off: menuItem.state = .off
                }
                submenu.addItem(menuItem)
            }
        }

        // The count is the confirmation that the gesture is about the whole
        // selection and not just the row under the pointer.
        let title = subjects.count > 1 ? "Tag \(subjects.count) Objects" : "Tag"
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// The selection reduced to what may be tagged, in selection order. The
    /// right-clicked object leads, so a single-row menu is unaffected.
    private var taggableSelection: [WPObject] {
        selection.filter {
            TagMenuModel.isTaggable(TagMenuModel.Candidate(
                isTemplate: $0.capabilities.contains(.template),
                isShadowable: $0.capabilities.contains(.shadowable),
                isShadow: $0 is WPShadow))
        }
    }

    private final class TagToggleRequest: NSObject {
        let recordID: String
        let apply: Bool
        let objects: [WPObject]
        init(recordID: String, apply: Bool, objects: [WPObject]) {
            self.recordID = recordID
            self.apply = apply
            self.objects = objects
        }
    }

    /// The tag this menu can recolor, or nil (`31 §7`): a `WPTag`, or a shadow
    /// whose target actually resolves to one this session — a stale shadow must
    /// not offer a colour it cannot apply. Templates are excluded (the New Tag
    /// template stays orange, decision 5); the Tags system folder is not a
    /// `WPTag` at all, so it never reaches here.
    private var colorableTag: WPTag? {
        let candidate = (object as? WPTag) ?? ((object as? WPShadow)?.target as? WPTag)
        guard let candidate, !candidate.capabilities.contains(.template) else { return nil }
        return candidate
    }

    /// Every swatch is drawn by the very function that draws the icon, so the
    /// menu can never disagree with the result. `WPSStockIcon` caches by
    /// (size, colour), so the transform runs once per colour per session.
    private func colorSubmenu(for tag: WPTag) -> NSMenu {
        let submenu = NSMenu()
        let current = tag.payload.color

        let standard = NSMenuItem(
            title: "Default (Orange)", action: #selector(setTagColorAction(_:)), keyEquivalent: "")
        standard.target = self
        standard.image = WPSStockIcon.tagImage(size: Self.swatchSize, color: nil)
        standard.state = current == nil ? .on : .off
        submenu.addItem(standard)
        submenu.addItem(.separator())

        for entry in WPSTagPalette.entries {
            let item = NSMenuItem(
                title: entry.name, action: #selector(setTagColorAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.color
            item.image = WPSStockIcon.tagImage(size: Self.swatchSize, color: entry.color)
            item.state = current == entry.color ? .on : .off
            submenu.addItem(item)
        }

        submenu.addItem(.separator())
        let other = NSMenuItem(
            title: "Other…", action: #selector(chooseTagColorAction(_:)), keyEquivalent: "")
        other.target = self
        // On when a colour is set that no palette entry offers, so the submenu
        // still reads as an indicator after "Other…" was used.
        other.state = current != nil && !WPSTagPalette.entries.contains(where: { $0.color == current })
            ? .on : .off
        submenu.addItem(other)
        return submenu
    }

    /// The standard menu-image size; also what `WorkspaceController.start`
    /// prewarms, so the two can never drift into building different caches.
    static let swatchSize: CGFloat = 16

    private func commandMenuItem(_ command: ProviderObjectCommand) -> NSMenuItem {
        let item = NSMenuItem(
            title: command.title, action: #selector(performCommandAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        item.state = command.isDefaultOpenVariant ? .on : .off
        item.isEnabled = !isBusy
        return item
    }

    @objc private func open(_ sender: Any?) {
        delegate?.openObject(object)
    }

    @objc private func openAs(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let mode = ContainerViewMode(rawValue: raw)
        else { return }
        delegate?.openObjectAs(object, mode: mode)
    }

    @objc private func performCommandAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? ProviderObjectCommand else { return }
        delegate?.performCommand(command, on: object)
    }

    @objc private func summarizeAction(_ sender: Any?) { delegate?.summarizeObject(object) }

    @objc private func renameAction(_ sender: Any?) {
        beginRename(object.uri)
    }

    @objc private func showPropertiesAction(_ sender: Any?) {
        delegate?.showProperties(for: object)
    }

    @objc private func toggleTagAction(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TagToggleRequest else { return }
        delegate?.setTag(
            recordID: request.recordID, on: request.objects, apply: request.apply)
    }

    @objc private func setTagColorAction(_ sender: NSMenuItem) {
        guard let tag = colorableTag else { return }
        delegate?.setTagColor(sender.representedObject as? WPSColor, for: tag)
    }

    @objc private func chooseTagColorAction(_ sender: Any?) {
        guard let tag = colorableTag else { return }
        delegate?.chooseTagColor(for: tag)
    }

    @objc private func createShadowAction(_ sender: Any?) {
        delegate?.createShadow(of: object)
    }

    @objc private func removeShadowAction(_ sender: Any?) {
        guard let shadow = object as? WPShadow else { return }
        delegate?.removeShadow(shadow)
    }

    @objc private func deleteAction(_ sender: Any?) {
        delegate?.deleteObject(object)
    }
}
