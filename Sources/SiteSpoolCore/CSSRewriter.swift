import Foundation

/// Finds and replaces URLs in CSS. Everything else is copied byte for byte.
enum CSSRewriter {
    /// Calls `map` with each URL. When it returns a string, that replaces the URL.
    static func rewrite(_ css: [UInt8], decode: (ArraySlice<UInt8>) -> String, map: (String) -> String?) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(css.count + 64)
        let n = css.count
        var i = 0
        var copied = 0
        var afterImport = false
        var inNamespace = false

        func flush(to end: Int) { out += css[copied..<end]; copied = end }
        func isIdent(_ b: UInt8) -> Bool {
            (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || b == 45 || b == 95 || b >= 0x80
        }
        func matches(_ word: String, at p: Int) -> Bool {
            let w = Array(word.utf8)
            guard p + w.count <= n else { return false }
            for k in 0..<w.count where css[p + k] | 0x20 != w[k] | 0x20 { return false }
            return true
        }
        /// Index of the closing quote, or n.
        func stringEnd(from p: Int, quote: UInt8) -> Int {
            var j = p
            while j < n, css[j] != quote {
                if css[j] == 0x0A { return j }
                j += css[j] == 0x5C ? 2 : 1
            }
            return min(j, n)
        }

        while i < n {
            let b = css[i]
            switch b {
            case UInt8(ascii: "/") where i + 1 < n && css[i + 1] == UInt8(ascii: "*"):
                i += 2
                while i < n, !(css[i] == UInt8(ascii: "*") && i + 1 < n && css[i + 1] == UInt8(ascii: "/")) { i += 1 }
                i = min(n, i + 2)
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                let end = stringEnd(from: i + 1, quote: b)
                if afterImport, !inNamespace, end > i + 1, let new = map(unescape(decode(css[(i + 1)..<end]))) {
                    flush(to: i)
                    out += Array("\"\(new)\"".utf8)
                    copied = min(n, end + 1)
                }
                afterImport = false
                i = min(n, end + 1)
            case UInt8(ascii: "@"):
                afterImport = matches("import", at: i + 1)
                inNamespace = matches("namespace", at: i + 1)
                i += 1
            case UInt8(ascii: ";"), UInt8(ascii: "{"):
                afterImport = false
                inNamespace = false
                i += 1
            case UInt8(ascii: "u"), UInt8(ascii: "U"):
                guard matches("url(", at: i), i == 0 || !isIdent(css[i - 1]) else { i += 1; continue }
                let start = i
                var p = i + 4
                while p < n, css[p] <= 0x20 { p += 1 }
                guard p < n else { i = n; continue }
                var valueStart = p, valueEnd = p, close = p
                if css[p] == UInt8(ascii: "\"") || css[p] == UInt8(ascii: "'") {
                    valueStart = p + 1
                    valueEnd = stringEnd(from: valueStart, quote: css[p])
                    close = min(n, valueEnd + 1)
                    while close < n, css[close] <= 0x20 { close += 1 }
                } else {
                    while p < n, css[p] != UInt8(ascii: ")") { p += css[p] == 0x5C ? 2 : 1 }
                    p = min(p, n)
                    valueEnd = p
                    while valueEnd > valueStart, css[valueEnd - 1] <= 0x20 { valueEnd -= 1 }
                    close = p
                }
                guard close < n, css[close] == UInt8(ascii: ")") else { i = max(start + 4, close); continue }
                if !inNamespace, valueEnd > valueStart, let new = map(unescape(decode(css[valueStart..<valueEnd]))) {
                    flush(to: start)
                    out += Array("url(\"\(new)\")".utf8)
                    copied = close + 1
                }
                afterImport = false
                i = close + 1
            default:
                i += 1
            }
        }
        flush(to: n)
        return out
    }

    /// Resolves CSS backslash escapes.
    private static func unescape(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = String.UnicodeScalarView()
        let u = Array(s.unicodeScalars)
        var i = 0
        while i < u.count {
            guard u[i] == "\\", i + 1 < u.count else { out.append(u[i]); i += 1; continue }
            var j = i + 1
            var hex = ""
            while j < u.count, hex.count < 6, u[j].isASCII, URLTools.isHex(UInt8(u[j].value)) { hex.unicodeScalars.append(u[j]); j += 1 }
            if hex.isEmpty {
                out.append(u[i + 1])
                i += 2
            } else {
                if let v = UInt32(hex, radix: 16), let s = Unicode.Scalar(v) { out.append(s) }
                if j < u.count, u[j] == " " { j += 1 }
                i = j
            }
        }
        return String(out)
    }
}
