import AppKit
import PDFKit
import SiteSpoolCore
import SwiftUI
import WebKit

struct WebError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Loads one page in a hidden web view and waits for it.
@MainActor
private final class PageLoader: NSObject, WKNavigationDelegate {
    let view: WKWebView
    private var continuation: CheckedContinuation<Void, Error>?

    init(userAgent: String?) {
        let c = WKWebViewConfiguration()
        c.mediaTypesRequiringUserActionForPlayback = .all
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        c.preferences.inactiveSchedulingPolicy = .none   // keep hidden pages running
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 1024), configuration: c)
        super.init()
        view.customUserAgent = userAgent
        view.navigationDelegate = self
    }

    func load(timeout: Double, _ begin: (WKWebView) -> Void) async throws {
        let timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            self?.finish(.failure(WebError("The page took too long to load.")))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                continuation = c
                begin(view)
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
        try Task.checkCancellation()
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        if case .failure = result { view.stopLoading() }
        c.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(WebError("The page crashed."))) }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame else { return .allow }
        if let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            finish(.failure(WebError("The server answered HTTP \(http.statusCode).")))
            return .cancel
        }
        return response.canShowMIMEType ? .allow : .cancel
    }
}

/// Renders pages with WebKit, two at a time.
@MainActor
final class WebRenderer: PageRenderer {
    static let shared = WebRenderer()
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    nonisolated func render(_ url: URL, settings: CrawlSettings) async throws -> String {
        try await renderOnMain(url, settings)
    }

    private func renderOnMain(_ url: URL, _ settings: CrawlSettings) async throws -> String {
        if active >= 2 { await withCheckedContinuation { waiting.append($0) } } else { active += 1 }
        defer { if waiting.isEmpty { active -= 1 } else { waiting.removeFirst().resume() } }
        try Task.checkCancellation()

        let loader = PageLoader(userAgent: settings.userAgent)
        try await loader.load(timeout: Double(settings.timeout)) { _ = $0.load(URLRequest(url: url)) }
        try await Task.sleep(for: .seconds(settings.renderDelay))
        if !settings.javaScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await loader.view.callAsyncJavaScript(settings.javaScript, contentWorld: .page)
        }
        // Links would resolve against the wrong address if a script moved to another page.
        if let now = loader.view.url, now.host != url.host || now.path != url.path { throw WebError("The page moved to \(now.absoluteString).") }
        let html = try await loader.view.callAsyncJavaScript("""
            const d = document.doctype;
            return (d ? '<!DOCTYPE ' + d.name + '>\\n' : '') + document.documentElement.outerHTML;
            """, contentWorld: .defaultClient)
        guard let text = html as? String, !text.isEmpty else { throw WebError("The page is empty.") }
        return text
    }
}

/// Combines stored pages into one PDF document. Each webpage becomes one long PDF page.
@MainActor
enum PDFMaker {
    static func make(pages: [URL], readAccess: URL, output: URL, isCancelled: () -> Bool, progress: (Int) -> Void) async throws {
        let document = PDFDocument()
        for (i, page) in pages.enumerated() {
            if isCancelled() { return }
            progress(i + 1)
            let loader = PageLoader(userAgent: nil)
            do {
                try await loader.load(timeout: 30) { _ = $0.loadFileURL(page, allowingReadAccessTo: readAccess) }
                try await Task.sleep(for: .milliseconds(200))
                guard let part = PDFDocument(data: try await loader.view.pdf(configuration: WKPDFConfiguration())) else { continue }
                for n in 0..<part.pageCount { if let p = part.page(at: n) { document.insert(p, at: document.pageCount) } }
            } catch { continue }   // one bad page shouldn't lose the rest
        }
        guard document.pageCount > 0 else { throw WebError("No pages could be converted.") }
        guard document.write(to: output) else { throw WebError("The file couldn't be written.") }
    }
}

// MARK: Logging in

