import Foundation

/// What was downloaded, so a later run can update or continue without starting over.
/// Stored next to the files it describes.
struct Manifest: Codable, Sendable {
    static let fileName = PathMapper.reservedPrefix + ".json"

    struct Record: Codable, Sendable {
        var path: String
        var type: String
        var charset: String?
        var etag: String?
        var modified: String?
        var size: Int64
        var links: [Int] = []          // urlIndex << 2 | nofollow << 1 | isPage
        var localized = false
        var hasRemoteLinks = false     // some links weren't local at the last localization
    }

    var version = 1
    private(set) var urls: [String] = []
    var records: [String: Record] = [:]
    var aliases: [String: String] = [:]    // redirects
    private var index: [String: Int] = [:]

    private enum CodingKeys: String, CodingKey { case version, urls, records, aliases }

    init() {}

    static func load(_ file: URL) -> Manifest? {
        guard let data = try? Data(contentsOf: file), var m = try? JSONDecoder().decode(Manifest.self, from: data), m.version == 1 else { return nil }
        let count = m.urls.count
        m.records = m.records.filter { r in
            PathMapper.isSafe(r.value.path) && r.value.links.allSatisfy { $0 >= 0 && $0 >> 2 < count }
        }
        for (i, u) in m.urls.enumerated() { m.index[u] = i }
        return m
    }

    func save(_ file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }

    mutating func pack(_ link: FoundLink) -> Int {
        let s = link.url.absoluteString
        let i = index[s] ?? { urls.append(s); index[s] = urls.count - 1; return urls.count - 1 }()
        return i << 2 | (link.nofollow ? 2 : 0) | (link.isPage ? 1 : 0)
    }

    func unpack(_ v: Int) -> FoundLink? {
        URL(string: urls[v >> 2]).map { FoundLink(url: $0, isPage: v & 1 == 1, nofollow: v & 2 == 2) }
    }

    /// The stored path of a URL, following redirects.
    func path(for url: String) -> String? {
        var u = url
        for _ in 0..<10 {
            if let r = records[u] { return r.path }
            guard let next = aliases[u] else { return nil }
            u = next
        }
        return nil
    }
}

struct FoundLink: Sendable {
    var url: URL
    var isPage: Bool
    var nofollow: Bool
}
