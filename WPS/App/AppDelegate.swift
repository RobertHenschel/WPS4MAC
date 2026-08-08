import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var workspace: WorkspaceController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        do {
            let workspace = try WorkspaceController()
            self.workspace = workspace
            workspace.start()
        } catch {
            presentFatalError("WPS could not start", error)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let workspace else { return }
        for url in urls where url.isFileURL {
            Task {
                do {
                    let object = try await workspace.resolve(url)
                    try await workspace.open(object)
                } catch {
                    workspace.presentError("Could not open \(url.path)", error)
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace else { return .terminateNow }
        Task {
            await workspace.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard let workspace, !workspace.isDesktopWindowOpen else { return }
        workspace.openDesktop()
    }

    private func presentFatalError(_ title: String, _ error: Error) {
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.alertStyle = .critical
        alert.runModal()
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(
            title: "About WPS",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(
            title: "Hide WPS", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(
            title: "Quit WPS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let propertiesItem = NSMenuItem(
            title: "Properties", action: #selector(showProperties(_:)), keyEquivalent: "i")
        propertiesItem.target = self
        fileMenu.addItem(propertiesItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(NSMenuItem(
            title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(
            title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(
            title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(
            title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(
            title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(
            title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(
            title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""))
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(
            title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenu.addItem(.separator())
        let findItem = NSMenuItem(
            title: "Find\u{2026}", action: #selector(find(_:)), keyEquivalent: "f")
        findItem.target = self
        editMenu.addItem(findItem)
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let folderItem = NSMenuItem()
        let folderMenu = NSMenu(title: "Folder")
        let openParentItem = NSMenuItem(
            title: "Open Parent", action: #selector(openParent(_:)), keyEquivalent: "\u{f700}")
        openParentItem.keyEquivalentModifierMask = [.command]
        openParentItem.target = self
        folderMenu.addItem(openParentItem)
        folderItem.submenu = folderMenu
        mainMenu.addItem(folderItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let largerItem = NSMenuItem(
            title: "Larger Icons", action: #selector(zoomLarger(_:)), keyEquivalent: "+")
        largerItem.target = self
        viewMenu.addItem(largerItem)
        let smallerItem = NSMenuItem(
            title: "Smaller Icons", action: #selector(zoomSmaller(_:)), keyEquivalent: "-")
        smallerItem.target = self
        viewMenu.addItem(smallerItem)
        let actualSizeItem = NSMenuItem(
            title: "Actual Size", action: #selector(zoomActualSize(_:)), keyEquivalent: "0")
        actualSizeItem.target = self
        viewMenu.addItem(actualSizeItem)
        viewMenu.addItem(.separator())
        // The **master switch** for the feature (`WarpCenter/00-Basics.md
        // §15.4`): checked means the lower-left corner is listening, not that
        // the strip is on screen this instant — with the hot corner armed it
        // usually is not. Checkmarked rather than retitled, so the item does
        // not move under the pointer.
        let warpCenterItem = NSMenuItem(
            title: "WarpCenter", action: #selector(toggleWarpCenter(_:)), keyEquivalent: "")
        warpCenterItem.target = self
        viewMenu.addItem(warpCenterItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(
            title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = mainMenu
    }

    @objc private func zoomLarger(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? ContainerWindowController)?
            .zoomLarger(sender)
    }

    @objc private func zoomSmaller(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? ContainerWindowController)?
            .zoomSmaller(sender)
    }

    @objc private func zoomActualSize(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? ContainerWindowController)?
            .zoomActualSize(sender)
    }

    @objc private func showProperties(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? ContainerWindowController)?
            .showProperties(sender)
    }

    @objc private func openParent(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? ContainerWindowController)?
            .openParent(sender)
    }

    @objc private func find(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? ContainerWindowController)?
            .showFindBar(sender)
    }

    @objc private func toggleWarpCenter(_ sender: Any?) {
        workspace?.toggleWarpCenter()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // ⌘F is inert over a notebook or the operations window (`36 §5.1`).
        if menuItem.action == #selector(find(_:)) {
            return NSApp.keyWindow?.windowController is ContainerWindowController
        }
        if menuItem.action == #selector(openParent(_:)) {
            return (NSApp.keyWindow?.windowController as? ContainerWindowController)?
                .canOpenParent == true
        }
        // Unlike every other item here the WarpCenter is not about the key
        // window, so it stays enabled with no container open — it is only dead
        // before the workspace exists at all.
        if menuItem.action == #selector(toggleWarpCenter(_:)) {
            menuItem.state = workspace?.isWarpCenterEnabled == true ? .on : .off
            return workspace != nil
        }
        let paneZoomable = (NSApp.keyWindow?.windowController as? ContainerWindowController)?
            .activePaneSupportsZoom == true
        switch menuItem.action {
        case #selector(zoomLarger(_:)):
            menuItem.title = paneZoomable ? "Larger Tiles" : "Larger Icons"
        case #selector(zoomSmaller(_:)):
            menuItem.title = paneZoomable ? "Smaller Tiles" : "Smaller Icons"
        case #selector(zoomActualSize(_:)):
            return paneZoomable
        default:
            break
        }
        return true
    }
}
