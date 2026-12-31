import Foundation
import Testing
@testable import SiteSpoolCore

private let base = URL(string: "https://ex.com/a/b.html")!

@Test func resolvesURLs() {
    let cases: [(String, String?)] = [
        ("c.html", "https://ex.com/a/c.html"), ("../../../x", "https://ex.com/x"), ("//CDN.com:443/x", "https://cdn.com/x"),
        (" /sp ace?q=a b|c ", "https://ex.com/sp%20ace?q=a%20b%7Cc"), ("/100%", "https://ex.com/100%25"), ("/%7Ex%zz", "https://ex.com/%7Ex%25zz"),
        ("?p=2", "https://ex.com/a/b.html?p=2"), ("#x", nil), ("", nil), ("mailto:a@b", nil), ("JavaScript:void(0)", nil), ("data:x,y", nil),
        ("http://u:p@ex.com", "http://ex.com/"), ("/é#f", "https://ex.com/%C3%A9"), ("\\dir\\f", "https://ex.com/dir/f"),
        ("https://ex.com/a/../b/./c", "https://ex.com/b/c"), ("/a[1].png", "https://ex.com/a%5B1%5D.png"), ("ftp://x/y", nil),
    ]
    for (raw, want) in cases { #expect(URLTools.resolve(raw, base: base)?.absoluteString == want, "\(raw)") }
}

@Test func acceptsTypedURLs() {
    #expect(URLTools.userURL(" example.com/docs ")?.absoluteString == "https://example.com/docs")
    #expect(URLTools.userURL("http://x.org")?.absoluteString == "http://x.org/")
    #expect(URLTools.userURL("localhost:8080/x")?.absoluteString == "https://localhost:8080/x")
    for bad in ["", "hello", "file:///etc/passwd", "ftp://a.b", "two words"] { #expect(URLTools.userURL(bad) == nil, "\(bad)") }
}

@Test func recognizesPrivateHosts() {
    for h in ["localhost", "nas", "printer.local", "10.1.2.3", "172.20.0.1", "192.168.0.1", "127.0.0.1", "169.254.169.254", "[::1]"] { #expect(URLTools.isPrivateHost(h), "\(h)") }
    for h in ["example.com", "172.32.0.1", "8.8.8.8", "10.example.com"] { #expect(!URLTools.isPrivateHost(h), "\(h)") }
}

@Test func scansHTML() {
    let page = """
    <!doctype html><HEAD><base href="/r/"><link rel=stylesheet href=s.css><meta name=robots content="noindex, NoFollow"></HEAD>
    <a href='x?a=1&amp;b=2'>x</a><a href=y/>y</a><img srcset="a.png, b,c.png 2x"><!-- <a href=z> --><style>i{background:url(q.png)}</style>
    <script>"<a href='no'>"</script><a title="a > b" href="ok">
    """
    let s = HTMLScanner(Array(page.utf8), encoding: .utf8).scan()
    #expect(s.attributes.map(\.value) == ["s.css", "x?a=1&b=2", "y/", "a.png, b,c.png 2x", "ok"])
    #expect(s.baseHref == "/r/" && s.robotsNofollow && s.styleBlocks.count == 1)
    #expect(HTMLScanner.urls(in: "a.png, b,c.png 2x,d.png", form: .srcset) == ["a.png", "b,c.png", "d.png"])
    #expect(HTMLScanner.urls(in: "0; URL='/next'", form: .metaRefresh) == ["/next"])
}

@Test func survivesBrokenHTML() {
    for s in ["<", "<a", "<a href=", "<a href=\"x", "<!--", "<!", "</", "<a =x>", "<script>", "<style>a{b:url(", "<a href='x'", "<>", "<!-->", "\u{0}<p"] {
        _ = HTMLScanner(Array(s.utf8), encoding: .utf8, scanComments: true).scan()
        #expect(CSSRewriter.rewrite(Array(s.utf8), decode: { String(decoding: $0, as: UTF8.self) }) { _ in nil } == Array(s.utf8))
    }
    var seed: UInt64 = 42
    let pieces = ["<a ", "href", "=", "\"", "'", ">", "<!--", "-->", "url(", ")", "\\", "@import ", "<style>", "</style>", " ", "x", "é", "/*", "*/", "<"]
    for _ in 0..<3000 {
        var s = ""
        for _ in 0..<12 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; s += pieces[Int(seed >> 33) % pieces.count] }
        let b = Array(s.utf8)
        _ = HTMLScanner(b, encoding: .utf8, scanComments: true).scan()
        #expect(CSSRewriter.rewrite(b, decode: { String(decoding: $0, as: UTF8.self) }) { _ in nil } == b)
    }
}

@Test func rewritesCSS() {
    let css = #"@import 'a.css';@namespace url(n);.x{b:url( a\ b.png );c:"url(no)"}/*url(no)*/.y{b:url("c.png")}"#
    var seen: [String] = []
    let out = CSSRewriter.rewrite(Array(css.utf8), decode: { String(decoding: $0, as: UTF8.self) }) { seen.append($0); return "N" }
    #expect(seen == ["a.css", "a b.png", "c.png"])
    #expect(String(decoding: out, as: UTF8.self) == #"@import "N";@namespace url(n);.x{b:url("N");c:"url(no)"}/*url(no)*/.y{b:url("N")}"#)
}

@Test func followsRobotsRules() {
    let r = RobotsTxt("""
    User-agent: other
    Disallow: /
    User-agent: *
    Disallow: /private
    Allow: /private/ok
    Disallow: /*.pdf$
    Crawl-delay: 2
    Sitemap: https://ex.com/s.xml
    """)
    func ok(_ p: String) -> Bool { r.allows(URL(string: "https://ex.com" + p)!) }
    #expect(ok("/") && !ok("/private/x") && ok("/private/ok/1") && !ok("/a.pdf") && ok("/a.pdf?x"))
    #expect(r.crawlDelay == 2 && r.sitemaps == ["https://ex.com/s.xml"])
    #expect(!RobotsTxt("User-agent: SiteSpool\nUser-agent: b\nDisallow: /x").allows(URL(string: "https://e.com/x")!))
}

@Test func mapsPaths() {
    func p(_ u: String, _ t: String = "text/html", _ name: String? = nil) -> String {
        PathMapper.components(URL(string: u)!, type: t, suggestedName: name).joined(separator: "/")
    }
    #expect(p("https://e.com/") == "e.com/index.html")
    #expect(p("https://e.com:8080/a/b") == "e.com_8080/a/b.html")
    #expect(p("https://e.com/v1.2") == "e.com/v1.2.html")
    #expect(p("https://e.com/x.php?id=3&t=a/b") == "e.com/x.php_id=3&t=a_b.html")
    #expect(p("https://e.com/s.css?v=2", "text/css") == "e.com/s_v=2.css")
    #expect(p("https://e.com/img.php", "image/png") == "e.com/img.php.png")
    #expect(p("https://e.com/dl", "application/pdf", "../../etc/x.pdf") == "e.com/.._.._etc_x.pdf")
    #expect(p("https://e.com/a%2F..%2Fb", "image/png") == "e.com/a_.._b.png")
    let long = p("https://e.com/" + String(repeating: "x", count: 400) + "?" + String(repeating: "q", count: 400))
    #expect(long.split(separator: "/").allSatisfy { $0.utf8.count <= 255 } && long.hasSuffix(".html"))

    var m = PathMapper()
    let a = m.allocate(URL(string: "https://e.com/A.html")!, type: "text/html")
    let b = m.allocate(URL(string: "https://e.com/a.html")!, type: "text/html")
    #expect(a == "e.com/A.html" && b == "e.com/a-2.html")
    _ = m.allocate(URL(string: "https://e.com/f")!, type: "x/y")
    #expect(m.allocate(URL(string: "https://e.com/f/g.html")!, type: "text/html") == "e.com/f_dir/g.html")
    _ = m.allocate(URL(string: "https://e.com/d/g.html")!, type: "text/html")
    #expect(m.allocate(URL(string: "https://e.com/d")!, type: "x/y") == "e.com/d-2")
    #expect(PathMapper.relativeLink(from: "e.com/a/b.html", to: "c.com/x y#1.png") == "../../c.com/x%20y%231.png")
    #expect(PathMapper.relativeLink(from: "e.com/a/b.html", to: "e.com/a/c.html") == "c.html")
    #expect(PathMapper.resolve(link: "../../c.com/x%20y%231.png", from: "e.com/a/b.html") == "c.com/x y#1.png")
    #expect(!PathMapper.isSafe("a/../b") && !PathMapper.isSafe("/a") && !PathMapper.isSafe("a//b") && PathMapper.isSafe("a/..b"))
}

@Test func appliesURLPolicy() {
    func policy(_ c: URLConstraint, _ start: String = "https://www.ex.com/docs/i.html", _ change: (inout CrawlSettings) -> Void = { _ in }) -> LinkPolicy {
        var s = CrawlSettings(); s.constraint = c; change(&s)
        return LinkPolicy(settings: s, start: URL(string: start)!)
    }
    func ok(_ p: LinkPolicy, _ u: String, page: Bool = true, inside: Bool = true) -> Bool {
        p.rejection(URL(string: u)!, isPage: page, nofollow: false, level: 2, fromInside: inside) == nil
    }
    #expect(ok(policy(.host), "https://www.ex.com/x") && !ok(policy(.host), "https://ex.com/x") && ok(policy(.host), "https://cdn.com/x.png", page: false))
    #expect(ok(policy(.subdomains), "https://a.ex.com/x") && !ok(policy(.subdomains), "https://notex.com/x"))
    #expect(ok(policy(.directory), "https://www.ex.com/docs/a/b") && !ok(policy(.directory), "https://www.ex.com/docs2"))
    #expect(ok(policy(.directory, "https://www.ex.com/docs"), "https://www.ex.com/docs/a") && !ok(policy(.directory, "https://www.ex.com/docs"), "https://www.ex.com/docs2"))
    #expect(ok(policy(.hostPlusOne), "https://o.com/") && !ok(policy(.hostPlusOne), "https://o.com/", inside: false))
    #expect(!ok(policy(.none), "http://192.168.1.1/reboot", page: false) && !ok(policy(.none), "https://ex.com/account/logout?x"))
    #expect(ok(policy(.none), "https://ex.com/blogout"))
    let p = policy(.host) { $0.includePatterns = ["https://o.com/in/"]; $0.excludePatterns = [#"re:\.zip$"#, "secret", "re:("] }
    #expect(ok(p, "https://o.com/in/x") && !ok(p, "https://www.ex.com/a.zip") && !ok(p, "https://www.ex.com/Secret") && p.invalidPatterns == ["re:("])
}

@Test func decodesOldSettings() throws {
    let s = try CrawlSettings.decode(Data(#"{"maxLevels":-4,"connections":99,"unknown":true}"#.utf8))
    #expect(s.maxLevels == 1 && s.connections == 16 && s.constraint == .host)
    var t = CrawlSettings(); t.patterns = [PatternRule(pattern: "x")]; t.typeCategories = [.images]
    #expect(try CrawlSettings.decode(JSONEncoder().encode(t)) == t)
    #expect(throws: (any Error).self) { try CrawlSettings.decode(Data("[]".utf8)) }
}

@Test func filtersTypes() {
    var s = CrawlSettings(); s.typeFilter = .allow; s.typeCategories = [.images]; s.customTypes = ["font/*", "application/json"]
    #expect(MediaTypes.isWanted("image/png", s) && MediaTypes.isWanted("font/woff2", s) && MediaTypes.isWanted("application/json", s) && !MediaTypes.isWanted("video/mp4", s))
    s.typeFilter = .disallow
    #expect(!MediaTypes.isWanted("image/png", s) && MediaTypes.isWanted("video/mp4", s))
}

@Test func parsesDatesAndEntities() {
    #expect(TextTools.httpDate("Wed, 01 Jan 2025 10:00:00 GMT")?.timeIntervalSince1970 == 1_735_725_600)
    #expect(TextTools.decodeEntities("a&amp;b&#x41;&#66;&copy=1&bad;&") == "a&bAB&copy=1&bad;&")
}
