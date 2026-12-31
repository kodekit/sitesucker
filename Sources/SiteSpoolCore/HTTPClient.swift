import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AuthRequest: Sendable, Hashable {
    public var host: String
    public var port: Int
    public var realm: String
    public var isProxy: Bool
    /// False when the password would travel readable over the network.
    public var isSecure: Bool
    /// How many times credentials for this request were already refused.
    public var failures: Int
}

public struct LoginCredential: Sendable {
    public var user: String
    public var password: String
    public init(user: String, password: String) { self.user = user; self.password = password }
}

struct ResponseInfo: Sendable {
    var status: Int
    var headers: [String: String]
    var contentLength: Int64?
    subscript(_ name: String) -> String? { headers[name] }

    init(_ response: HTTPURLResponse) {
        status = response.statusCode
        var h: [String: String] = [:]
        for (k, v) in response.allHeaderFields { h[String(describing: k).lowercased()] = String(describing: v) }
        headers = h
        contentLength = h["content-encoding"] == nil ? h["content-length"].flatMap { Int64($0) } : nil
    }

    var charset: String? {
        guard let t = self["content-type"], let r = t.range(of: "charset=", options: .caseInsensitive) else { return nil }
        let v = t[r.upperBound...].prefix { $0 != ";" }.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        return v.isEmpty ? nil : v
    }

    /// File name from Content-Disposition.
    var suggestedName: String? {
        guard let d = self["content-disposition"] else { return nil }
        if let r = d.range(of: "filename*=", options: .caseInsensitive) {
            let v = d[r.upperBound...].prefix { $0 != ";" }.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            if let q = v.range(of: "''"), let name = v[q.upperBound...].removingPercentEncoding, !name.isEmpty { return name }
        }
        guard let r = d.range(of: "filename=", options: .caseInsensitive) else { return nil }
        var v = d[r.upperBound...].trimmingCharacters(in: .whitespaces)
        if v.hasPrefix("\"") { v = String(v.dropFirst().prefix { $0 != "\"" }) } else { v = String(v.prefix { $0 != ";" }) }
        return v.isEmpty ? nil : v
    }
}

enum FetchError: Error {
    case rejected(String)
    case truncated
    case notHTTP
}

/// Streams responses to disk. Redirects are returned to the caller instead of followed, so
/// every hop is checked against the crawl rules.
final class HTTPClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Decide = @Sendable (ResponseInfo) -> String?

    private final class Transfer {
        let id: Int
        let file: URL
        let maxBytes: Int64?
        let decide: Decide
        var continuation: CheckedContinuation<(ResponseInfo, Int64), Error>?
        var handle: FileHandle?
        var info: ResponseInfo?
        var received: Int64 = 0
        var failure: Error?
        init(id: Int, file: URL, maxBytes: Int64?, decide: @escaping Decide) {
            self.id = id; self.file = file; self.maxBytes = maxBytes; self.decide = decide
        }
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]    // by task identifier, guarded by lock
    private var session: URLSession!
    private let allowInvalidCertificates: Bool
    private let credentials: @Sendable (AuthRequest) async -> LoginCredential?

    init(settings: CrawlSettings, cookies: [HTTPCookie], credentials: @escaping @Sendable (AuthRequest) async -> LoginCredential?) {
        allowInvalidCertificates = settings.allowInvalidCertificates
        self.credentials = credentials
        super.init()
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = settings.connections
        c.timeoutIntervalForRequest = TimeInterval(settings.timeout)
        c.httpShouldSetCookies = true
        c.httpCookieAcceptPolicy = .always
        c.httpAdditionalHeaders = ["User-Agent": settings.userAgent]
        for cookie in cookies { c.httpCookieStorage?.setCookie(cookie) }
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: c, delegate: self, delegateQueue: q)
    }

    func invalidate() { session.invalidateAndCancel() }

    /// Bytes received and expected for a transfer.
    func progress(_ id: Int) -> (Int64, Int64?)? {
        lock.withLock {
            transfers.values.first { $0.id == id }.map { ($0.received, $0.info?.contentLength) }
        }
    }

    func fetch(_ request: URLRequest, id: Int, to file: URL, maxBytes: Int64?, decide: @escaping Decide) async throws -> (ResponseInfo, Int64) {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let transfer = Transfer(id: id, file: file, maxBytes: maxBytes, decide: decide)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.continuation = continuation
                lock.withLock { transfers[task.taskIdentifier] = transfer }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func transfer(_ task: URLSessionTask) -> Transfer? { lock.withLock { transfers[task.taskIdentifier] } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // FoundationNetworking doesn't report the redirect response through didReceive.
        if let t = transfer(task), t.info == nil { lock.withLock { t.info = ResponseInfo(response) } }
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let t = transfer(dataTask) else { return completionHandler(.cancel) }
        guard let http = response as? HTTPURLResponse else {
            t.failure = FetchError.notHTTP
            return completionHandler(.cancel)
        }
        let info = ResponseInfo(http)
        // A login can produce a second response for the same task. Start over with it.
        lock.withLock { t.info = info; t.received = 0 }
        try? t.handle?.close()
        t.handle = nil
        if let reason = t.decide(info) {
            t.failure = FetchError.rejected(reason)
            return completionHandler(.cancel)
        }
        if let max = t.maxBytes, let length = info.contentLength, length > max {
            t.failure = FetchError.rejected("it is larger than the maximum file size")
            return completionHandler(.cancel)
        }
        do {
            try Data().write(to: t.file)
            t.handle = try FileHandle(forWritingTo: t.file)
            completionHandler(.allow)
        } catch {
            t.failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let t = transfer(dataTask), t.failure == nil else { return }
        let total = lock.withLock { t.received += Int64(data.count); return t.received }
        if let max = t.maxBytes, total > max {
            t.failure = FetchError.rejected("it is larger than the maximum file size")
            dataTask.cancel()
            return
        }
        do { try t.handle?.write(contentsOf: data) } catch {
            t.failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let t = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        try? t.handle?.close()
        guard let continuation = t.continuation else { return }
        t.continuation = nil
        if let failure = t.failure ?? error {
            continuation.resume(throwing: failure)
        } else if let info = t.info {
            if let length = info.contentLength, (200..<300).contains(info.status), info.status != 204, t.received != length {
                continuation.resume(throwing: FetchError.truncated)
            } else {
                continuation.resume(returning: (info, t.received))
            }
        } else {
            continuation.resume(throwing: FetchError.notHTTP)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        #if os(macOS)
        case NSURLAuthenticationMethodServerTrust:
            if allowInvalidCertificates, let trust = space.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        #endif
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodDefault:
            guard challenge.previousFailureCount < 3 else { return completionHandler(.rejectProtectionSpace, nil) }
            let request = AuthRequest(
                host: space.host, port: space.port, realm: space.realm ?? "", isProxy: space.isProxy(),
                isSecure: space.protocol == "https" || space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest,
                failures: challenge.previousFailureCount)
            let ask = credentials
            Task {
                if let c = await ask(request) {
                    completionHandler(.useCredential, URLCredential(user: c.user, password: c.password, persistence: .forSession))
                } else {
                    completionHandler(.rejectProtectionSpace, nil)
                }
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
