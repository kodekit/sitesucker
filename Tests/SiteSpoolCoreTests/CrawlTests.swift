import Foundation
import Testing
@testable import SiteSpoolCore

/// Runs fixture_server.py and a private destination folder for one test.
private final class Site {
    let process = Process()
    let input = Pipe()
    let port: Int
    let folder: URL
    var host: String { "127.0.0.1_\(port)" }

    init() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("fixture_server.py")
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        port = Int(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("spool-\(UUID().uuidString)")
    }
    deinit {
        process.terminate()
        try? FileManager.default.removeItem(at: folder)
    }

    func crawl(_ path: String = "/", login: LoginCredential? = nil, _ change: (inout CrawlSettings) -> Void = { _ in },
               during: @escaping @Sendable (Crawler) async -> Void = { _ in }) async -> (CrawlSnapshot, Crawler) {
        var s = CrawlSettings()
        change(&s)
        let c = Crawler(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, destination: folder, settings: s) { $0.failures == 0 ? login : nil }
        async let extra: Void = during(c)
        await c.run()
        _ = await extra
        return (await c.snapshot(), c)
    }

    func text(_ p: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(host + "/" + p), encoding: .utf8) }

    func tree() -> Set<String> {
        let all = FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []
        return Set(all.filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path, isDirectory: &d) && !d.boolValue })
    }
}

@Suite(.serialized) struct CrawlTests {
    @Test func downloadsWholeSite() async throws {
        let site = try Site()
        let (s, _) = await site.crawl()
        #expect(s.state == .finished)
        let h = site.host, o = "localhost_\(site.port)"
        let want: Set<String> = Set(["index.html", "about.html", "docs/index_a=1&b=2.html", "docs/sub/page.html", "new.html", "deep/1.html", "deep/2.html", "deep/3.html",
            "css/main_v=1.css", "css/extra.css", "img/a.png", "img/b c.png", "img/lazy.gif", "img/real.png", "img/bg.png", "img/css.png", "img/deep.png",
            "f/x.woff2", ".sitespool.json"].map { h + "/" + $0 } + ["\(o)/cdn/pic.png"])
        let tree = site.tree()
        #expect(want.subtracting(tree).isEmpty, "missing \(want.subtracting(tree))")
        // /fake is a file and a folder; Case and case differ only in case.
        let extra = tree.subtracting(want).map { $0.lowercased() }.sorted()
        #expect(extra.count == 4 && extra.contains(h + "/case.html") && extra.contains(h + "/case-2.html"), "\(extra)")
        // Which one keeps its name depends on which arrives first.
        let fake = Set(extra.filter { $0.contains("/fake") })
        #expect(fake == [h + "/fake", h + "/fake_dir/child.html"] || fake == [h + "/fake-2", h + "/fake/child.html"], "\(extra)")
        #expect(s.errors == 1)  // /missing
        #expect(!s.newEntries.contains { $0.kind == .file && $0.url!.contains("private") })

        let index = try #require(site.text("index.html"))
        for part in [#"href="about.html""#, #"href="docs/index_a%3D1%26b%3D2.html#sec""#.replacingOccurrences(of: "%3D", with: "="), #"href="new.html""#,
                     #"href="http://127.0.0.1:\#(site.port)/private/x.html""#, #"href="http://127.0.0.1:\#(site.port)/missing""#,
                     #"href="mailto:a@b.c""#, ##"href="#top""##, #"srcset="img/a.png 1x, img/b%20c.png 2x""#, #"src="../\#(o)/cdn/pic.png"  >"#,
                     #"data-src="img/real.png""#, #"style="background:url(&quot;img/bg.png&quot;)""#, #"href="css/main_v=1.css" >"#,
                     #"action="http://127.0.0.1:\#(site.port)/search""#, #"content="""#, #"var s = '<a href="/in-script">no</a>'"#] {
            #expect(index.contains(part), "\(part)\n\(index)")
        }
        #expect(site.text("docs/index_a=1&b=2.html")!.contains(#"<base href=""><a href="sub/page.html">"#))
        let css = site.text("css/main_v=1.css")!
        #expect(css.contains(#"@import "extra.css""#) && css.contains(#"url("../img/css.png")"#) && css.contains(#"url("../f/x.woff2#iefix")"#) && css.contains("url(http://www.w3.org/1999/xhtml)") && css.contains("/* url(/no.png) */"))
        let date = try FileManager.default.attributesOfItem(atPath: site.folder.appendingPathComponent(h + "/index.html").path)[.modificationDate] as? Date
        #expect(date?.timeIntervalSince1970 == 1_735_725_600)
    }

