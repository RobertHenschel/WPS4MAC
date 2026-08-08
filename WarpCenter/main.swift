import AppKit

// A prototype of the OS/2 Warp 4 WarpCenter's left button
// (`00-Basics.md`). `.accessory` matches the `LSUIElement` plist entry: no
// Dock icon and no menu bar, so the strip's own right-click menu is the only
// way to quit.
let application = NSApplication.shared
application.setActivationPolicy(.accessory)

guard let logoURL = Bundle.main.url(forResource: "OS2Warp", withExtension: "png"),
      let logo = NSImage(contentsOf: logoURL)
else {
    fatalError("OS2Warp.png is missing from the WarpCenter bundle.")
}

let warpCenter = WarpCenterPanelController(
    dataSource: FileSystemDesktopSource(),
    image: logo,
    // Standalone the app *is* the strip, so the right-click item quits it. The
    // WPS-hosted strip passes a Hide command instead (`00-Basics.md §12.3`).
    command: WarpCenterCommand(title: "Quit WarpCenter") { NSApp.terminate(nil) })
// Armed, not shown (`00-Basics.md §15`): the strip appears when the pointer is
// pushed into the lower-left corner. There is no View menu here to switch the
// feature off — this target is `LSUIElement` — so it is always armed, which is
// what makes it the dev loop for the corner itself. Reaching Quit therefore
// means pushing the corner first.
warpCenter.arm()
application.run()
