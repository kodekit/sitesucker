import SiteSpoolCore
import SwiftUI

struct SettingsView: View {
    @State private var s: CrawlSettings
    @State private var section = Section_.general
    @Environment(\.dismiss) private var dismiss
    private let isRunning: Bool
    private let save: (CrawlSettings) -> Void

    init(settings: CrawlSettings, isRunning: Bool, save: @escaping (CrawlSettings) -> Void) {
        _s = State(initialValue: settings)
        self.isRunning = isRunning
        self.save = save
    }

    private enum Section_: String, CaseIterable, Identifiable {
        case general = "General", limits = "Limits", urls = "Addresses", types = "File Types", request = "Requests", webpage = "Webpages", patterns = "Patterns"
        var id: Self { self }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                List(Section_.allCases, selection: Binding(get: { section }, set: { section = $0 ?? section })) { Text($0.rawValue).tag($0) }
                    .listStyle(.sidebar).frame(width: 150)
                Divider()
                Form { content }.formStyle(.grouped).frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                Menu("Defaults") {
                    Button("Use These Settings for New Windows") { DownloadModel.saveDefaults(s.sanitized()) }
                    Button("Restore My Defaults") { s = DownloadModel.defaultSettings }
                    Button("Restore Original Settings") { s = CrawlSettings() }
                }.fixedSize()
                if isRunning { Text("Changes apply to the next download.").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK") { save(s.sanitized()); dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 720, height: 520)
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .general: general
        case .limits: limits
        case .urls: urls
        case .types: types
        case .request: request
        case .webpage: webpage
        case .patterns: patterns
        }
    }

    // MARK: Sections

    @ViewBuilder private var general: some View {
        Section {
            Picker("Replace existing files", selection: $s.fileReplacement) {
                Text("When the website has a newer version").tag(FileReplacement.newer)
                Text("Always").tag(FileReplacement.always)
                Text("Never").tag(FileReplacement.never)
            }
            Picker("Links in downloaded pages", selection: $s.fileModification) {
                Text("Change to work offline").tag(FileModification.localize)
                Text("Leave unchanged").tag(FileModification.none)
            }
        }
        Section {
            Toggle(isOn: $s.includeSupportingFiles) {
                Text("Include supporting files")
                Text("Images, style sheets and scripts that pages need, even from other hosts.")
            }
            Toggle("Save error pages", isOn: $s.downloadErrorPages)
            Toggle(isOn: $s.createPDF) {
                Text("Create a PDF")
                Text("Combines all downloaded pages into one document when the download finishes.")
            }
            Toggle(isOn: $s.writeLogFile) {
                Text("Write a log file")
                Text("Saved as the hidden file .sitespool.log in the website's folder.")
            }
        }
    }

    @ViewBuilder private var limits: some View {
        Section {
            Toggle("Limit the number of levels", isOn: $s.limitLevels)
            number("Levels", $s.maxLevels, 1...1000).disabled(!s.limitLevels)
            Text("The start page is level 1. Pages it links to are level 2, and so on.").font(.callout).foregroundStyle(.secondary)
        }
        Section {
            Toggle("Limit the number of files", isOn: $s.limitFiles)
            number("Files", $s.maxFiles, 1...10_000_000).disabled(!s.limitFiles)
        }
        Section("File size (0 = no limit)") {
            number("Minimum, in KB", $s.minFileSizeKB, 0...100_000_000)
            number("Maximum, in KB", $s.maxFileSizeKB, 0...100_000_000)
        }
    }

    @ViewBuilder private var urls: some View {
        Section {
            Picker("Follow links to", selection: $s.constraint) {
                Text("The same folder").tag(URLConstraint.directory)
                Text("The same host").tag(URLConstraint.host)
                Text("The same domain and its subdomains").tag(URLConstraint.subdomains)
                Text("The same host, plus one link outside").tag(URLConstraint.hostPlusOne)
                Text("Any website").tag(URLConstraint.none)
            }
            if s.constraint == .none, !s.limitLevels, !s.limitFiles {
                Text("Without a limit on levels or files, this may never end.").foregroundStyle(.orange)
            }
        }
        lines("Also include", $s.includePatterns)
        lines("Exclude", $s.excludePatterns)
        Text("One per line. An address matches everything that starts with it, other text matches anywhere, and re: starts a regular expression.")
            .font(.callout).foregroundStyle(.secondary)
        Section {
            Toggle("Read sitemaps for more pages", isOn: $s.scanSitemaps)
            Toggle("Look for addresses in HTML comments", isOn: $s.scanComments)
            Toggle("Follow links in PDF files", isOn: $s.scanPDFLinks)
        }
    }

    @ViewBuilder private var types: some View {
        Section {
            Picker("Save", selection: $s.typeFilter) {
                Text("All file types").tag(TypeFilterMode.all)
                Text("Only the types below").tag(TypeFilterMode.allow)
                Text("All except the types below").tag(TypeFilterMode.disallow)
            }
        }
        Section {
            type("Webpages, styles, scripts and fonts", .webpages)
            type("Images", .images)
            type("Audio", .audio)
            type("Video", .video)
            type("Archives", .archives)
            type("Documents", .documents)
        }
        .disabled(s.typeFilter == .all)
        lines("Other media types", $s.customTypes).disabled(s.typeFilter == .all)
        Text("One per line, for example application/json or font/*. Webpages are always read to find links, even if they aren't saved.")
            .font(.callout).foregroundStyle(.secondary)
    }

