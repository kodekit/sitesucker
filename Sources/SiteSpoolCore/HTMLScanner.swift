import Foundation

public enum LinkKind: Sendable {
    case page        // a link to follow, one level deeper
    case support     // needed to show the page: images, style sheets, scripts
    case reference   // never downloaded, only made absolute
}

enum ValueForm { case url, srcset, css, metaRefresh }

/// An attribute that holds one or more URLs.
struct LinkAttribute {
    var range: Range<Int>            // the value, including quotes
    var value: String                // decoded
    var form: ValueForm
    var kind: LinkKind
    var nofollow = false
    var dropWhenLocal: [Range<Int>] = []   // integrity/crossorigin break local files
}

struct HTMLScan {
    var attributes: [LinkAttribute] = []
    var styleBlocks: [Range<Int>] = []
    var baseHref: String?
    var baseRange: Range<Int>?
    var policyRanges: [Range<Int>] = []    // Content-Security-Policy <meta> values
    var robotsNofollow = false
    var declaresCharset = false
    var charsetInsertion = 0
    var commentURLs: [String] = []
}

/// A forgiving, linear-time HTML tokenizer that works on bytes, so that untouched
/// parts of a page can be written back exactly as they were.
struct HTMLScanner {
    private struct Attribute {
        var name: String
        var full: Range<Int>
        var outer: Range<Int>?
        var inner: Range<Int>?
    }

    let bytes: [UInt8]
    let encoding: String.Encoding
    let dataAttributes: Set<String>
    let scanComments: Bool

    init(_ bytes: [UInt8], encoding: String.Encoding, dataAttributes: [String] = [], scanComments: Bool = false) {
        self.bytes = bytes
        self.encoding = encoding
        self.dataAttributes = Set(dataAttributes.map { $0.lowercased() })
        self.scanComments = scanComments
    }

    private static let rawText: Set<String> = ["script", "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes"]

    func scan() -> HTMLScan {
        var result = HTMLScan()
        let n = bytes.count
        var i = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        result.charsetInsertion = i
        var sawHead = false

        while i < n {
            guard bytes[i] == UInt8(ascii: "<"), i + 1 < n else { i += 1; continue }
            let c = bytes[i + 1]
            if c == UInt8(ascii: "!") {
                if matches("<!--", at: i) {
                    let end = commentEnd(from: i + 4)
                    if scanComments { result.commentURLs += Self.plainURLs(in: text(i + 4..<max(i + 4, end - 3))) }
                    i = end
                } else {
                    i = skip(to: UInt8(ascii: ">"), from: i)
                    if !sawHead { result.charsetInsertion = i }
                }
            } else if c == UInt8(ascii: "/") || c == UInt8(ascii: "?") {
                i = skip(to: UInt8(ascii: ">"), from: i)
            } else if isLetter(c) {
                guard let (name, attributes, end) = parseTag(at: i + 1) else { break }
                i = end
                if name == "head" { sawHead = true; result.charsetInsertion = end }
                if name == "html", !sawHead { result.charsetInsertion = end }
                handle(name, attributes, &result)
                if Self.rawText.contains(name) {
                    let close = rawTextEnd(name, from: i)
                    if name == "style" { result.styleBlocks.append(i..<close) }
                    i = close
                }
            } else {
                i += 1
            }
        }
        return result
    }

    // MARK: Tokenizing

    private func isLetter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
    private func isSpace(_ b: UInt8) -> Bool { b == 0x20 || (0x09...0x0D).contains(b) }

    private func matches(_ word: String, at p: Int) -> Bool {
        var k = p
        for w in word.utf8 {
            guard k < bytes.count else { return false }
            let b = bytes[k]
            guard b == w || (isLetter(b) && b | 0x20 == w) else { return false }
            k += 1
        }
        return true
    }

    private func skip(to b: UInt8, from p: Int) -> Int {
        var j = p
        while j < bytes.count, bytes[j] != b { j += 1 }
        return min(bytes.count, j + 1)
    }

    private func commentEnd(from p: Int) -> Int {
        if p < bytes.count, bytes[p] == UInt8(ascii: ">") { return p + 1 }
        var j = p
        while j < bytes.count {
            if bytes[j] == UInt8(ascii: "-"), matches("-->", at: j) { return j + 3 }
            j += 1
        }
        return bytes.count
    }

