import AppKit
import SiteSpoolCore
import SwiftUI
import UniformTypeIdentifiers

/// A saved download: address, destination, queue and settings.
@objc(SiteDocument)
final class SiteDocument: NSDocument {
    private struct Contents: Codable {
        var url: String
        var destination: String
        var queue: [String]
    }

    @MainActor let model = MainActor.assumeIsolated { DownloadModel() }

    override class var autosavesInPlace: Bool { false }

    override func makeWindowControllers() {
        MainActor.assumeIsolated {
            let host = NSHostingController(rootView: MainView(model: model))
            host.sceneBridgingOptions = [.toolbars]
            let window = NSWindow(contentViewController: host)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.setContentSize(NSSize(width: 860, height: 620))
            window.contentMinSize = NSSize(width: 680, height: 440)
            window.center()
            window.tabbingMode = .preferred
            let controller = NSWindowController(window: window)
            controller.shouldCascadeWindows = true
            addWindowController(controller)
            model.onChange = { [weak self] significant in
                // Typing an address in a scratch window isn't worth a "Save changes?" question.
                guard let self, significant || self.fileURL != nil else { return }
                self.updateChangeCount(.changeDone)
            }
        }
    }

    override func close() {
        MainActor.assumeIsolated { model.stop() }
        super.close()
    }

    override func data(ofType typeName: String) throws -> Data {
        try MainActor.assumeIsolated {
            let e = JSONEncoder()
            e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let contents = Contents(url: model.address, destination: model.destination.path, queue: model.queue)
            var object = try JSONSerialization.jsonObject(with: e.encode(contents)) as? [String: Any] ?? [:]
            object["settings"] = try JSONSerialization.jsonObject(with: e.encode(model.settings))
            return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        }
    }

    override func read(from data: Data, ofType typeName: String) throws {
        let contents = try JSONDecoder().decode(Contents.self, from: data)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let settings = try object?["settings"].map { try CrawlSettings.decode(JSONSerialization.data(withJSONObject: $0)) }
        MainActor.assumeIsolated {
            model.load(address: contents.url, destination: contents.destination, queue: contents.queue, settings: settings ?? CrawlSettings())
        }
    }

    // MARK: Menu commands

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        MainActor.assumeIsolated {
            switch item.action {
            case #selector(startDownload(_:)): return model.canStart
            case #selector(stopDownload(_:)): return model.isRunning
            case #selector(togglePause(_:)):
                (item as? NSMenuItem)?.title = model.snapshot.state == .paused ? "Resume" : "Pause"
                return model.canPause
            case #selector(addToQueue(_:)): return model.addressIsValid
            case #selector(saveLog(_:)): return !model.log.all.isEmpty
            case #selector(openPage(_:)): return model.startFile != nil
            case #selector(startDownload(_:)), #selector(showSettings(_:)), #selector(showBrowser(_:)), #selector(showInFinder(_:)): return true
            default: return super.validateUserInterfaceItem(item)
            }
        }
    }

    @MainActor @objc func startDownload(_ sender: Any?) { model.start() }
    @MainActor @objc func stopDownload(_ sender: Any?) { model.stop() }
    @MainActor @objc func togglePause(_ sender: Any?) { model.togglePause() }
    @MainActor @objc func addToQueue(_ sender: Any?) { model.enqueueAddress() }
    @MainActor @objc func showSettings(_ sender: Any?) { model.isShowingSettings = true }
    @MainActor @objc func showBrowser(_ sender: Any?) { model.isShowingBrowser = true }
    @MainActor @objc func openPage(_ sender: Any?) { model.openStartFile() }
    @MainActor @objc func showInFinder(_ sender: Any?) { model.showInFinder() }

    @MainActor @objc func saveLog(_ sender: Any?) {
        guard let window = windowControllers.first?.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Download Log.txt"
        let text = model.log.all.map(\.line).joined(separator: "\n") + "\n"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do { try Data(text.utf8).write(to: url, options: .atomic) } catch { NSAlert(error: error).runModal() }
        }
    }
}
