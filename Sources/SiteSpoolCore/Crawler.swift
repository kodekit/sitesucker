import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(PDFKit)
import PDFKit
#endif

public struct LogEntry: Sendable, Identifiable, Equatable {
    public enum Kind: String, Sendable, CaseIterable { case file, skipped, warning, error, status }
    public let id: Int
    public let date: Date
    public let kind: Kind
    public let message: String
    public var url: String?
    /// Path relative to the destination, for downloaded files.
    public var path: String?
    public var size: Int64?
}

public struct TransferStatus: Sendable, Identifiable, Equatable {
    public let id: Int
    public let url: String
    public let phase: String
    public let received: Int64
    public let expected: Int64?
}

public struct CrawlSnapshot: Sendable {
    public enum State: String, Sendable { case ready, running, paused, localizing, finished, stopped, failed }
    public var state = State.ready
    public var level = 0
    public var files = 0
    public var remaining = 0
    public var errors = 0
    public var bytes: Int64 = 0
    public var transfers: [TransferStatus] = []
    public var newEntries: [LogEntry] = []
    public init() {}
}

/// Loads a page in a real browser engine and returns the resulting HTML.
public protocol PageRenderer: Sendable {
    func render(_ url: URL, settings: CrawlSettings) async throws -> String
}

/// Downloads one website. Create a new crawler for each download.
public actor Crawler {
    private struct Item: Sendable {
        let id: Int
        let url: URL
        let isPage: Bool
        let level: Int
        let referrer: URL?
        let isStart: Bool
    }

    private enum Outcome { case done, saved, failed }

    private let settings: CrawlSettings
    private let start: URL
    private let destination: URL
    private let renderer: PageRenderer?
    private let askCredential: @Sendable (AuthRequest) async -> LoginCredential?
    private let cookies: [HTTPCookie]
    private var client: HTTPClient!

    private var state = CrawlSnapshot.State.ready
    private var policy: LinkPolicy
    private var mapper = PathMapper()
    private var manifest = Manifest()
    private let temporary: URL
    private let manifestFile: URL

    private var queues: [Int: ArraySlice<Item>] = [:]    // by level
    private var queued = 0
    private var visited: Set<String> = []
    private var skipped: Set<String> = []
    private var active: [Int: (item: Item, task: Task<Void, Never>, phase: String)] = [:]
    private var userSkipped: Set<Int> = []
    private var nextID = 0

    private var files = 0
    private var errors = 0
    private var bytes: Int64 = 0
    private var level = 1
    private var pages: [String] = []
    private var stopping = false
    private var limitReached = false

    private var robots: [String: Task<RobotsTxt, Never>] = [:]
    private var nextSlot: [String: ContinuousClock.Instant] = [:]
    private var logins: [AuthRequest: Task<LoginCredential?, Never>] = [:]

    private var entries: [LogEntry] = []
    private var entryID = 0
    private var logHandle: FileHandle?
    private var wakeContinuation: CheckedContinuation<Void, Never>?
    private var wakePending = false
    private var lastSave = Date()

    // Two crawls writing the same folder would corrupt each other.
    private static let busy = LockedSet()

    public init(url: URL, destination: URL, settings: CrawlSettings, cookies: [HTTPCookie] = [], renderer: PageRenderer? = nil,
                credentials: @escaping @Sendable (AuthRequest) async -> LoginCredential? = { _ in nil }) {
        self.settings = settings.sanitized()
        start = URLTools.normalize(url) ?? url
        self.destination = destination
        self.renderer = renderer
        self.cookies = cookies
        askCredential = credentials
        policy = LinkPolicy(settings: self.settings, start: start)
        temporary = destination.appendingPathComponent(PathMapper.reservedPrefix + "-" + UUID().uuidString, isDirectory: true)
        manifestFile = destination.appendingPathComponent(PathMapper.hostFolder(start), isDirectory: true).appendingPathComponent(Manifest.fileName)
    }

    /// The folder inside the destination that holds this website.
    public static func folderName(for url: URL) -> String { PathMapper.hostFolder(URLTools.normalize(url) ?? url) }

    // MARK: Control

    public func pause() {
        guard state == .running else { return }
        state = .paused
        log(.status, "Paused. Transfers in progress will finish.")
    }

    public func resume() {
        guard state == .paused else { return }
        state = .running
        log(.status, "Resumed")
        wake()
    }

    public func stop() {
        guard state == .ready || state == .running || state == .paused else { return }
        stopping = true
        for a in active.values { a.task.cancel() }
        wake()
    }

    /// Gives up on one transfer.
    public func skip(_ id: Int) {
        guard let a = active[id] else { return }
        userSkipped.insert(id)
        a.task.cancel()
    }

    /// Current numbers and the log entries added since the last call.
    public func snapshot() -> CrawlSnapshot {
        var s = CrawlSnapshot()
        s.state = state
        s.level = level
        s.files = files
        s.errors = errors
        s.remaining = queued + active.count
        s.bytes = bytes
        s.transfers = active.sorted { $0.key < $1.key }.map { id, a in
            let p = client?.progress(id)
            return TransferStatus(id: id, url: a.item.url.absoluteString, phase: a.phase, received: p?.0 ?? 0, expected: p?.1)
        }
        s.newEntries = entries
        entries = []
        return s
    }

    /// Stored webpages in download order.
    public func storedPages() -> [URL] { pages.map { destination.appendingPathComponent($0) } }

    public func startFile() -> URL? { manifest.path(for: start.absoluteString).map { destination.appendingPathComponent($0) } }

    // MARK: Main loop

    /// Runs the download to its end.
    public func run() async {
        guard state == .ready else { return }
        state = .running
        let lockKey = manifestFile.path
        guard Self.busy.insert(lockKey) else {
            return fail("Another window is already downloading this site to the same folder.")
        }
        defer { Self.busy.remove(lockKey) }
        do {
            try FileManager.default.createDirectory(at: manifestFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        } catch {
            return fail("Can't write to the destination folder: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        if settings.writeLogFile { openLogFile() }
        defer { try? logHandle?.close(); logHandle = nil }

        if let old = Manifest.load(manifestFile) {
            manifest = old
            for (u, r) in old.records { mapper.register(r.path, for: u) }
        }
        client = HTTPClient(settings: settings, cookies: cookies) { [weak self] in await self?.credential(for: $0) }
        defer { client.invalidate() }

        let began = Date()
        log(.status, "Started \(start.absoluteString)")
        for p in policy.invalidPatterns { log(.warning, "Ignored an invalid regular expression: \(p)") }
        for p in settings.patterns where (try? NSRegularExpression(pattern: p.pattern)) == nil {
            log(.warning, "Ignored an invalid regular expression: \(p.pattern)")
        }
        visited.insert(start.absoluteString)
        enqueue(start, isPage: true, level: 1, referrer: nil, isStart: true)
        if settings.scanSitemaps { await scanSitemaps() }

        while true {
            while state == .running, !stopping, let item = dequeue() { launch(item) }
            if active.isEmpty, stopping || (state == .running && (queued == 0 || limitReached)) { break }
            await waitForWake()
            if Date().timeIntervalSince(lastSave) > 60 { saveManifest() }
        }

        state = .localizing
        if limitReached { log(.status, "The maximum number of files was reached") }
        if settings.fileModification == .localize { await localize() }
        saveManifest()
        let seconds = Int(Date().timeIntervalSince(began))
        let time = seconds >= 3600 ? "\(seconds / 3600) h \(seconds / 60 % 60) min" : seconds >= 60 ? "\(seconds / 60) min \(seconds % 60) s" : "\(seconds) s"
        log(.status, "\(stopping ? "Stopped" : "Finished"): \(files) files, \(errors) errors, \(time)")
        state = stopping ? .stopped : .finished
    }

    private func fail(_ message: String) {
        log(.error, message)
        errors += 1
        state = .failed
    }

    private func wake() {
        if let c = wakeContinuation { wakeContinuation = nil; c.resume() } else { wakePending = true }
    }

    private func waitForWake() async {
        if wakePending { wakePending = false; return }
        await withCheckedContinuation { wakeContinuation = $0 }
    }

    private func enqueue(_ url: URL, isPage: Bool, level: Int, referrer: URL?, isStart: Bool = false) {
        nextID += 1
        queues[level, default: []].append(Item(id: nextID, url: url, isPage: isPage, level: level, referrer: referrer, isStart: isStart))
        queued += 1
    }

    private func dequeue() -> Item? {
        guard queued > 0, active.count < settings.connections else { return nil }
        if settings.limitFiles, files + active.count >= settings.maxFiles {
            if files >= settings.maxFiles { limitReached = true }
            return nil
        }
        guard let l = queues.keys.min() else { return nil }
        // With a level limit, every page must be found at its lowest level. Wait for shallower pages.
        if settings.limitLevels, active.values.contains(where: { $0.item.level < l }) { return nil }
        let item = queues[l]!.removeFirst()
        if queues[l]!.isEmpty { queues[l] = nil }
        queued -= 1
        level = max(level, l)
        return item
    }

    private func launch(_ item: Item) {
        let task = Task {
            let outcome = await process(item)
            finish(item, outcome)
        }
        active[item.id] = (item, task, "Waiting")
    }

    private func finish(_ item: Item, _ outcome: Outcome) {
        active[item.id] = nil
        userSkipped.remove(item.id)
        if outcome == .saved { files += 1 }
        if outcome == .failed { errors += 1 }
        try? FileManager.default.removeItem(at: temporaryFile(item))
        wake()
    }

    private func temporaryFile(_ item: Item) -> URL { temporary.appendingPathComponent(String(item.id)) }

    private func phase(_ item: Item, _ text: String) { active[item.id]?.phase = text }

    // MARK: One URL

    private func process(_ item: Item) async -> Outcome {
        var url = item.url
        var chain: [String] = []
        // Follow redirects here, so that cookies set on the way work and every hop is checked.
        for _ in 0..<20 {
            let result = await fetchAndStore(item, url)
            switch result {
            case .redirect(let target):
                chain.append(url.absoluteString)
                if chain.contains(target.absoluteString) {
                    url = target    // a cookie check: try again, now with the cookie
                    continue
                }
                for u in chain {
                    manifest.aliases[u] = target.absoluteString
                    manifest.records[u] = nil    // it used to be a file of its own
                }
                if item.isStart {
                    policy.addRoot(target)
                } else if let reason = policy.rejection(target, isPage: item.isPage, nofollow: false, level: item.level,
                                                        fromInside: item.referrer.map(policy.isInside) ?? true) {
                    skip(target, reason)
                    return .done
                }
                guard visited.insert(target.absoluteString).inserted else { return .done }
                url = target
            case .outcome(let outcome):
                if outcome == .saved {
                    for u in chain where u != url.absoluteString { manifest.aliases[u] = url.absoluteString }
                    manifest.aliases[url.absoluteString] = nil
                }
                return outcome
            }
        }
        log(.error, "Too many redirects", url: item.url)
        return .failed
    }

    private enum FetchResult { case redirect(URL), outcome(Outcome) }

    private func fetchAndStore(_ item: Item, _ url: URL) async -> FetchResult {
        let key = url.absoluteString
        if !settings.ignoreRobots {
            phase(item, "Checking")
            guard await robots(for: url).allows(url) else {
                skip(url, "of a robots.txt rule")
                return .outcome(.done)
            }
        }

        var old = manifest.records[key]
        if let o = old, !FileManager.default.fileExists(atPath: destination.appendingPathComponent(o.path).path) { old = nil }
        if let o = old, settings.fileReplacement == .never { return .outcome(reuse(o, item, url)) }

        let file = temporaryFile(item)
        for attempt in 1...settings.attempts {
            phase(item, "Waiting")
            guard await throttle(url) else { return .outcome(cancelled(item, url)) }
            phase(item, "Downloading")
            var request = URLRequest(url: url)
            request.setValue(item.isPage ? "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" : "*/*", forHTTPHeaderField: "Accept")
            if let r = item.referrer, !(r.scheme == "https" && url.scheme == "http") {
                request.setValue(r.host == url.host ? r.absoluteString : URLTools.origin(r) + "/", forHTTPHeaderField: "Referer")
            }
            if let old, settings.fileReplacement == .newer {
                if let e = old.etag { request.setValue(e, forHTTPHeaderField: "If-None-Match") }
                if let m = old.modified { request.setValue(m, forHTTPHeaderField: "If-Modified-Since") }
            }

            let settings = settings
            let maxBytes: Int64? = settings.maxFileSizeKB > 0 ? Int64(settings.maxFileSizeKB) * 1024 : nil
            do {
                let (info, size) = try await client.fetch(request, id: item.id, to: file, maxBytes: maxBytes) { info in
                    guard (200..<300).contains(info.status) else { return nil }
                    let type = MediaTypes.effectiveType(header: info["content-type"], url: url)
                    // Pages and style sheets are always read, because they lead to other files.
                    if MediaTypes.isHTML(type) || MediaTypes.isCSS(type) || MediaTypes.isWanted(type, settings) { return nil }
                    return "its file type (\(type)) is not allowed"
                }
                bytes += size
                switch info.status {
                case 200..<300:
                    return .outcome(await store(item, url, info, size, file, isError: false))
                case 304 where old != nil:
                    return .outcome(reuse(old!, item, url))
                case 300..<400:
                    guard let location = info["location"], let target = URLTools.resolve(location, base: url) else {
                        log(.error, "Redirect without a usable address (HTTP \(info.status))", url: url)
                        return .outcome(.failed)
                    }
                    log(.status, "Redirected to \(target.absoluteString)", url: url)
                    return .redirect(target)
                case 408, 429, 500, 502, 503, 504:
                    if attempt < settings.attempts {
                        let wanted = info["retry-after"].flatMap(Double.init) ?? pow(2, Double(attempt - 1))
                        delayHost(url, min(max(wanted, 0.5), 120))
                        log(.warning, "HTTP \(info.status), trying again", url: url)
                        continue
                    }
                    fallthrough
                default:
                    log(.error, "HTTP \(info.status) \(Self.statusText(info.status))\(from(item))", url: url)
                    if settings.downloadErrorPages, info.status != 304 { _ = await store(item, url, info, size, file, isError: true) }
                    return .outcome(.failed)
                }
            } catch {
                if Task.isCancelled { return .outcome(cancelled(item, url)) }
                if case FetchError.rejected(let reason) = error {
                    skip(url, reason)
                    return .outcome(.done)
                }
                if Self.isDiskFull(error) {
                    log(.error, "The disk is full. The download was stopped.")
                    stop()
                    return .outcome(.failed)
                }
                let code = (error as? URLError)?.code
                if code == .notConnectedToInternet {
                    // Not the server's fault: put it back and wait for the network.
                    log(.warning, "The Internet connection was lost", url: url)
                    pause()
                    queues[item.level, default: []].append(item)
                    queued += 1
                    return .outcome(.done)
                }
                let permanent: Set<URLError.Code> = [.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                                                     .serverCertificateNotYetValid, .secureConnectionFailed, .badURL, .unsupportedURL]
                if attempt < settings.attempts, !(code.map(permanent.contains) ?? false) {
                    log(.warning, "\(Self.describe(error)). Trying again", url: url)
                    delayHost(url, pow(2, Double(attempt - 1)) * 0.5)
                    continue
                }
                log(.error, "\(Self.describe(error))\(from(item))", url: url)
                return .outcome(.failed)
            }
        }
        return .outcome(.failed)
    }

    private func cancelled(_ item: Item, _ url: URL) -> Outcome {
        if userSkipped.contains(item.id) { skip(url, "you skipped it") }
        return .done
    }

    /// Keeps the file from an earlier download, but still follows its links.
    private func reuse(_ record: Manifest.Record, _ item: Item, _ url: URL) -> Outcome {
        log(.skipped, "Not downloaded because the stored copy is current", url: url, path: record.path)
        if MediaTypes.isHTML(record.type) { pages.append(record.path) }
        follow(record.links.compactMap(manifest.unpack), item, url, record.type)
        return .saved
    }

    private func store(_ item: Item, _ url: URL, _ info: ResponseInfo, _ size: Int64, _ file: URL, isError: Bool) async -> Outcome {
        phase(item, "Analyzing")
        let type = MediaTypes.effectiveType(header: info["content-type"], url: url)
        var charset = info.charset
        var links: [FoundLink] = []
        var size = size
        let isText = MediaTypes.isHTML(type) || MediaTypes.isCSS(type)

        if isText, size > 64 << 20 {
            log(.warning, "Links were not read because the file is very large", url: url)
        } else if isText {
            if MediaTypes.isHTML(type), item.isPage, !isError, settings.renderPages, let renderer {
                phase(item, "Rendering")
                do {
                    let html = try await renderer.render(url, settings: settings)
                    // The byte order mark overrides any charset the page declares.
                    try Data([0xEF, 0xBB, 0xBF] + Array(html.utf8)).write(to: file)
                } catch {
                    if Task.isCancelled { return cancelled(item, url) }
                    log(.warning, "Couldn't render the page, so its original HTML is used: \(error.localizedDescription)", url: url)
                }
                phase(item, "Analyzing")
            }
            do {
                let a = try await Self.analyze(file, url: url, type: type, charset: charset, settings: settings)
                links = a.links
                charset = a.charset
                size = a.size
                let headerNofollow = info["x-robots-tag"]?.lowercased()
                if a.robotsNofollow || headerNofollow?.contains("nofollow") == true || headerNofollow?.contains("none") == true {
                    for i in links.indices where links[i].isPage { links[i].nofollow = true }
                    if !settings.ignoreNofollow { log(.warning, "Links are not followed because of a robots nofollow rule", url: url) }
                }
            } catch {
                log(.error, "Couldn't read the file: \(error.localizedDescription)", url: url)
                return .failed
            }
        } else if type == "application/pdf", settings.scanPDFLinks {
            links = await Self.pdfLinks(file, base: url)
        }
        if Task.isCancelled { return cancelled(item, url) }

        if !isError { follow(links, item, url, type) }
        guard MediaTypes.isWanted(type, settings) else {
            skip(url, "its file type (\(type)) is not allowed; its links were read")
            return .done
        }
        if !isText, settings.minFileSizeKB > 0, size < Int64(settings.minFileSizeKB) * 1024 {
            skip(url, "it is smaller than the minimum file size")
            return .done
        }

        phase(item, "Saving")
        let key = url.absoluteString
        var path: String
        if let old = manifest.records[key], old.type == type { path = old.path } else {
            path = mapper.allocate(url, type: type, suggestedName: isText ? nil : info.suggestedName)
        }
        var record = Manifest.Record(path: path, type: type, charset: charset, etag: isError ? nil : info["etag"],
                                     modified: isError ? nil : info["last-modified"], size: size)
        record.links = links.map { manifest.pack($0) }
        let target = destination.appendingPathComponent(path)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                if settings.fileReplacement == .never {
                    // Not from an earlier download of ours. Leave it alone.
                    record.localized = true
                    manifest.records[key] = record
                    skip(url, "a file with its name already exists")
                    return .saved
                }
                var isFolder: ObjCBool = false
                if fm.fileExists(atPath: target.path, isDirectory: &isFolder), isFolder.boolValue {
                    log(.error, "A folder already exists at \(path)", url: url)
                    return .failed
                }
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: file, to: target)
            Self.finalize(target, modified: record.modified, source: url)
        } catch {
            log(.error, "Couldn't save \(path): \(error.localizedDescription)", url: url)
            if Self.isDiskFull(error) { stop() }
            return .failed
        }
        manifest.records[key] = record
        if MediaTypes.isHTML(type), !isError { pages.append(path) }
        log(.file, "Downloaded", url: url, path: path, size: size)
        return .saved
    }

    private func follow(_ links: [FoundLink], _ item: Item, _ url: URL, _ type: String) {
        let isHTML = MediaTypes.isHTML(type)
        // An "image" that turns out to be a webpage is an error page, not part of the site.
        if isHTML, !item.isPage { return }
        let inside = policy.isInside(url)
        for link in links {
            guard !visited.contains(link.url.absoluteString) else { continue }
            let next = link.isPage ? item.level + 1 : item.level
            if let reason = policy.rejection(link.url, isPage: link.isPage, nofollow: link.nofollow, level: next, fromInside: inside) {
                skip(link.url, reason)
            } else {
                visited.insert(link.url.absoluteString)
                enqueue(link.url, isPage: link.isPage, level: next, referrer: url)
            }
        }
    }

    // MARK: Politeness

    /// Waits for this host's turn. Returns false if cancelled.
    private func throttle(_ url: URL) async -> Bool {
        let host = url.host ?? ""
        var delay = settings.delay
        if !settings.ignoreRobots, let c = await robots[URLTools.origin(url)]?.value.crawlDelay { delay = max(delay, min(c, 30)) }
        let now = ContinuousClock.now
        let slot = max(now, nextSlot[host] ?? now)
        if delay > 0 {
            let actual = settings.randomizeDelay ? delay * Double.random(in: 0.5...1.5) : delay
            nextSlot[host] = slot + .milliseconds(Int(actual * 1000))
        }
        if slot > now { try? await Task.sleep(until: slot, clock: .continuous) }
        return !Task.isCancelled
    }

    private func delayHost(_ url: URL, _ seconds: Double) {
        let host = url.host ?? ""
        let until = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        nextSlot[host] = max(nextSlot[host] ?? until, until)
    }

    private func robots(for url: URL) async -> RobotsTxt {
        let origin = URLTools.origin(url)
        if let t = robots[origin] { return await t.value }
        // Unstructured, so skipping one transfer doesn't cancel it for the others.
        let task = Task { () -> RobotsTxt in
            guard let u = URL(string: origin + "/robots.txt") else { return .allowAll }
            guard let (status, data) = await fetchSmall(u) else { return .allowAll }
            if status >= 500 {
                log(.warning, "robots.txt is unavailable (HTTP \(status)), so \(origin) is skipped. You can turn on “Ignore robots.txt”.")
                return .disallowAll
            }
            guard (200..<300).contains(status) else { return .allowAll }
            return RobotsTxt(String(decoding: data.prefix(512 << 10), as: UTF8.self))
        }
        robots[origin] = task
        return await task.value
    }

    /// Fetches a small helper file into memory. Not part of the download.
    private func fetchSmall(_ url: URL) async -> (Int, Data)? {
        var url = url
        nextID += 1
        let id = nextID
        let file = temporary.appendingPathComponent("s\(id)")
        defer { try? FileManager.default.removeItem(at: file) }
        for _ in 0..<5 {
            guard let (info, _) = try? await client.fetch(URLRequest(url: url), id: id, to: file, maxBytes: 50 << 20, decide: { _ in nil }) else { return nil }
            if (300..<400).contains(info.status), let l = info["location"], let next = URLTools.resolve(l, base: url) {
                if URLTools.isPrivateHost(next.host ?? ""), !URLTools.isPrivateHost(start.host ?? "") { return nil }
                url = next
                continue
            }
            return (info.status, (try? Data(contentsOf: file)) ?? Data())
        }
        return nil
    }

    private func scanSitemaps() async {
        let listed = await robots(for: start).sitemaps.compactMap { URLTools.resolve($0, base: start) }
        var pending = listed.isEmpty ? [URL(string: "/sitemap.xml", relativeTo: start)!.absoluteURL] : listed
        var seen: Set<String> = []
        var found = 0
        while !pending.isEmpty, seen.count < 500, !stopping {
            let map = pending.removeFirst()
            guard seen.insert(map.absoluteString).inserted,
                  !(URLTools.isPrivateHost(map.host ?? "") && !URLTools.isPrivateHost(start.host ?? "")),
                  let (status, data) = await fetchSmall(map), status == 200 else { continue }
            let (locations, isIndex) = Sitemap.parse(data)
            let urls = locations.compactMap { URLTools.resolve($0, base: map) }
            if isIndex { pending += urls } else {
                found += urls.count
                for u in urls where !visited.contains(u.absoluteString) {
                    if let reason = policy.rejection(u, isPage: true, nofollow: false, level: 2, fromInside: true) { skip(u, reason) } else {
                        visited.insert(u.absoluteString)
                        enqueue(u, isPage: true, level: 2, referrer: start)
                    }
                }
            }
        }
        log(.status, "Found \(found) addresses in sitemaps")
    }

    /// Parallel transfers that need the same login share one question.
    private func credential(for request: AuthRequest) async -> LoginCredential? {
        if let t = logins[request] { return await t.value }
        let ask = askCredential
        let t = Task { await ask(request) }
        logins[request] = t
        return await t.value
    }

    // MARK: Analysis (runs outside the actor)

    private struct Analysis: Sendable {
        var links: [FoundLink] = []
        var charset: String?
        var robotsNofollow = false
        var size: Int64
    }

    @concurrent
    private static func analyze(_ file: URL, url: URL, type: String, charset: String?, settings: CrawlSettings) async throws -> Analysis {
        var bytes = [UInt8](try Data(contentsOf: file))
        var encoding = TextTools.detectEncoding(bytes, header: charset, html: MediaTypes.isHTML(type))
        var result = Analysis(charset: charset, size: Int64(bytes.count))
        var changed = false
        func replaceText(_ text: String) {
            guard let d = text.data(using: encoding) else { return }
            bytes = [UInt8](d)
            changed = true
        }
        if TextTools.isUTF16(encoding) {
            // Store as UTF-8. The byte order mark overrides what the page declares.
            let text = TextTools.decode(bytes, encoding)
            encoding = .utf8
            result.charset = "utf-8"
            replaceText(text.hasPrefix("\u{FEFF}") ? text : "\u{FEFF}" + text)
        }
        var seen: Set<String> = []
        func add(_ raw: String, base: URL, isPage: Bool, nofollow: Bool = false) {
            guard let u = URLTools.resolve(raw, base: base), seen.insert((isPage ? "p" : "s") + u.absoluteString).inserted else { return }
            result.links.append(FoundLink(url: u, isPage: isPage, nofollow: nofollow))
        }

        if MediaTypes.isHTML(type) {
            let rules = settings.patterns.compactMap { r in (try? NSRegularExpression(pattern: r.pattern)).map { (r, $0) } }
            func replace(_ action: PatternRule.Action) {
                let active = rules.filter { $0.0.action == action }
                guard !active.isEmpty else { return }
                let old = TextTools.decode(bytes, encoding)
                var text = old
                for (r, re) in active {
                    text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: r.template)
                }
                if text != old { replaceText(text) }
            }
            replace(.replaceBeforeAnalysis)
            let scan = HTMLScanner(bytes, encoding: encoding, dataAttributes: settings.dataAttributes, scanComments: settings.scanComments).scan()
            let base = scan.baseHref.flatMap { URLTools.resolve($0, base: url) } ?? url
            result.robotsNofollow = scan.robotsNofollow
            for a in scan.attributes where a.kind != .reference {
                for u in HTMLScanner.urls(in: a.value, form: a.form) { add(u, base: base, isPage: a.kind == .page, nofollow: a.nofollow) }
            }
            for r in scan.styleBlocks {
                _ = CSSRewriter.rewrite(Array(bytes[r]), decode: { TextTools.decode($0, encoding) }) { add($0, base: base, isPage: false); return nil }
            }
            for u in scan.commentURLs { add(u, base: base, isPage: true) }
            let extractors = rules.filter { $0.0.action == .extractURL }
            if !extractors.isEmpty {
                let text = TextTools.decode(bytes, encoding)
                for (r, re) in extractors {
                    for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                        add(re.replacementString(for: m, in: text, offset: 0, template: r.template.isEmpty ? "$0" : r.template), base: base, isPage: true)
                    }
                }
            }
            replace(.replaceAfterAnalysis)
        } else {
            _ = CSSRewriter.rewrite(bytes, decode: { TextTools.decode($0, encoding) }) { add($0, base: url, isPage: false); return nil }
        }
        if changed {
            try Data(bytes).write(to: file)
            result.size = Int64(bytes.count)
        }
        return result
    }

    @concurrent
    private static func pdfLinks(_ file: URL, base: URL) async -> [FoundLink] {
        #if canImport(PDFKit)
        guard let pdf = PDFDocument(url: file) else { return [] }
        var out: [FoundLink] = []
        for i in 0..<pdf.pageCount {
            for a in pdf.page(at: i)?.annotations ?? [] {
                guard let u = a.url ?? (a.action as? PDFActionURL)?.url, let r = URLTools.resolve(u.absoluteString, base: base) else { continue }
                out.append(FoundLink(url: r, isPage: true, nofollow: false))
            }
        }
        return out
        #else
        return []
        #endif
    }

    // MARK: Localizing

    private func localize() async {
        let work = manifest.records.filter {
            (MediaTypes.isHTML($0.value.type) || MediaTypes.isCSS($0.value.type)) && (!$0.value.localized || $0.value.hasRemoteLinks)
        }
        guard !work.isEmpty else { return }
        log(.status, "Localizing \(work.count) files")
        let snapshot = manifest
        let stored = Set(manifest.records.values.map(\.path))
        let destination = destination, attributes = settings.dataAttributes
        var iterator = work.makeIterator()
        await withTaskGroup(of: (String, Bool, String?).self) { group in
            func next() {
                guard let (key, record) = iterator.next(), let url = URL(string: key) else { return }
                group.addTask {
                    do {
                        let remote = try Self.localizeFile(destination.appendingPathComponent(record.path), url, record, attributes, snapshot, stored)
                        return (key, remote, nil)
                    } catch {
                        return (key, false, "\(record.path): \(error.localizedDescription)")
                    }
                }
            }
            for _ in 0..<max(2, ProcessInfo.processInfo.activeProcessorCount) { next() }
            for await (key, remote, failure) in group {
                if let failure {
                    log(.error, "Couldn't localize \(failure)")
                    errors += 1
                } else {
                    manifest.records[key]?.localized = true
                    manifest.records[key]?.hasRemoteLinks = remote
                }
                next()
            }
        }
    }

    private static func localizeFile(_ file: URL, _ url: URL, _ record: Manifest.Record, _ attributes: [String],
                                     _ manifest: Manifest, _ stored: Set<String>) throws -> Bool {
        let bytes = [UInt8](try Data(contentsOf: file))
        guard bytes.count <= 64 << 20 else { return false }
        let l = Localizer(url: url, path: record.path, charset: record.charset, alreadyLocalized: record.localized,
                          dataAttributes: attributes, lookup: manifest.path(for:), isStored: stored.contains)
        let out = MediaTypes.isHTML(record.type) ? l.html(bytes) : l.css(bytes)
        if out.bytes != bytes {
            try Data(out.bytes).write(to: file, options: .atomic)
            finalize(file, modified: record.modified, source: url)
        }
        return out.hasRemoteLinks
    }

    private static let riskyExtensions: Set<String> = ["dmg", "pkg", "mpkg", "app", "zip", "gz", "tar", "tgz", "bz2", "xz", "7z", "rar", "iso", "jar",
                                                       "command", "tool", "sh", "terminal", "scpt", "applescript", "workflow", "mobileconfig", "webloc", "inetloc"]

    /// Copies the server's date, and lets Gatekeeper check anything that can run.
    private static func finalize(_ file: URL, modified: String?, source: URL) {
        if let date = modified.flatMap(TextTools.httpDate) {
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        #if os(macOS)
        if riskyExtensions.contains(file.pathExtension.lowercased()) {
            var values = URLResourceValues()
            values.quarantineProperties = [
                kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                kLSQuarantineAgentNameKey as String: "SiteSpool",
                kLSQuarantineDataURLKey as String: source,
            ]
            var f = file
            try? f.setResourceValues(values)
        }
        #endif
    }

    // MARK: Log

    private func saveManifest() {
        lastSave = Date()
        do { try manifest.save(manifestFile) } catch { log(.error, "Couldn't save the download record: \(error.localizedDescription)") }
    }

    private func openLogFile() {
        let file = manifestFile.deletingLastPathComponent().appendingPathComponent(PathMapper.reservedPrefix + ".log")
        try? Data().write(to: file)
        logHandle = try? FileHandle(forWritingTo: file)
    }

    private func skip(_ url: URL, _ reason: String) {
        guard skipped.insert(url.absoluteString).inserted else { return }
        log(.skipped, "Not downloaded because \(reason)", url: url)
    }

    private func log(_ kind: LogEntry.Kind, _ message: String, url: URL? = nil, path: String? = nil, size: Int64? = nil) {
        entryID += 1
        let e = LogEntry(id: entryID, date: Date(), kind: kind, message: message, url: url?.absoluteString, path: path, size: size)
        entries.append(e)
        // Nobody may be reading.
        if entries.count > 50_000 { entries.removeFirst(25_000) }
        try? logHandle?.write(contentsOf: Data((e.line + "\n").utf8))
    }

    private func from(_ item: Item) -> String { item.referrer.map { ", linked from \($0.absoluteString)" } ?? "" }

    private static func statusText(_ code: Int) -> String {
        [400: "Bad Request", 401: "Login Required", 403: "Forbidden", 404: "Not Found", 408: "Timeout", 410: "Gone", 429: "Too Many Requests",
         500: "Server Error", 502: "Bad Gateway", 503: "Unavailable", 504: "Gateway Timeout"][code] ?? ""
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case FetchError.truncated: return "The connection closed before the file was complete"
        case FetchError.notHTTP: return "The server sent an invalid response"
        default:
            let s = error.localizedDescription
            return s.hasSuffix(".") ? String(s.dropLast()) : s
        }
    }

    private static func isDiskFull(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain, e.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        if e.domain == NSPOSIXErrorDomain, e.code == Int(ENOSPC) { return true }
        return (e.userInfo[NSUnderlyingErrorKey] as? Error).map(isDiskFull) ?? false
    }
}

extension LogEntry {
    public var line: String {
        [date.formatted(.iso8601), kind.rawValue.uppercased(), message, url, path.map { "→ " + $0 }].compactMap { $0 }.joined(separator: "  ")
    }
}

private final class LockedSet: @unchecked Sendable {
    private let lock = NSLock()
    private var set: Set<String> = []
    func insert(_ s: String) -> Bool { lock.withLock { set.insert(s).inserted } }
    func remove(_ s: String) { lock.withLock { _ = set.remove(s) } }
}
