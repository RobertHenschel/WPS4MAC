import AppKit

let application = NSApplication.shared
if let iconURL = Bundle.main.url(forResource: "WPS", withExtension: "icns"),
   let icon = NSImage(contentsOf: iconURL)
{
    application.applicationIconImage = icon
}
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