    private func rawTextEnd(_ name: String, from p: Int) -> Int {
        var j = p
        while j < bytes.count {
            if bytes[j] == UInt8(ascii: "<"), matches("</" + name, at: j) { return j }
            j += 1
        }
        return bytes.count
    }

    private func parseTag(at start: Int) -> (String, [Attribute], Int)? {
        let n = bytes.count
        var i = start
        while i < n, !isSpace(bytes[i]), bytes[i] != UInt8(ascii: "/"), bytes[i] != UInt8(ascii: ">") { i += 1 }
        let name = String(decoding: bytes[start..<i], as: UTF8.self).lowercased()
        var attributes: [Attribute] = []
        while true {
            while i < n, isSpace(bytes[i]) || bytes[i] == UInt8(ascii: "/") { i += 1 }
            guard i < n else { return nil }
            if bytes[i] == UInt8(ascii: ">") { return (name, attributes, i + 1) }
            let nameStart = i
            i += 1
            while i < n, !isSpace(bytes[i]), bytes[i] != UInt8(ascii: "/"), bytes[i] != UInt8(ascii: ">"), bytes[i] != UInt8(ascii: "=") { i += 1 }
            var a = Attribute(name: String(decoding: bytes[nameStart..<i], as: UTF8.self).lowercased(), full: nameStart..<i)
            var j = i
            while j < n, isSpace(bytes[j]) { j += 1 }
            if j < n, bytes[j] == UInt8(ascii: "=") {
                j += 1
                while j < n, isSpace(bytes[j]) { j += 1 }
                guard j < n else { return nil }
                let q = bytes[j]
                if q == UInt8(ascii: "\"") || q == UInt8(ascii: "'") {
                    var e = j + 1
                    while e < n, bytes[e] != q { e += 1 }
                    guard e < n else { return nil }
                    a.outer = j..<(e + 1)
                    a.inner = (j + 1)..<e
                    i = e + 1
                } else {
                    var e = j
                    while e < n, !isSpace(bytes[e]), bytes[e] != UInt8(ascii: ">") { e += 1 }
                    a.outer = j..<e
                    a.inner = j..<e
                    i = e
                }
                a.full = nameStart..<i
            }
            // Browsers keep the first of duplicate attributes.
            if !attributes.contains(where: { $0.name == a.name }) { attributes.append(a) }
        }
    }

    private func text(_ r: Range<Int>) -> String { TextTools.decode(bytes[r], encoding) }

    // MARK: Meaning

