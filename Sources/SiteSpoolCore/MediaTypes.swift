import Foundation

enum MediaTypes {
    static let extensions: [String: String] = [
        "text/html": "html", "application/xhtml+xml": "html", "text/css": "css",
        "text/javascript": "js", "application/javascript": "js", "application/x-javascript": "js",
        "application/json": "json", "application/ld+json": "json", "application/manifest+json": "webmanifest",
        "text/plain": "txt", "text/xml": "xml", "application/xml": "xml", "application/rss+xml": "xml", "application/atom+xml": "xml",
        "text/markdown": "md", "text/csv": "csv",
        "image/jpeg": "jpg", "image/png": "png", "image/gif": "gif", "image/webp": "webp", "image/avif": "avif",
        "image/svg+xml": "svg", "image/x-icon": "ico", "image/vnd.microsoft.icon": "ico", "image/bmp": "bmp", "image/tiff": "tiff", "image/heic": "heic",
        "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/ogg": "ogg", "audio/wav": "wav", "audio/flac": "flac", "audio/aac": "aac",
        "video/mp4": "mp4", "video/webm": "webm", "video/quicktime": "mov", "video/ogg": "ogv", "video/mpeg": "mpg",
        "font/woff": "woff", "font/woff2": "woff2", "font/ttf": "ttf", "font/otf": "otf",
        "application/font-woff": "woff", "application/font-woff2": "woff2",
        "application/pdf": "pdf", "application/zip": "zip", "application/gzip": "gz", "application/x-gzip": "gz",
        "application/x-tar": "tar", "application/x-7z-compressed": "7z", "application/vnd.rar": "rar", "application/x-rar-compressed": "rar",
        "application/x-apple-diskimage": "dmg", "application/wasm": "wasm", "application/rtf": "rtf", "application/epub+zip": "epub",
        "application/msword": "doc", "application/vnd.ms-excel": "xls", "application/vnd.ms-powerpoint": "ppt",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
        "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
    ]

    private static let typesByExtension: [String: String] = {
        var out: [String: String] = [:]
        for (type, ext) in extensions.sorted(by: { $0.key < $1.key }) where out[ext] == nil { out[ext] = type }
        out["html"] = "text/html"; out["htm"] = "text/html"; out["xml"] = "application/xml"
        out["js"] = "text/javascript"; out["mjs"] = "text/javascript"; out["jpeg"] = "image/jpeg"
        out["ico"] = "image/x-icon"; out["gz"] = "application/gzip"; out["woff"] = "font/woff"; out["woff2"] = "font/woff2"
        out["json"] = "application/json"; out["rar"] = "application/vnd.rar"
        return out
    }()

    /// Extensions of server scripts, which say nothing about the content.
    static let dynamicExtensions: Set<String> = ["php", "php3", "php5", "asp", "aspx", "jsp", "jspx", "cgi", "pl", "cfm", "do", "action", "ashx", "axd"]
    static let htmlExtensions: Set<String> = ["html", "htm", "xhtml", "shtml"]

    /// The media type to act on. Servers often send none or a generic one.
    static func effectiveType(header: String?, url: URL) -> String {
        let type = header?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let known = typesByExtension[url.pathExtension.lowercased()]
        if type.isEmpty || type == "application/octet-stream" || type == "binary/octet-stream" { return known ?? "application/octet-stream" }
        if type == "text/plain", let known, known == "text/css" || known == "text/javascript" { return known }
        return type
    }

    static func isHTML(_ t: String) -> Bool { t == "text/html" || t == "application/xhtml+xml" }
    static func isCSS(_ t: String) -> Bool { t == "text/css" }

    static func category(_ t: String) -> FileCategory? {
        if isHTML(t) || isCSS(t) || t.hasPrefix("font/") || t.contains("javascript") || t.contains("font-") || t == "application/wasm" || t == "application/manifest+json" { return .webpages }
        if t.hasPrefix("image/") { return .images }
        if t.hasPrefix("audio/") { return .audio }
        if t.hasPrefix("video/") { return .video }
        switch extensions[t] {
        case "zip", "gz", "tar", "7z", "rar", "dmg": return .archives
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "epub", "csv", "md": return .documents
        default: return ["application/x-bzip2", "application/x-xz", "application/x-stuffit", "application/x-xar"].contains(t) ? .archives : nil
        }
    }

    /// Whether the user's filter keeps this type.
    static func isWanted(_ type: String, _ s: CrawlSettings) -> Bool {
        guard s.typeFilter != .all else { return true }
        let custom = s.customTypes.contains { raw in
            let t = raw.trimmingCharacters(in: .whitespaces).lowercased()
            return t == type || (t.hasSuffix("/*") && type.hasPrefix(t.dropLast()))
        }
        let listed = custom || category(type).map(s.typeCategories.contains) == true
        return s.typeFilter == .allow ? listed : !listed
    }
}
