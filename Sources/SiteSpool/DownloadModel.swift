import AppKit
import Network
import SiteSpoolCore
import WebKit

/// Log entries, limited so that a huge download can't slow the window down.
struct LogStore {
    private(set) var all: [LogEntry] = []
    private(set) var byKind: [LogEntry.Kind: [LogEntry]] = [:]
    static let limit = 5000

    mutating func add(_ new: [LogEntry]) {
        guard !new.isEmpty else { return }
        Self.append(new, to: &all)
        for (kind, entries) in Dictionary(grouping: new, by: \.kind) { Self.append(entries, to: &byKind[kind, default: []]) }
    }

    private static func append(_ new: [LogEntry], to list: inout [LogEntry]) {
        list += new
        if list.count > limit { list.removeFirst(list.count - limit) }
    }
}

@MainActor
final class DownloadModel: ObservableObject {
    @Published var address = "" { didSet { if address != oldValue { onChange?(false) } } }
    @Published var destination = DownloadModel.defaultDestination { didSet { if destination != oldValue { onChange?(false) } } }
    @Published var settings = DownloadModel.defaultSettings { didSet { if settings != oldValue { onChange?(true) } } }
    @Published var queue: [String] = [] { didSet { if queue != oldValue { onChange?(true) } } }
    @Published private(set) var snapshot = CrawlSnapshot()
    @Published private(set) var log = LogStore()
    @Published private(set) var isRunning = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var startFile: URL?
    @Published private(set) var activity: String?
    @Published var history = UserDefaults.standard.stringArray(forKey: "history") ?? []
    @Published var isShowingSettings = false
    @Published var isShowingBrowser = false
    @Published var problem: String?
    @Published private(set) var login: LoginQuestion?

    /// Called with true for changes worth saving.
    var onChange: ((Bool) -> Void)?

    private var crawler: Crawler?
    private var work: Task<Void, Never>?
    private var userPaused = false
    private var stopRequested = false
    private var isOnline = true
    private let network = NWPathMonitor()