/// A small browser that shares its cookies with downloads.
struct LoginBrowser: View {
    @State var address: String
    let use: (String) -> Void
    @StateObject private var state = BrowserState()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { state.view.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!state.canGoBack).accessibilityLabel("Back")
                Button { state.view.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!state.canGoForward).accessibilityLabel("Forward")
                TextField("Address", text: $address).textFieldStyle(.roundedBorder).onSubmit(go)
                if state.isLoading { ProgressView().controlSize(.small) }
            }
            .padding(10)
            Divider()
            WebViewHolder(view: state.view)
            Divider()
            HStack {
                Text("Log in here, then download. Use the settings to exclude links that change or delete things.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Log Out Everywhere") { Task { await state.clear() } }.help("Removes all cookies and website data from SiteSpool")
                Button("Use This Page") {
                    if let u = state.view.url?.absoluteString, URLTools.userURL(u) != nil { use(u) }
                    dismiss()
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(10)
        }
        .frame(width: 900, height: 640)
        .onAppear(perform: go)
        .onReceive(state.$address) { if let a = $0 { address = a } }
    }

    private func go() {
        if let url = URLTools.userURL(address) { state.view.load(URLRequest(url: url)) }
    }
}

@MainActor
private final class BrowserState: ObservableObject {
    let view = WKWebView(frame: .zero)
    @Published var address: String?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    private var observers: [NSKeyValueObservation] = []

    init() {
        view.allowsBackForwardNavigationGestures = true
        observers = [
            view.observe(\.url) { [weak self] v, _ in MainActor.assumeIsolated { if let u = v.url?.absoluteString { self?.address = u } } },
            view.observe(\.canGoBack) { [weak self] v, _ in MainActor.assumeIsolated { self?.canGoBack = v.canGoBack } },
            view.observe(\.canGoForward) { [weak self] v, _ in MainActor.assumeIsolated { self?.canGoForward = v.canGoForward } },
            view.observe(\.isLoading) { [weak self] v, _ in MainActor.assumeIsolated { self?.isLoading = v.isLoading } },
        ]
    }

    func clear() async {
        await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        view.reload()
    }
}

private struct WebViewHolder: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// A question for an HTTP login, waiting for its answer.
struct LoginQuestion: Identifiable {
    let id = UUID()
    let request: AuthRequest
    let answer: CheckedContinuation<LoginCredential?, Never>
}

struct LoginSheet: View {
    let request: AuthRequest
    let answer: (LoginCredential?) -> Void
    @State private var name = ""
    @State private var password = ""
    @State private var remember = false
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Log in to \(request.isProxy ? "the proxy " : "")\(request.host)").font(.headline)
            if request.failures > 0 { Text("The name or password was not accepted.").foregroundStyle(.red) }
            Text((request.realm.isEmpty ? "" : "The website calls this area “\(request.realm.prefix(100))”. ")
                + (request.isSecure ? "Your login is sent securely." : "Your password will be sent without encryption."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Name", text: $name).focused($nameFocused)
            SecureField("Password", text: $password)
            Toggle("Remember in my keychain", isOn: $remember)
            HStack {
                Spacer()
                Button("Skip", role: .cancel) { answer(nil) }.keyboardShortcut(.cancelAction)
                Button("Log In") {
                    let c = LoginCredential(user: name, password: password)
                    if remember { Keychain.save(c, request) }
                    answer(c)
                }
                .keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 360)
        .interactiveDismissDisabled()
        .onAppear { nameFocused = true }
    }
}

enum Keychain {
    private static func query(_ r: AuthRequest) -> [String: Any] {
        [kSecClass as String: kSecClassInternetPassword, kSecAttrServer as String: r.host, kSecAttrPort as String: r.port,
         kSecAttrSecurityDomain as String: r.realm, kSecAttrLabel as String: "SiteSpool: \(r.host)"]
    }

    static func find(_ r: AuthRequest) -> LoginCredential? {
        var q = query(r)
        q[kSecReturnAttributes as String] = true
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let item = result as? [String: Any],
              let user = item[kSecAttrAccount as String] as? String, let data = item[kSecValueData as String] as? Data else { return nil }
        return LoginCredential(user: user, password: String(decoding: data, as: UTF8.self))
    }

    static func save(_ c: LoginCredential, _ r: AuthRequest) {
        SecItemDelete(query(r) as CFDictionary)
        var q = query(r)
        q[kSecAttrAccount as String] = c.user
        q[kSecValueData as String] = Data(c.password.utf8)
        let status = SecItemAdd(q as CFDictionary, nil)
        if status != errSecSuccess { NSLog("SiteSpool: couldn't save the password (%d)", status) }
    }
}
