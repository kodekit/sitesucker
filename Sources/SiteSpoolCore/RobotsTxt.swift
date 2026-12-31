import Foundation

/// robots.txt rules as defined by RFC 9309, plus Crawl-delay and Sitemap.
struct RobotsTxt: Sendable {
    private struct Rule: Sendable { var allow: Bool; var pattern: String }
    private var rules: [Rule] = []
    private(set) var crawlDelay: Double?
    private(set) var sitemaps: [String] = []

    static let allowAll = RobotsTxt()
    static let disallowAll: RobotsTxt = {
        var r = RobotsTxt()
        r.rules = [Rule(allow: false, pattern: "/")]
        return r
    }()

    init() {}

    init(_ text: String, agent: String = "sitespool") {
        struct Group { var rules: [Rule] = []; var delay: Double? }
        var groups: [String: Group] = [:]
        var current: [String] = []
        var readingAgents = false
        for line in text.split(whereSeparator: \.isNewline) {
            let clean = line.prefix { $0 != "#" }
            guard let colon = clean.firstIndex(of: ":") else { continue }
            let key = clean[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = clean[clean.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "user-agent":
                if !readingAgents { current = [] }
                readingAgents = true
                let name = value.lowercased()
                current.append(name)
                if groups[name] == nil { groups[name] = Group() }
            case "allow", "disallow":
                readingAgents = false
                guard !value.isEmpty else { continue }
                for a in current { groups[a]?.rules.append(Rule(allow: key == "allow", pattern: value)) }
            case "crawl-delay":
                readingAgents = false
                for a in current { groups[a]?.delay = Double(value) }
            case "sitemap":
                sitemaps.append(value)
            default: break
            }
        }
        let group = groups[agent] ?? groups["*"]
        rules = group?.rules ?? []
        crawlDelay = group?.delay
    }

    /// The longest matching rule wins; Allow wins ties.
    func allows(_ url: URL) -> Bool {
        guard !rules.isEmpty else { return true }
        let c = URLComponents(url: url, resolvingAgainstBaseURL: true)
        let path = (c?.percentEncodedPath ?? "/") + (c?.percentEncodedQuery.map { "?" + $0 } ?? "")
        var best: (length: Int, allow: Bool) = (-1, true)
        for r in rules where Self.matches(Array(r.pattern.utf8), Array(path.utf8)) {
            let length = r.pattern.utf8.count
            if length > best.length || (length == best.length && r.allow) { best = (length, r.allow) }
        }
        return best.allow
    }

    /// Prefix match with "*" wildcards and an optional "$" anchor. No regular expressions, so
    /// a hostile file can't cause exponential matching.
    private static func matches(_ pattern: [UInt8], _ path: [UInt8]) -> Bool {
        var p = pattern
        let anchored = p.last == UInt8(ascii: "$")
        if anchored { p.removeLast() } else { p.append(UInt8(ascii: "*")) }
        var i = 0, j = 0, star = -1, mark = 0
        while j < path.count {
            if i < p.count, p[i] == UInt8(ascii: "*") { star = i; mark = j; i += 1 }
            else if i < p.count, p[i] == path[j] { i += 1; j += 1 }
            else if star >= 0 { i = star + 1; mark += 1; j = mark }
            else { return false }
        }
        while i < p.count, p[i] == UInt8(ascii: "*") { i += 1 }
        return i == p.count
    }
}

enum Sitemap {
    /// Returns the <loc> values of a sitemap, and whether they point at more sitemaps.
    static func parse(_ data: Data) -> (urls: [String], isIndex: Bool) {
        var data = data
        #if os(macOS)
        if data.starts(with: [0x1F, 0x8B]), let raw = gunzip(data) { data = raw }
        #endif
        let text = String(decoding: data, as: UTF8.self)
        var urls: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "<loc>"), let close = rest[open.upperBound...].range(of: "</loc>") {
            var v = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if v.hasPrefix("<![CDATA["), v.hasSuffix("]]>") { v = String(v.dropFirst(9).dropLast(3)) }
            urls.append(TextTools.decodeEntities(v))
            rest = rest[close.upperBound...]
        }
        return (urls, text.contains("<sitemapindex"))
    }

    #if os(macOS)
    private static func gunzip(_ d: Data) -> Data? {
        let b = [UInt8](d)
        guard b.count > 18, b[2] == 8 else { return nil }
        let flags = b[3]
        var i = 10
        if flags & 4 != 0 { i += 2 + Int(b[10]) + Int(b[11]) << 8 }
        for flag in [UInt8(8), 16] where flags & flag != 0 {
            while i < b.count, b[i] != 0 { i += 1 }
            i += 1
        }
        if flags & 2 != 0 { i += 2 }
        guard i < b.count - 8 else { return nil }
        return try? NSData(data: Data(b[i..<(b.count - 8)])).decompressed(using: .zlib) as Data
    }
    #endif
}
