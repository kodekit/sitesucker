import Foundation

public enum FileReplacement: String, Codable, CaseIterable, Sendable {
    case newer, always, never
}

public enum FileModification: String, Codable, CaseIterable, Sendable {
    case localize, none
}

public enum URLConstraint: String, Codable, CaseIterable, Sendable {
    case directory, host, subdomains, hostPlusOne, none
}

public enum TypeFilterMode: String, Codable, CaseIterable, Sendable {
    case all, allow, disallow
}

public enum FileCategory: String, Codable, CaseIterable, Sendable {
    case webpages, images, audio, video, archives, documents
}

public struct PatternRule: Codable, Equatable, Sendable, Identifiable {
    public enum Action: String, Codable, CaseIterable, Sendable {
        case replaceBeforeAnalysis, replaceAfterAnalysis, extractURL
    }
    public var id = UUID()
    public var action: Action = .replaceBeforeAnalysis
    public var pattern = ""
    public var template = ""
    public init(action: Action = .replaceBeforeAnalysis, pattern: String = "", template: String = "") {
        self.action = action
        self.pattern = pattern
        self.template = template
    }
}

/// Everything that controls a download. Stored inside a document as JSON.
public struct CrawlSettings: Codable, Equatable, Sendable {
    // General
    public var fileReplacement = FileReplacement.newer
    public var fileModification = FileModification.localize
    public var includeSupportingFiles = true
    public var ignoreRobots = false
    public var ignoreNofollow = false
    public var downloadErrorPages = false
    public var createPDF = false
    public var writeLogFile = false

    // Limits (0 = no size limit)
    public var limitLevels = false
    public var maxLevels = 3
    public var limitFiles = false
    public var maxFiles = 1000
    public var minFileSizeKB = 0
    public var maxFileSizeKB = 0

    // URLs
    public var constraint = URLConstraint.host
    public var includePatterns: [String] = []
    public var excludePatterns: [String] = []
    public var scanSitemaps = false
    public var scanComments = false
    public var scanPDFLinks = false

    // File types
    public var typeFilter = TypeFilterMode.all
    public var typeCategories: Set<FileCategory> = []
    public var customTypes: [String] = []

    // Requests
    public var userAgent = CrawlSettings.defaultUserAgent
    public var connections = 6
    public var attempts = 3
    public var timeout = 60
    public var delay = 0.0
    public var randomizeDelay = true
    public var allowInvalidCertificates = false

    // Webpages
    public var renderPages = false
    public var renderDelay = 1.0
    public var javaScript = ""
    public var dataAttributes = ["data-src", "data-srcset", "data-original", "data-lazy-src", "data-background"]
    public var patterns: [PatternRule] = []

    public init() {}

    public static let defaultUserAgent = "Mozilla/5.0 (compatible; SiteSpool/1.0)"

    /// Decodes settings, filling anything missing from the defaults, so files made by
    /// older or newer versions keep opening.
    public static func decode(_ data: Data) throws -> CrawlSettings {
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CrawlSettings())) as? [String: Any] ?? [:]
        guard let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let merged = defaults.merging(stored) { _, new in new }
        return try JSONDecoder()
            .decode(CrawlSettings.self, from: JSONSerialization.data(withJSONObject: merged))
            .sanitized()
    }

    /// Clamps numbers to usable ranges.
    public func sanitized() -> CrawlSettings {
        var s = self
        s.maxLevels = max(1, maxLevels)
        s.maxFiles = max(1, maxFiles)
        s.minFileSizeKB = max(0, min(minFileSizeKB, 1 << 40))
        s.maxFileSizeKB = max(0, min(maxFileSizeKB, 1 << 40))
        s.connections = min(max(1, connections), 16)
        s.attempts = min(max(1, attempts), 10)
        s.timeout = min(max(5, timeout), 600)
        s.delay = min(max(0, delay), 600)
        s.renderDelay = min(max(0, renderDelay), 60)
        if userAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { s.userAgent = Self.defaultUserAgent }
        return s
    }
}
