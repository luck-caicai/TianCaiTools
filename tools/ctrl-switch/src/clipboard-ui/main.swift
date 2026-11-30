import AppKit

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let host = ClipboardUIHost()
withExtendedLifetime(host) { application.run() }
