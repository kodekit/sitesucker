import Foundation

enum TextTools {
    /// Maps an IANA charset name to an encoding.
    static func encoding(named name: String) -> String.Encoding? {
        switch name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'")) {
        case "utf-8", "utf8": return .utf8
        case "us-ascii", "ascii", "iso-8859-1", "latin1", "windows-1252", "cp1252": return .windowsCP1252
        case "iso-8859-2": return .isoLatin2
        case "windows-1250": return .windowsCP1250
        case "windows-1251": return .windowsCP1251
        case "windows-1253": return .windowsCP1253
        case "windows-1254", "iso-8859-9": return .windowsCP1254
        case "shift_jis", "shift-jis", "sjis": return .shiftJIS
        case "euc-jp": return .japaneseEUC
        case "utf-16", "utf-16le": return .utf16LittleEndian
        case "utf-16be": return .utf16BigEndian
        case let other:
            #if os(macOS)
            let cf = CFStringConvertIANACharSetNameToEncoding(other as CFString)
            guard cf != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
            #else
            _ = other
            return nil
            #endif
        }
    }

    /// Finds the encoding of a document: BOM, then HTTP header, then <meta>, then a guess.
    static func detectEncoding(_ bytes: [UInt8], header: String?, html: Bool) -> String.Encoding {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
        if bytes.starts(with: [0xFF, 0xFE]) { return .utf16LittleEndian }
        if bytes.starts(with: [0xFE, 0xFF]) { return .utf16BigEndian }
        if let header, let e = encoding(named: header) { return e }
        if html {
            let head = String(decoding: bytes.prefix(4096), as: UTF8.self)
            if let r = head.range(of: #"<meta[^>]*charset\s*=\s*["']?[A-Za-z0-9_:\-]+"#, options: [.regularExpression, .caseInsensitive]),
               let eq = head[r].range(of: #"charset\s*=\s*["']?"#, options: [.regularExpression, .caseInsensitive]),
               let e = encoding(named: String(head[eq.upperBound..<r.upperBound])) {
                // A page that is readable enough to find this tag can't really be UTF-16.
                return e == .utf16LittleEndian || e == .utf16BigEndian ? .utf8 : e
            }
        }
        return String(validating: bytes, as: UTF8.self) != nil ? .utf8 : .windowsCP1252
    }

    static func decode<C: Collection>(_ bytes: C, _ encoding: String.Encoding) -> String where C.Element == UInt8 {
        if encoding == .utf8 || bytes.allSatisfy({ $0 < 0x80 && $0 != 0x1B }) && !isUTF16(encoding) {
            return String(decoding: bytes, as: UTF8.self)
        }
        let data = Data(bytes)
        return String(data: data, encoding: encoding) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    static func isUTF16(_ e: String.Encoding) -> Bool { e == .utf16LittleEndian || e == .utf16BigEndian || e == .utf16 }

    /// Decodes numeric entities and the few named ones that matter in URLs.
    static func decodeEntities(_ s: String) -> String {
        guard s.utf8.contains(UInt8(ascii: "&")) else { return s }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}",
                     "sol": "/", "colon": ":", "period": ".", "num": "#", "quest": "?", "equals": "="]
        var out = ""
        var rest = Substring(s)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            rest = rest[amp...]
            if let semi = rest.prefix(12).firstIndex(of: ";") {
                let name = rest[rest.index(after: amp)..<semi]
                var value = named[String(name)]
                if name.hasPrefix("#") {
                    let digits = name.dropFirst()
                    let code = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
                    value = code.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                }
                if let value {
                    out += value
                    rest = rest[rest.index(after: semi)...]
                    continue
                }
            }
            out += "&"
            rest = rest.dropFirst()
        }
        return out + rest
    }

    static func escapeAttribute(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
    }

    /// Stable 64-bit FNV-1a hash, used for file names.
    static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        let t = String(h, radix: 16)
        return String(repeating: "0", count: 16 - t.count) + t
    }

    /// Parses the three date formats HTTP allows (only the common one is seen in practice).
    static func httpDate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}