    private func type(_ title: String, _ c: FileCategory) -> some View {
        Toggle(title, isOn: Binding(get: { s.typeCategories.contains(c) }, set: { if $0 { s.typeCategories.insert(c) } else { s.typeCategories.remove(c) } }))
    }

    private static let identities: [(String, String)] = [
        ("SiteSpool", CrawlSettings.defaultUserAgent),
        ("Safari on Mac", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"),
        ("Safari on iPhone", "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"),
        ("Chrome on Windows", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"),
        ("Firefox on Linux", "Mozilla/5.0 (X11; Linux x86_64; rv:143.0) Gecko/20100101 Firefox/143.0"),
    ]

    @ViewBuilder private var request: some View {
        Section {
            number("Simultaneous connections", $s.connections, 1...16)
            number("Attempts per file", $s.attempts, 1...10)
            number("Timeout, in seconds", $s.timeout, 5...600)
            TextField("Delay between requests, in seconds", value: $s.delay, format: .number)
            Toggle("Vary the delay randomly", isOn: $s.randomizeDelay).disabled(s.delay == 0)
        }
        Section {
            Picker("Identify as", selection: Binding(
                get: { Self.identities.contains { $0.1 == s.userAgent } ? s.userAgent : "" },
                set: { s.userAgent = $0.isEmpty ? s.userAgent + " " : $0 })) {
                    ForEach(Self.identities, id: \.1) { Text($0.0).tag($0.1) }
                    Text("Custom").tag("")
                }
            TextField("User agent", text: $s.userAgent, axis: .vertical).font(.callout.monospaced())
        }
        Section {
            Toggle(isOn: $s.ignoreRobots) {
                Text("Ignore robots.txt")
                Text("Website owners use it to protect their servers and private areas. Leave this off unless you have permission.")
            }
            Toggle("Ignore nofollow rules", isOn: $s.ignoreNofollow)
            Toggle(isOn: $s.allowInvalidCertificates) {
                Text("Accept invalid security certificates")
                Text("Someone on your network could read or change the download, including passwords.")
            }
        }
    }

    @ViewBuilder private var webpage: some View {
        Section {
            Toggle(isOn: $s.renderPages) {
                Text("Load pages in a web view first")
                Text("Finds content that JavaScript creates. Slower, and pages are saved as they look after loading.")
            }
            TextField("Wait before saving, in seconds", value: $s.renderDelay, format: .number).disabled(!s.renderPages)
        }
        Section("JavaScript to run after each page loads") {
            TextEditor(text: $s.javaScript).font(.callout.monospaced()).frame(height: 90).disabled(!s.renderPages)
        }
        lines("HTML attributes that hold image addresses", $s.dataAttributes)
    }

    @ViewBuilder private var patterns: some View {
        Section {
            ForEach($s.patterns) { $p in
                VStack(alignment: .leading) {
                    HStack {
                        Picker("Action", selection: $p.action) {
                            Text("Replace before reading links").tag(PatternRule.Action.replaceBeforeAnalysis)
                            Text("Replace after reading links").tag(PatternRule.Action.replaceAfterAnalysis)
                            Text("Extract an address").tag(PatternRule.Action.extractURL)
                        }.labelsHidden()
                        Spacer()
                        Button("Remove") { s.patterns.removeAll { $0.id == p.id } }
                    }
                    TextField("Regular expression", text: $p.pattern)
                    TextField(p.action == .extractURL ? "Address template" : "Replacement", text: $p.template)
                    if !p.pattern.isEmpty, (try? NSRegularExpression(pattern: p.pattern)) == nil {
                        Text("This regular expression isn't valid.").foregroundStyle(.red).font(.callout)
                    }
                }
            }
            Button("Add Pattern") { s.patterns.append(PatternRule()) }
        } footer: {
            Text("Patterns change the HTML of each page or find addresses that normal links don't show. Use $1, $2 and so on for captured groups.")
        }
    }

    // MARK: Controls

    private func number(_ title: String, _ value: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        HStack {
            TextField(title, value: value, format: .number)
            Stepper(title, value: value, in: range).labelsHidden()
        }
    }

    private func lines(_ title: String, _ list: Binding<[String]>) -> some View {
        Section(title) { LinesEditor(list: list).accessibilityLabel(title) }
    }
}

/// Edits a list of strings as lines of text.
private struct LinesEditor: View {
    @Binding var list: [String]
    @State private var text = ""

    private static func parse(_ t: String) -> [String] {
        t.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        TextEditor(text: $text)
            .font(.callout.monospaced()).autocorrectionDisabled().frame(height: 62)
            .onAppear { text = list.joined(separator: "\n") }
            .onChange(of: text) { if Self.parse(text) != list { list = Self.parse(text) } }
            .onChange(of: list) { if Self.parse(text) != list { text = list.joined(separator: "\n") } }
    }
}