    private func handle(_ tag: String, _ attributes: [Attribute], _ result: inout HTMLScan) {
        func find(_ name: String) -> Attribute? { attributes.first { $0.name == name } }
        func value(_ name: String) -> String? {
            find(name)?.inner.map { TextTools.decodeEntities(text($0)) }
        }
        func words(_ name: String) -> Set<String> {
            Set((value(name) ?? "").lowercased().split(whereSeparator: { $0 == " " || $0 == "," || $0.isNewline || $0 == "\t" }).map(String.init))
        }
        func add(_ name: String, _ form: ValueForm = .url, _ kind: LinkKind = .support, nofollow: Bool = false, drop: Bool = false) {
            guard let outer = find(name)?.outer, let v = value(name), !v.isEmpty else { return }
            let extras = drop ? attributes.filter { $0.name == "integrity" || $0.name == "crossorigin" }.map(\.full) : []
            result.attributes.append(LinkAttribute(range: outer, value: v, form: form, kind: kind, nofollow: nofollow, dropWhenLocal: extras))
        }

        switch tag {
        case "a", "area":
            let nofollow = words("rel").contains("nofollow")
            add("href", .url, .page, nofollow: nofollow)
            add("xlink:href", .url, .page, nofollow: nofollow)
        case "iframe", "frame":
            add("src", .url, .page)
        case "form":
            add("action", .url, .reference)
        case "base":
            if result.baseHref == nil, let a = find("href"), let outer = a.outer {
                result.baseHref = value("href")
                result.baseRange = outer
            }
        case "link":
            let rel = words("rel")
            if !rel.isDisjoint(with: ["dns-prefetch", "preconnect", "pingback", "edituri", "canonical", "shortlink", "search", "wlwmanifest", "author", "license", "profile", "https://api.w.org/"]) {
                add("href", .url, .reference)
            } else if !rel.isDisjoint(with: ["next", "prev", "alternate", "prerender", "prefetch"]), !rel.contains("stylesheet") {
                add("href", .url, .page)
            } else {
                add("href", drop: true)
                add("imagesrcset", .srcset)
            }
        case "img", "source", "video", "audio", "track", "embed", "input", "image", "use", "feimage", "script", "object", "body",
             "table", "td", "th", "tr", "amp-img", "amp-video":
            add("src", drop: tag == "script" || tag == "img" || tag == "video" || tag == "audio")
            add("srcset", .srcset)
            add("poster")
            add("background")
            if tag == "object" { add("data") }
            if tag == "image" || tag == "use" || tag == "feimage" { add("href"); add("xlink:href") }
        case "meta":
            if find("charset") != nil { result.declaresCharset = true }
            let content = value("content") ?? ""
            switch value("http-equiv")?.lowercased() {
            case "refresh": add("content", .metaRefresh, .page)
            case "content-type" where content.lowercased().contains("charset"): result.declaresCharset = true
            case "content-security-policy": if let r = find("content")?.outer { result.policyRanges.append(r) }
            default: break
            }
            if let name = value("name")?.lowercased(), name == "robots" || name == "sitespool",
               !words("content").isDisjoint(with: ["nofollow", "none"]) {
                result.robotsNofollow = true
            }
        default: break
        }

        for a in attributes {
            if a.name == "style" {
                add("style", .css)
            } else if dataAttributes.contains(a.name) {
                add(a.name, a.name.hasSuffix("srcset") ? .srcset : .url)
            }
        }
    }

    // MARK: Values with several URLs

    /// Rewrites every URL inside an attribute value. `map` returning nil keeps a URL as it is.
    static func rewrite(_ value: String, form: ValueForm, map: (String) -> String?) -> String {
        switch form {
        case .url:
            return map(value) ?? value
        case .css:
            let out = CSSRewriter.rewrite(Array(value.utf8), decode: { String(decoding: $0, as: UTF8.self) }, map: map)
            return String(decoding: out, as: UTF8.self)
        case .metaRefresh:
            guard let r = value.range(of: #"^\s*[\d.]*\s*[;,]?\s*url\s*=\s*"#, options: [.regularExpression, .caseInsensitive]) else { return value }
            let target = value[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'"))
            return map(target).map { value[r] + $0 } ?? value
        case .srcset:
            return rewriteSrcset(value, map)
        }
    }

    private static func rewriteSrcset(_ value: String, _ map: (String) -> String?) -> String {
        let s = Array(value.unicodeScalars)
        func isSpace(_ u: Unicode.Scalar) -> Bool { u.value == 0x20 || (0x09...0x0D).contains(u.value) }
        func string(_ r: Range<Int>) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: s[r]); return String(v) }
        var parts: [String] = []
        var i = 0
        while i < s.count {
            while i < s.count, isSpace(s[i]) || s[i] == "," { i += 1 }
            guard i < s.count else { break }
            let start = i
            while i < s.count, !isSpace(s[i]) { i += 1 }
            var end = i
            var descriptor = ""
            if s[end - 1] == "," {
                while end > start, s[end - 1] == "," { end -= 1 }
            } else {
                let d = i
                while i < s.count, s[i] != "," { i += 1 }
                descriptor = string(d..<i).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard end > start else { continue }
            let url = string(start..<end)
            parts.append((map(url) ?? url) + (descriptor.isEmpty ? "" : " " + descriptor))
        }
        return parts.joined(separator: ", ")
    }

    static func urls(in value: String, form: ValueForm) -> [String] {
        var found: [String] = []
        _ = rewrite(value, form: form) { found.append($0); return nil }
        return found
    }

    /// Absolute URLs in plain text.
    static func plainURLs(in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"https?://[^\s"'<>()\\]+"#, options: .caseInsensitive) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { text[$0].trimmingCharacters(in: CharacterSet(charactersIn: ".,;")) }
        }.map(TextTools.decodeEntities)
    }
}
