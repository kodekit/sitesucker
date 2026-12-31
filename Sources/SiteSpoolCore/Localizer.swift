import Foundation

/// Points the links of a stored page at the stored copies. Links to anything that wasn't
/// downloaded become absolute, so they still work online.
struct Localizer {
    let url: URL
    let path: String
    let charset: String?
    let alreadyLocalized: Bool
    let dataAttributes: [String]
    let lookup: (String) -> String?
    let isStored: (String) -> Bool

    func html(_ bytes: [UInt8]) -> (bytes: [UInt8], hasRemoteLinks: Bool) {
        let encoding = TextTools.detectEncoding(bytes, header: charset, html: true)
        let scan = HTMLScanner(bytes, encoding: encoding, dataAttributes: dataAttributes).scan()
        let base = scan.baseHref.flatMap { URLTools.resolve($0, base: url) } ?? url
        var edits: [(Range<Int>, [UInt8])] = []
        var remote = false

        for a in scan.attributes {
            var local = false
            let new = HTMLScanner.rewrite(a.value, form: a.form) { raw in
                let r = map(raw, base)
                if r.isLocal { local = true } else if r.isRemote { remote = true }
                return r.link
            }
            if local { edits += a.dropWhenLocal.map { ($0, []) } }
            guard new != a.value, let data = ("\"" + TextTools.escapeAttribute(new) + "\"").data(using: encoding) else { continue }
            edits.append((a.range, [UInt8](data)))
        }
        for r in scan.styleBlocks {
            let block = css(Array(bytes[r]), encoding: encoding, base: base)
            if block.hasRemoteLinks { remote = true }
            if block.bytes != Array(bytes[r]) { edits.append((r, block.bytes)) }
        }
        // The base would redirect local links to the website, and the policy would block them.
        if let r = scan.baseRange { edits.append((r, Array("\"\"".utf8))) }
        for r in scan.policyRanges { edits.append((r, Array("\"\"".utf8))) }
        // Encoding from an HTTP header is lost on disk, so write it into the page.
        if !scan.declaresCharset, !bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            let name = charset ?? (encoding == .utf8 ? "utf-8" : "windows-1252")
            if name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_:.".contains($0)) }) {
                edits.append((scan.charsetInsertion..<scan.charsetInsertion, Array("<meta charset=\"\(name)\">".utf8)))
            }
        }
        guard !edits.isEmpty else { return (bytes, remote) }

        edits.sort { ($0.0.lowerBound, $0.0.upperBound) < ($1.0.lowerBound, $1.0.upperBound) }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 4096)
        var at = 0
        for (r, new) in edits where r.lowerBound >= at {
            out += bytes[at..<r.lowerBound]
            out += new
            at = r.upperBound
        }
        out += bytes[at...]
        return (out, remote)
    }

    func css(_ bytes: [UInt8]) -> (bytes: [UInt8], hasRemoteLinks: Bool) {
        css(bytes, encoding: TextTools.detectEncoding(bytes, header: charset, html: false), base: url)
    }

    private func css(_ bytes: [UInt8], encoding: String.Encoding, base: URL) -> (bytes: [UInt8], hasRemoteLinks: Bool) {
        var remote = false
        let out = CSSRewriter.rewrite(bytes, decode: { TextTools.decode($0, encoding) }) { raw in
            let r = map(raw, base)
            if r.isRemote { remote = true }
            return r.link
        }
        return (out, remote)
    }

    private func map(_ raw: String, _ base: URL) -> (link: String?, isLocal: Bool, isRemote: Bool) {
        if alreadyLocalized {
            if let p = PathMapper.resolve(link: raw, from: path), isStored(p) { return (nil, true, false) }
            if URLTools.scheme(of: raw.trimmingCharacters(in: .whitespaces)) == nil { return (nil, false, false) }
        }
        guard let target = URLTools.resolve(raw, base: base) else { return (nil, false, false) }
        let fragment = URLTools.fragment(of: raw).map { "#" + $0.replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: " ", with: "%20") } ?? ""
        if let stored = lookup(target.absoluteString) {
            return (PathMapper.relativeLink(from: path, to: stored) + fragment, true, false)
        }
        return (target.absoluteString + fragment, false, true)
    }
}