    init() {
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(online) }
        }
        network.start(queue: .global(qos: .utility))
    }

    deinit { network.cancel() }

    func load(address: String, destination: String, queue: [String], settings: CrawlSettings) {
        let callback = onChange
        onChange = nil
        self.address = address
        self.destination = URL(fileURLWithPath: destination, isDirectory: true)
        self.queue = queue
        self.settings = settings
        onChange = callback
    }

    // MARK: Defaults

    static var defaultSettings: CrawlSettings {
        UserDefaults.standard.data(forKey: "defaultSettings").flatMap { try? CrawlSettings.decode($0) } ?? CrawlSettings()
    }

    /// ~/Sites is the standard place for websites, and using it needs no privacy permission.
    static var defaultDestination: URL {
        if let path = UserDefaults.standard.string(forKey: "defaultDestination") { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Sites", isDirectory: true)
    }

    static func saveDefaults(_ s: CrawlSettings) {
        UserDefaults.standard.set(try? JSONEncoder().encode(s), forKey: "defaultSettings")
    }

    // MARK: State

    var addressIsValid: Bool { URLTools.userURL(address) != nil }
    var canStart: Bool { !isRunning && (addressIsValid || !queue.isEmpty) }
    var canPause: Bool { isRunning && (snapshot.state == .running || snapshot.state == .paused) }

    var siteFolder: URL {
        guard let url = URLTools.userURL(address) else { return destination }
        let folder = destination.appendingPathComponent(Crawler.folderName(for: url), isDirectory: true)
        return FileManager.default.fileExists(atPath: folder.path) ? folder : destination
    }

    // MARK: Commands

    func start() {
        guard !isRunning else { return }
        if address.trimmingCharacters(in: .whitespaces).isEmpty, !queue.isEmpty { address = queue.removeFirst() }
        guard let url = URLTools.userURL(address) else {
            problem = "Enter a web address such as https://example.com."
            return
        }
        isRunning = true
        stopRequested = false
        work = Task { await run(from: url) }
    }

    func stop() {
        stopRequested = true
        answerLogin(nil)
        guard let crawler else { return }
        Task { await crawler.stop() }
    }

    func togglePause() {
        guard let crawler else { return }
        userPaused = snapshot.state != .paused
        let pause = userPaused
        Task {
            if pause { await crawler.pause() } else { await crawler.resume() }
            if isRunning { await refresh() }
        }
    }

    func skip(_ id: Int) {
        guard let crawler else { return }
        Task { await crawler.skip(id) }
    }

    func enqueueAddress() {
        guard let url = URLTools.userURL(address) else { return }
        if !queue.contains(url.absoluteString) { queue.append(url.absoluteString) }
    }

    func waitUntilDone() async { await work?.value }

    func openStartFile() {
        if let startFile { NSWorkspace.shared.open(startFile) }
    }

    func showInFinder() {
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        NSWorkspace.shared.open(siteFolder)
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = destination
        panel.prompt = "Choose"
        panel.message = "Downloaded websites are saved in this folder."
        if panel.runModal() == .OK, let url = panel.url {
            destination = url
            UserDefaults.standard.set(url.path, forKey: "defaultDestination")
        }
    }

    func exclude(_ url: String) {
        if !settings.excludePatterns.contains(url) { settings.excludePatterns.append(url) }
    }

    func clearHistory() {
        history = []
        UserDefaults.standard.removeObject(forKey: "history")
    }

    // MARK: Logins

    /// Uses the keychain first, then asks. Several questions are asked one after another.
    private func credential(for request: AuthRequest) async -> LoginCredential? {
        if request.failures == 0, let saved = Keychain.find(request) { return saved }
        while login != nil { try? await Task.sleep(for: .milliseconds(200)) }
        guard isRunning, !stopRequested else { return nil }
        return await withCheckedContinuation { login = LoginQuestion(request: request, answer: $0) }
    }

    func answerLogin(_ credential: LoginCredential?) {
        guard let question = login else { return }
        login = nil
        question.answer.resume(returning: credential)
    }

    // MARK: Running

    private func run(from first: URL) async {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading a website")
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            isRunning = false
            crawler = nil
            work = nil
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        var next: URL? = first
        while let url = next, !stopRequested {
            address = url.absoluteString
            await download(url)
            next = nil
            while next == nil, !stopRequested, !queue.isEmpty { next = URLTools.userURL(queue.removeFirst()) }
        }
    }

    private func download(_ url: URL) async {
        remember(url)
        log = LogStore()
        snapshot = CrawlSnapshot()
        startFile = nil
        elapsed = 0
        userPaused = false
        let settings = settings
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        guard !stopRequested else { return }
        let crawler = Crawler(url: url, destination: destination, settings: settings, cookies: cookies,
                              renderer: settings.renderPages ? WebRenderer.shared : nil) { [weak self] in await self?.credential(for: $0) }
        self.crawler = crawler
        let began = Date()
        let run = Task.detached(priority: .utility) { await crawler.run() }
        let poll = Task {
            var ticks = 0
            while !Task.isCancelled {
                await refresh()
                elapsed = Date().timeIntervalSince(began)
                ticks += 1
                // The engine pauses itself when the network disappears.
                if ticks % 5 == 0, snapshot.state == .paused, !userPaused, isOnline { await crawler.resume() }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        await run.value
        answerLogin(nil)
        poll.cancel()
        await poll.value
        await refresh()
        elapsed = Date().timeIntervalSince(began)
        startFile = await crawler.startFile()

        if settings.createPDF, snapshot.state == .finished {
            let pages = await crawler.storedPages()
            let output = siteFolder.appendingPathComponent((url.host ?? "website") + ".pdf")
            do {
                try await PDFMaker.make(pages: pages, readAccess: destination, output: output,
                                        isCancelled: { [weak self] in self?.stopRequested ?? true },
                                        progress: { [weak self] in self?.activity = "Creating PDF, page \($0) of \(pages.count)" })
            } catch { problem = "The PDF couldn't be created: \(error.localizedDescription)" }
            activity = nil
        }
    }

    private func refresh() async {
        guard let crawler else { return }
        let s = await crawler.snapshot()
        log.add(s.newEntries)
        snapshot = s
    }

    private func networkChanged(_ online: Bool) {
        isOnline = online
        guard !online, let crawler, let host = URLTools.userURL(address)?.host, !URLTools.isPrivateHost(host) else { return }
        Task { await crawler.pause() }
    }

    private func remember(_ url: URL) {
        history.removeAll { $0 == url.absoluteString }
        history.insert(url.absoluteString, at: 0)
        history = Array(history.prefix(20))
        UserDefaults.standard.set(history, forKey: "history")
    }
}
