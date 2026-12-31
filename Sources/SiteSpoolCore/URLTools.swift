import Foundation

public enum URLTools {
    /// Turns what a person types ("example.com/docs") into a normalized http(s) URL.
    public static func userURL(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let lower = t.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            // Reject other schemes, but accept "host:8080/path".
            if t.contains("://") { return nil }
            t = "https://" + t
        }
        guard let url = resolve(t, base: nil), let host = url.host, !host.isEmpty, !host.contains(" ") else { return nil }
        guard host.contains(".") || host.contains(":") || host == "localhost" else { return nil }
        return url
    }

    /// Resolves a link found in a document. Returns nil for links that can't be downloaded
    /// (fragments, mailto:, javascript:, data: and so on). The fragment is removed.
    public static func resolve(_ raw: String, base: URL?) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text.unicodeScalars.removeAll { $0 == "\n" || $0 == "\r" || $0 == "\t" }
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        guard !text.isEmpty else { return nil }
        if let scheme = scheme(of: text), scheme != "http", scheme != "https" { return nil }
        guard let url = URL(string: percentEncode(text), relativeTo: base) else { return nil }
        return normalize(url.absoluteURL)
    }

    public static func fragment(of raw: String) -> String? {
        guard let hash = raw.firstIndex(of: "#") else { return nil }
        let f = raw[raw.index(after: hash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return f.isEmpty ? nil : f
    }

    static func scheme(of text: String) -> String? {
        guard let first = text.utf8.first, isAlpha(first) else { return nil }
        var out = ""
        for b in text.utf8 {
            if b == UInt8(ascii: ":") { return out.lowercased() }
            guard isAlpha(b) || (48...57).contains(b) || b == 43 || b == 45 || b == 46 else { return nil }
            out.unicodeScalars.append(Unicode.Scalar(b))
        }
        return nil
    }

    private static func isAlpha(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }

    /// Escapes characters a browser would escape, without touching valid escapes or the host.
    private static func percentEncode(_ text: String) -> String {
        var authority = ""
        var rest = Substring(text)
        if let slashes = text.range(of: "//"), text[..<slashes.lowerBound].allSatisfy({ $0 != "/" && $0 != "?" }) {
            let end = text[slashes.upperBound...].firstIndex { $0 == "/" || $0 == "?" || $0 == "\\" } ?? text.endIndex
            authority = String(text[..<end])
            rest = text[end...]
        }
        let bytes = Array(rest.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var inQuery = false
        for (i, b) in bytes.enumerated() {
            switch b {
            case UInt8(ascii: "%"):
                if i + 2 < bytes.count, isHex(bytes[i + 1]), isHex(bytes[i + 2]) { out.append(b) } else { out += Array("%25".utf8) }
            case UInt8(ascii: "\\") where !inQuery:
                out.append(UInt8(ascii: "/"))
            case UInt8(ascii: "?"):
                inQuery = true
                out.append(b)
            default:
                if b < 0x80, isAlpha(b) || (48...57).contains(b) || "-._~!$&'()*+,;=:@/".utf8.contains(b) {
                    out.append(b)
                } else {
                    out += Array("%".utf8) + hex(b)
                }
            }
        }
        return authority + String(decoding: out, as: UTF8.self)
    }

    static func isHex(_ b: UInt8) -> Bool { (48...57).contains(b) || (65...70).contains(b) || (97...102).contains(b) }

    static func hex(_ b: UInt8) -> [UInt8] {
        let digits = Array("0123456789ABCDEF".utf8)
        return [digits[Int(b >> 4)], digits[Int(b & 15)]]
    }

    static func normalize(_ url: URL) -> URL? {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty else { return nil }
        c.scheme = scheme
        c.fragment = nil
        c.user = nil
        c.password = nil
        if (scheme == "http" && c.port == 80) || (scheme == "https" && c.port == 443) { c.port = nil }
        if let encoded = c.encodedHost { c.encodedHost = encoded.lowercased() }
        c.percentEncodedPath = removeDotSegments(c.percentEncodedPath)
        if c.percentEncodedPath.isEmpty { c.percentEncodedPath = "/" }
        return c.url
    }

    private static func removeDotSegments(_ path: String) -> String {
        guard path.contains("/.") else { return path }
        var out: [Substring] = []
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        for (i, p) in parts.enumerated() {
            let last = i == parts.count - 1
            if p == "." {
                if last { out.append("") }
            } else if p == ".." {
                if out.count > 1 { out.removeLast() }
                if last { out.append("") }
            } else {
                out.append(p)
            }
        }
        return out.joined(separator: "/")
    }

    /// "scheme://host[:port]"
    static func origin(_ url: URL) -> String {
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(url.scheme ?? "http")://\(url.host ?? "")\(port)"
    }

    /// True for names and addresses that belong to this Mac or a local network.
    public static func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.contains(":") {
            return h == "::1" || h == "::" || h.hasPrefix("fc") || h.hasPrefix("fd") || h.hasPrefix("fe8") || h.hasPrefix("::ffff:")
        }
        if !h.contains(".") || h.hasSuffix(".local") || h.hasSuffix(".localhost") || h.hasSuffix(".internal") { return true }
        let p = h.split(separator: ".").compactMap { UInt8($0) }
        guard p.count == 4 else { return false }
        return p[0] == 0 || p[0] == 10 || p[0] == 127 || (p[0] == 192 && p[1] == 168)
            || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 169 && p[1] == 254)
    }
}
