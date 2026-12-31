import AppKit
import SiteSpoolCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openURLEvent(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        NSApp.activate()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// Lets running downloads stop cleanly, so that their pages work offline.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = NSDocumentController.shared.documents.compactMap { ($0 as? SiteDocument)?.model }.filter(\.isRunning)
        guard !running.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "A download is still running." : "\(running.count) downloads are still running."
        alert.informativeText = "Files downloaded so far are kept. Download the same address again later to continue."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        Task {
            for m in running { m.stop() }
            for m in running { await m.waitUntilDone() }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Addresses from other apps

    /// sitespool:https://example.com or sitespool://example.com. Fills in the address but doesn't
    /// start, because any website can open such a link.
    @objc private func openURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard var text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else { return }
        for prefix in ["sitespool://", "sitespool:"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        // Launch Services may drop the colon of the inner address.
        text = text.replacingOccurrences(of: #"^(https?)//"#, with: "$1://", options: .regularExpression)
        open(address: text, start: false)
    }

    @objc func downloadService(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pasteboard.string(forType: .string), URLTools.userURL(text) != nil else {
            error.pointee = "The selected text isn't a web address."
            return
        }
        open(address: text, start: true)
    }

    private func open(address: String, start: Bool) {
        guard let url = URLTools.userURL(address) else { return NSSound.beep() }
        let controller = NSDocumentController.shared
        let blank = controller.documents.compactMap { $0 as? SiteDocument }.first { $0.model.address.isEmpty && !$0.model.isRunning }
        guard let document = blank ?? (try? controller.openUntitledDocumentAndDisplay(true)) as? SiteDocument else { return }
        document.showWindows()
        NSApp.activate()
        document.model.address = url.absoluteString
        if start { document.model.start() }
    }
}

@MainActor
enum MainMenu {
    static func make() -> NSMenu {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            m.items = items
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = m
            main.addItem(holder)
            return m
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }
        let name = "SiteSpool"

        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        _ = menu(name, [
            item("About \(name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Download Settings…", #selector(SiteDocument.showSettings(_:)), ","),
            .separator(), services, .separator(),
            item("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit \(name)", #selector(NSApplication.terminate(_:)), "q"),
        ])

        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recent.submenu = NSMenu(title: "Open Recent")
        recent.submenu?.addItem(item("Clear Menu", #selector(NSDocumentController.clearRecentDocuments(_:))))
        _ = menu("File", [
            item("New", #selector(NSDocumentController.newDocument(_:)), "n"),
            item("Open…", #selector(NSDocumentController.openDocument(_:)), "o"),
            recent, .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            item("Save", #selector(NSDocument.save(_:)), "s"),
            item("Save As…", #selector(NSDocument.saveAs(_:)), "s", [.command, .shift]),
            .separator(),
            item("Save Log…", #selector(SiteDocument.saveLog(_:))),
        ])

        _ = menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Delete", #selector(NSText.delete(_:))),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])

        _ = menu("Download", [
            item("Start", #selector(SiteDocument.startDownload(_:)), "\r"),
            item("Pause", #selector(SiteDocument.togglePause(_:)), "p", [.command, .option]),
            item("Stop", #selector(SiteDocument.stopDownload(_:)), "."),
            .separator(),
            item("Add to Queue", #selector(SiteDocument.addToQueue(_:)), "\r", [.command, .shift]),
            item("Log In with Browser…", #selector(SiteDocument.showBrowser(_:)), "l", [.command, .shift]),
            .separator(),
            item("Open Downloaded Page", #selector(SiteDocument.openPage(_:)), "o", [.command, .shift]),
            item("Show in Finder", #selector(SiteDocument.showInFinder(_:)), "r", [.command, .shift]),
        ])

        _ = menu("View", [item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])])

        NSApp.windowsMenu = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        return main
    }
}