    @Test func updatesAndExtends() async throws {
        let site = try Site()
        _ = await site.crawl("/about") { $0.limitLevels = true; $0.maxLevels = 2 }
        #expect(site.text("deep/1.html")!.contains(#"href="http://127.0.0.1:\#(site.port)/deep/2""#))
        let tree1 = site.tree()
        // Second run gets 304s, follows stored links further, and turns remote links into local ones.
        let (s, _) = await site.crawl("/about")
        #expect(s.newEntries.contains { $0.message.contains("current") && $0.url!.hasSuffix("/about") })
        #expect(site.text("deep/1.html")!.contains(#"href="2.html""#))
        #expect(site.text("about.html")!.contains(#"href="index.html""#))
        #expect(site.tree().isSuperset(of: tree1) && !site.tree().contains { $0.contains("-2.html") && !$0.lowercased().contains("case") })
        let before = site.text("index.html")
        _ = await site.crawl("/about") { $0.fileReplacement = .never }
        #expect(site.text("index.html") == before)
        _ = await site.crawl("/about") { $0.fileReplacement = .always }
        #expect(site.text("index.html") == before)
    }

    @Test func respectsLimitsAndFilters() async throws {
        let site = try Site()
        let (a, _) = await site.crawl("/deep/1") { $0.limitLevels = true; $0.maxLevels = 2 }
        #expect(a.files == 2 && a.level == 2)
        let (b, _) = await site.crawl("/many") { $0.limitFiles = true; $0.maxFiles = 25; $0.connections = 16 }
        #expect(b.files == 25)
        try FileManager.default.removeItem(at: site.folder)
        let (c, _) = await site.crawl { $0.typeFilter = .allow; $0.typeCategories = [.images] }
        #expect(c.state == .finished && site.tree().filter { !$0.contains(".sitespool") }.allSatisfy { $0.hasSuffix(".png") || $0.hasSuffix(".gif") || $0.hasSuffix("woff2.png") || $0.hasSuffix(".woff2") })
        #expect(site.tree().contains(site.host + "/img/deep.png"))
    }

    @Test func obeysOptions() async throws {
        let site = try Site()
        let (_, _) = await site.crawl { $0.ignoreRobots = true; $0.ignoreNofollow = true; $0.constraint = .hostPlusOne; $0.scanComments = true; $0.scanSitemaps = true
            $0.excludePatterns = ["/deep/"]; $0.fileModification = .none
            $0.patterns = [PatternRule(action: .extractURL, pattern: #"href="(/in-script)""#, template: "/new.html?$1"), PatternRule(action: .replaceBeforeAnalysis, pattern: "About", template: "Changed")] }
        let t = site.tree().map { $0.replacingOccurrences(of: site.host + "/", with: "") }
        #expect(t.contains("private/x.html") && t.contains("nf.html") && t.contains("localhost_\(site.port)/ext.html") && !t.contains("localhost_\(site.port)/ext2.html"))
        #expect(!t.contains("deep/1.html") && !t.contains("logout.html"))
        #expect(t.contains("orphan_x=1&y=2.html"))
        #if os(macOS)
        #expect(t.contains("zipped.html"))
        #endif
        let index = site.text("index.html")!
        #expect(index.contains(#"<a href="/about">Changed</a>"#) && index.contains("integrity"))
    }

    @Test func handlesEncodings() async throws {
        let site = try Site()
        _ = await site.crawl("/latin")
        let latin = try Data(contentsOf: site.folder.appendingPathComponent(site.host + "/latin.html"))
        #expect(latin.contains(0xE9) && String(decoding: latin, as: UTF8.self).contains(#"<head><meta charset="windows-1252"></head>"#))
        #expect(site.tree().contains { $0.precomposedStringWithCanonicalMapping.hasSuffix("/café.html") })
        #expect(String(decoding: latin, as: UTF8.self).contains(#"href="caf%C3%A9.html""#))
        _ = await site.crawl("/cyr")
        let cyr = try Data(contentsOf: site.folder.appendingPathComponent(site.host + "/cyr.html"))
        #expect(String(data: cyr, encoding: .windowsCP1251)!.contains(#"<meta charset="windows-1251"></head><body>Привет <a href="about.html">"#))
        _ = await site.crawl("/u16")
        #expect(site.text("u16.html")!.contains(#"☃ <a href="about.html">"#))
    }

    @Test func staysInsideDestination() async throws {
        let site = try Site()
        let (s, _) = await site.crawl("/evil")
        #expect(s.state == .finished)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: site.folder.deletingLastPathComponent().path)
        #expect(!siblings.contains { $0.contains("evil") })
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: site.folder.path)).isSubset(of: [site.host, "localhost_\(site.port)"]))
        #expect(Manifest.load(site.folder.appendingPathComponent(site.host + "/.sitespool.json")) != nil)
        _ = await site.crawl("/enc") { $0.maxFileSizeKB = 100 }
        #expect(site.tree().contains(site.host + "/.._.._rep ort.pdf"))
    }

