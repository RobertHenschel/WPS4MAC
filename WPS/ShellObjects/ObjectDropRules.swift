import WPSKit

/// What one object drop produced: the objects to place and focus, and which of
/// them were **relocated** rather than newly created.
///
/// The distinction exists for inline rename. A template tear-off, a new shadow,
/// and a new tag membership all mint an object that has never been named, so
/// the shell opens the editor on it. A move does not: the object already
/// carries the name its owner gave it, and a relocated record keeps its URI —
/// which is exactly what `relocated` holds.
struct ObjectDropOutcome {
    var objects: [WPObject] = []
    var relocated: Set<ObjectURI> = []

    /// Whether the drop produced exactly one object and that object is new —
    /// the only shape that may open an inline rename.
    var isSingleCreation: Bool {
        objects.count == 1 && !relocated.contains(objects[0].uri)
    }
}

/// The **shell-owned** half of the object-drop decision: given a dragged object
/// and a destination container, which operation does the shell perform itself,
/// and which drops must instead be ruled on by the product class's own provider?
///
/// Extracted from `WorkspaceController.dropProposal(sourceURI:createShadow:into:)`
/// as a dependency-free file (the `ContainerPaneRouting`/`WPTagGrouping` shape)
/// so the rules can be tested without a live workspace, an INI store, or a
/// loaded provider bundle. It is also the single source of truth for the
/// *hover proposal* and the *per-object re-check* inside `performDrop`, which
/// were two hand-kept copies of the same rule before.
///
/// The shell-specific container kinds are matched by **class name** rather than
/// by Swift type, because `WPTag`/`WPTagGroup` drag the whole shell object
/// graph behind them and this file must stay compilable into the test bundle.
/// Both class names are hardcoded at their definition sites, so the two forms
/// identify exactly the same objects.
enum ObjectDropRules {
    /// The protected Tags system folder. A real filesystem folder, so it is
    /// matched by the class name the FileSystem provider gives it — the
    /// provider's `FileSystemClassName` enum lives in the bundle, not here.
    static let tagsFolderClassName = "org.wps.fs.tags-folder"

    /// The operation the shell performs itself, or `nil` when this is a
    /// *template* gesture only the product's provider can rule on (routed to
    /// `WPObjectCreationService.proposal`).
    ///
    /// `.notAllowed` is a real answer — the shell refusing — and is distinct
    /// from `nil`, which is "not mine to answer".
    static func shellOperation(
        source: WPObject,
        createShadow: Bool,
        into container: WPObject & WPContainer
    ) -> DropOperation? {
        // The protected Tags folder is a filesystem folder, so this guard must
        // precede provider template routing or every filesystem-accepting
        // provider template would leak into it.
        if container.className == tagsFolderClassName {
            guard source.className == ShellClassName.tag,
                  source.capabilities.contains(.template),
                  !createShadow
            else { return .notAllowed }
            return nil
        }
        // A group window tags against its owning tag regardless of the dropped
        // object's type (`30` owner decision 5). Both branches stay ahead of
        // the `createShadow` short-circuit, so a Control+Shift drop into a tag
        // or a group is tagging too.
        if container.className == ShellClassName.tag
            || container.className == ShellClassName.tagGroup
        {
            guard !source.capabilities.contains(.template),
                  source.capabilities.contains(.shadowable) || source is WPShadow
            else { return .notAllowed }
            return .tagObject
        }
        if createShadow {
            guard source.capabilities.contains(.shadowable) || source is WPShadow,
                  !(container is WPTransient)
            else { return .notAllowed }
            return .createShadow
        }
        if source is WPShadow {
            return container is WPTransient ? .notAllowed : .moveShadow
        }
        // Everything else located by the INI store moves the same way a shadow
        // does — the record's `location_handle` is rewritten and both windows
        // reload. Two exclusions:
        //
        // * **templates** fall through to the provider, because dragging a
        //   template is a tear-off (create a *product*), never a move of the
        //   template itself; and
        // * **tags**, whose membership of the protected Tags folder is the
        //   only thing that puts them in the right-click Tag menu — relocating
        //   one would quietly empty that folder.
        //
        // A transient destination is refused for the shadow reason: a remote
        // listing cannot hold a located abstract.
        if source is WPAbstract,
           !source.capabilities.contains(.template),
           source.className != ShellClassName.tag
        {
            return container is WPTransient ? .notAllowed : .moveObject
        }
        return nil
    }

    /// Whether `operation` relocates an existing object rather than creating a
    /// new one. A move must not open inline rename: the object already carries
    /// the name its owner gave it, and there is nothing newly minted to name.
    static func relocates(_ operation: DropOperation) -> Bool {
        switch operation {
        case .moveShadow, .moveObject: return true
        default: return false
        }
    }
}
