import Foundation

/// Chooses where each URL is stored, relative to the destination folder.
///
/// Guarantees: no path leaves the destination; two URLs never share a file, even on a
/// case-insensitive volume; a file and a folder never claim the same name.
struct PathMapper {
    static let reservedPrefix = ".sitespool"
    private var files: [String: String] = [:]   // key(path) -> URL
    private var folders: Set<String> = []

    private static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    mutating func register(_ path: String, for url: String) {
        files[Self.key(path)] = url
        var parts = path.split(separator: "/")
        while parts.count > 1 {
            parts.removeLast()
            guard folders.insert(Self.key(parts.joined(separator: "/"))).inserted else { break }
        }
    }

    mutating func allocate(_ url: URL, type: String, suggestedName: String? = nil) -> String {
        let id = url.absoluteString
        var parts = Self.components(url, type: type, suggestedName: suggestedName)
        if parts.joined(separator: "/").utf8.count > 700 {
            let ext = (parts.last! as NSString).pathExtension
            parts = [parts[0], "_long", TextTools.hash(id) + (ext.isEmpty ? "" : "." + ext)]
        }
        // Folders must not collide with existing files.
        for i in 0..<(parts.count - 1) {
            while files[Self.key(parts[0...i].joined(separator: "/"))] != nil { parts[i] += "_dir" }
        }
        let folder = parts.dropLast().joined(separator: "/")
        let name = parts.last! as NSString
        var candidate = folder + "/" + parts.last!
        var n = 2
        while folders.contains(Self.key(candidate)) || (files[Self.key(candidate)].map { $0 != id } ?? false) {
            let ext = name.pathExtension
            candidate = folder + "/" + name.deletingPathExtension + "-\(n)" + (ext.isEmpty ? "" : "." + ext)
            n += 1
        }
        register(candidate, for: id)
        return candidate
    }

    static func hostFolder(_ url: URL) -> String {
        sanitize((url.host ?? "unknown").lowercased() + (url.port.map { "_\($0)" } ?? ""))
    }

    static func components(_ url: URL, type: String, suggestedName: String?) -> [String] {
        let c = URLComponents(url: url, resolvingAgainstBaseURL: true)
        let path = c?.percentEncodedPath ?? "/"
        // Split before decoding so that "%2F" can't create folders.
        var parts = path.split(separator: "/").map { sanitize($0.removingPercentEncoding ?? String($0)) }
        var name = path.hasSuffix("/") || parts.isEmpty ? "index" : parts.removeLast()
        if let suggestedName, !suggestedName.isEmpty { name = sanitize(suggestedName) }

        var stem = (name as NSString).deletingPathExtension
        var ext = (name as NSString).pathExtension
        // "v1.2" or "Mr. Smith" doesn't have an extension.
        if stem.isEmpty || ext.count > 11 || ext.allSatisfy(\.isNumber) || !ext.allSatisfy({ $0.isLetter || $0.isNumber }) { stem = name; ext = "" }
        let low = ext.lowercased()
        let typeExt = MediaTypes.extensions[type] ?? ""
        if MediaTypes.isHTML(type) {
            if !MediaTypes.htmlExtensions.contains(low) { stem = ext.isEmpty ? stem : stem + "." + ext; ext = "html" }
        } else if ext.isEmpty {
            ext = typeExt
        } else if !typeExt.isEmpty, MediaTypes.dynamicExtensions.contains(low) || MediaTypes.htmlExtensions.contains(low) {
            stem += "." + ext
            ext = typeExt
        }
        if let query = c?.percentEncodedQuery, !query.isEmpty, suggestedName == nil {
            stem += "_" + (query.utf8.count > 80 ? TextTools.hash(query) : sanitize(query.removingPercentEncoding ?? query))
        }
        let full = ext.isEmpty ? stem : stem + "." + ext
        if full.utf8.count > 200 {
            stem = truncate(stem, 150) + "_" + TextTools.hash(full)
            if ext.utf8.count > 20 { ext = "" }
        }
        return [hostFolder(url)] + parts.map { $0.utf8.count > 200 ? truncate($0, 150) + "_" + TextTools.hash($0) : $0 }
            + [ext.isEmpty ? stem : stem + "." + ext]
    }

    private static func truncate(_ s: String, _ limit: Int) -> String {
        var t = s
        while t.utf8.count > limit { t.removeLast() }
        return t
    }

    /// Makes one safe path component, valid on APFS and exFAT.
    static func sanitize(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            let bad = "/\\:*?\"<>|".unicodeScalars.contains(u) || u.properties.generalCategory == .control || u.properties.generalCategory == .format
            out.append(bad ? "_" : u)
        }
        var t = String(out)
        while let last = t.last, last == "." || last == " " { t.removeLast(); t += "_" }
        if t.isEmpty { t = "_" }
        if t.lowercased().hasPrefix(reservedPrefix) { t = "_" + t }
        return t
    }

    /// Accepts only relative paths that stay inside the destination.
    static func isSafe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// A percent-encoded link from one stored file to another.
    static func relativeLink(from: String, to: String) -> String {
        let a = from.split(separator: "/").dropLast()
        let b = to.split(separator: "/")
        var common = 0
        while common < a.count, common < b.count - 1, a[common] == b[common] { common += 1 }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~=+@")
        return (Array(repeating: "..", count: a.count - common)
            + b[common...].map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }).joined(separator: "/")
    }

    /// The stored path a relative link points at, or nil if it leaves the destination.
    static func resolve(link: String, from: String) -> String? {
        let clean = link.prefix { $0 != "#" && $0 != "?" }
        guard !clean.isEmpty, !clean.hasPrefix("/"), URLTools.scheme(of: String(clean)) == nil else { return nil }
        var parts = from.split(separator: "/").dropLast().map(String.init)
        for p in clean.split(separator: "/") {
            if p == ".." { guard !parts.isEmpty else { return nil }; parts.removeLast() }
            else if p != "." { parts.append(p.removingPercentEncoding ?? String(p)) }
        }
        return parts.joined(separator: "/")
    }
}