    @Test func retriesAndReportsFailures() async throws {
        let site = try Site()
        let (s, _) = await site.crawl("/enc") { $0.maxFileSizeKB = 100 }
        #expect(site.tree().contains(site.host + "/flaky.png"))
        #expect(!site.tree().contains { $0.contains("trunc") || $0.contains("big") })
        #expect(s.errors == 1 && s.newEntries.contains { $0.message.contains("larger") })
        let (l, _) = await site.crawl("/loop1")
        #expect(l.state == .finished && l.errors == 1)
        _ = await site.crawl("/cookie")
        #expect(site.text("cookie.html")?.contains("cookie ok") == true)
        let dead = Crawler(url: URL(string: "http://127.0.0.1:1/")!, destination: site.folder, settings: { var s = CrawlSettings(); s.attempts = 1; return s }())
        await dead.run()
        #expect(await dead.snapshot().errors == 1)
        let blocked = Crawler(url: URL(string: "http://127.0.0.1:1/")!, destination: URL(fileURLWithPath: "/dev/null/x"), settings: CrawlSettings())
        await blocked.run()
        #expect(await blocked.snapshot().state == .failed)
    }

    @Test func logsIn() async throws {
        let site = try Site()
        let (no, _) = await site.crawl("/auth")
        #expect(no.errors == 1 && no.files == 0)
        let (yes, _) = await site.crawl("/auth", login: LoginCredential(user: "me", password: "pw"))
        #expect(yes.files == 1, "\(yes.newEntries.map(\.line))")
        #expect(yes.files == 1 && site.text("auth.html")!.contains("welcome"))
        let (bad, _) = await site.crawl("/auth", login: LoginCredential(user: "me", password: "no")) { $0.fileReplacement = .always }
        #expect(bad.errors == 1)
    }

    @Test func pausesResumesAndStops() async throws {
        let site = try Site()
        let (s, _) = await site.crawl("/many") { $0.connections = 2 } during: { c in
            while await c.snapshot().files < 10 { try? await Task.sleep(for: .milliseconds(5)) }
            await c.pause()
            while await !c.snapshot().transfers.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
            let a = await c.snapshot().files
            try? await Task.sleep(for: .milliseconds(200))
            let b = await c.snapshot()
            #expect(a == b.files && b.state == .paused && b.remaining > 0)
            await c.resume()
        }
        #expect(s.state == .finished && s.files == 301)

        let start = Date()
        let (t, _) = await site.crawl("/slow") { _ in } during: { c in
            while await c.snapshot().transfers.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
            try? await Task.sleep(for: .milliseconds(200))
            await c.stop()
        }
        #expect(t.state == .stopped && Date().timeIntervalSince(start) < 5)
        #expect(!site.tree().contains { $0.contains(".sitespool-") })
    }
}
