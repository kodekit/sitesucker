import Foundation

/// Decides which discovered URLs belong to the download.
struct LinkPolicy: Sendable {
    private enum Matcher: @unchecked Sendable {   // NSRegularExpression is immutable
        case prefix(String), contains(String), regex(NSRegularExpression)
        func matches(_ s: String) -> Bool {
            switch self {
            case .prefix(let p): return s.hasPrefix(p)
            case .contains(let p): return s.range(of: p, options: .caseInsensitive) != nil
            case .regex(let r): return r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
            }
        }
    }

    private let settings: CrawlSettings
    private(set) var roots: [URL]
    private let includes: [Matcher]
    private let excludes: [Matcher]
    private let allowPrivate: Bool
    /// Patterns that couldn't be compiled.
    let invalidPatterns: [String]

    init(settings: CrawlSettings, start: URL) {
        self.settings = settings
        roots = [start]
        allowPrivate = URLTools.isPrivateHost(start.host ?? "")
        var bad: [String] = []
        func compile(_ lines: [String]) -> [Matcher] {
            lines.compactMap { line in
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { return nil }
                if t.hasPrefix("re:") {
                    guard let r = try? NSRegularExpression(pattern: String(t.dropFirst(3))) else { bad.append(t); return nil }
                    return .regex(r)
                }
                return t.hasPrefix("http://") || t.hasPrefix("https://") ? .prefix(t) : .contains(t)
            }
        }
        includes = compile(settings.includePatterns)
        excludes = compile(settings.excludePatterns)
        invalidPatterns = bad
    }

    /// The start URL redirected, so the site really lives at `url`.
    mutating func addRoot(_ url: URL) {
        if settings.constraint == .directory { roots = [url] } else { roots.append(url) }
    }

    func isInside(_ url: URL) -> Bool {
        if settings.constraint == .none { return true }
        return roots.contains { root in
            let host = url.host ?? "", rootHost = root.host ?? ""
            switch settings.constraint {
            case .none: return true
            case .host, .hostPlusOne: return host == rootHost
            case .subdomains:
                let domain = rootHost.hasPrefix("www.") ? String(rootHost.dropFirst(4)) : rootHost
                return host == domain || host.hasSuffix("." + domain)
            case .directory:
                guard host == rootHost else { return false }
                let path = root.path(percentEncoded: true)
                let last = path.split(separator: "/", omittingEmptySubsequences: false).last ?? ""
                let folder = last.isEmpty ? path : last.contains(".") ? String(path.dropLast(last.count)) : path + "/"
                return (url.path(percentEncoded: true) + "/").hasPrefix(folder)
            }
        }
    }

    private static let logout = try! NSRegularExpression(
        pattern: #"[/?&=_.-](log|sign)[-_]?(out|off)([/?&=._-]|$)"#, options: .caseInsensitive)

    /// Why a link is not downloaded, or nil if it is.
    func rejection(_ url: URL, isPage: Bool, nofollow: Bool, level: Int, fromInside: Bool) -> String? {
        let s = url.absoluteString
        if !allowPrivate, URLTools.isPrivateHost(url.host ?? "") { return "it points to a private network address" }
        if excludes.contains(where: { $0.matches(s) }) { return "it is excluded by the URL settings" }
        if !isPage, settings.includeSupportingFiles { return nil }
        if Self.logout.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil { return "it looks like a sign-out link" }
        if nofollow, !settings.ignoreNofollow { return "of a nofollow rule" }
        if isPage, settings.limitLevels, level > settings.maxLevels { return "the level limit is exceeded" }
        if includes.contains(where: { $0.matches(s) }) { return nil }
        if isInside(url) || (settings.constraint == .hostPlusOne && fromInside) { return nil }
        return "it is outside the URL constraint"
    }
}
