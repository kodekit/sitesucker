import SiteSpoolCore
import SwiftUI

struct MainView: View {
    @ObservedObject var model: DownloadModel
    @State private var filter: LogEntry.Kind?
    @State private var search = ""
    @State private var selection: Set<LogEntry.ID> = []
    @State private var showsQueue = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header.padding([.horizontal, .bottom], 16).padding(.top, 12)
            Divider()
            status.padding(.horizontal, 16).padding(.vertical, 10)
            if !model.snapshot.transfers.isEmpty {
                Divider()
                transfers
            }
            Divider()
            logHeader.padding(.horizontal, 16).padding(.vertical, 8)
            logTable
        }
        .frame(minWidth: 680, minHeight: 440)
        .toolbar { toolbar }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isRunning, let url = urls.first(where: { URLTools.userURL($0.absoluteString) != nil }) else { return false }
            model.address = url.absoluteString
            return true
        }
        .sheet(isPresented: $model.isShowingSettings) {
            SettingsView(settings: model.settings, isRunning: model.isRunning) { model.settings = $0 }
        }
        .sheet(isPresented: $model.isShowingBrowser) {
            LoginBrowser(address: model.address) { model.address = $0 }
        }
        .sheet(item: Binding(get: { model.login }, set: { _ in })) { question in
            LoginSheet(request: question.request) { model.answerLogin($0) }
        }
        .alert("SiteSpool", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("OK") {}
        } message: { Text(model.problem ?? "") }
        .onAppear { if model.address.isEmpty { addressFocused = true } }
    }

    // MARK: Address

    private var header: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Website:").gridColumnAlignment(.trailing)
                HStack(spacing: 4) {
                    TextField("https://example.com", text: $model.address)
                        .textFieldStyle(.roundedBorder)
                        .focused($addressFocused)
                        .autocorrectionDisabled()
                        .onSubmit { model.start() }
                        .disabled(model.isRunning)
                        .accessibilityLabel("Website address")
                    Menu {
                        ForEach(model.history, id: \.self) { url in Button(url) { model.address = url } }
                        if !model.history.isEmpty { Divider(); Button("Clear History") { model.clearHistory() } }
                    } label: { Image(systemName: "clock") }
                        .menuStyle(.button).fixedSize()
                        .disabled(model.history.isEmpty || model.isRunning)
                        .help("Recent addresses").accessibilityLabel("Recent addresses")
                }
            }
            GridRow {
                Text("Save to:")
                HStack {
                    Text((model.destination.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(model.destination.path)
                    Button("Choose…") { model.chooseDestination() }.controlSize(.small).disabled(model.isRunning)
                    Spacer()
                }
            }
        }
    }

    // MARK: Status

    private var statusText: String {
        if let a = model.activity { return a }
        switch model.snapshot.state {
        case .ready: return model.isRunning ? "Starting" : "Ready"
        case .running: return "Downloading"
        case .paused: return "Paused"
        case .localizing: return "Localizing links"
        case .finished: return "Finished"
        case .stopped: return "Stopped"
        case .failed: return "Failed"
        }
    }

    private var status: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                if model.isRunning, model.snapshot.state != .paused { ProgressView().controlSize(.small) }
                Text(statusText).font(.headline).lineLimit(1)
            }
            Spacer(minLength: 12)
            HStack(spacing: 22) {
                stat("Level", "\(model.snapshot.level)")
                stat("Files", model.snapshot.files.formatted())
                stat("Remaining", model.snapshot.remaining.formatted())
                stat("Errors", model.snapshot.errors.formatted(), alert: model.snapshot.errors > 0)
                stat("Received", model.snapshot.bytes.formatted(.byteCount(style: .file)))
                stat("Time", Duration.seconds(Int(model.elapsed)).formatted(.time(pattern: .hourMinuteSecond)))
            }
        }
    }

    private func stat(_ label: String, _ value: String, alert: Bool = false) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(value).monospacedDigit().foregroundStyle(alert ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    // MARK: Transfers

    private var transfers: some View {
        ScrollView {
            VStack(spacing: 5) {
                ForEach(model.snapshot.transfers) { t in
                    HStack(spacing: 10) {
                        Text(t.url).lineLimit(1).truncationMode(.middle).help(t.url)
                        Spacer(minLength: 8)
                        if let e = t.expected, e > 0, t.phase == "Downloading" {
                            ProgressView(value: min(Double(t.received), Double(e)), total: Double(e)).frame(width: 110)
                        } else {
                            Text(t.phase == "Downloading" && t.received > 0 ? t.received.formatted(.byteCount(style: .file)) : t.phase)
                                .foregroundStyle(.secondary).frame(width: 110, alignment: .trailing)
                        }
                        Button { model.skip(t.id) } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless).help("Skip this file").accessibilityLabel("Skip")
                    }
                    .font(.callout)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(height: 130)
    }

    // MARK: Log

    private var logHeader: some View {
        HStack {
            Picker("Show", selection: $filter) {
                Text("All").tag(LogEntry.Kind?.none)
                Text("Files").tag(LogEntry.Kind?.some(.file))
                Text("Skipped").tag(LogEntry.Kind?.some(.skipped))
                Text("Warnings").tag(LogEntry.Kind?.some(.warning))
                Text("Errors").tag(LogEntry.Kind?.some(.error))
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer()
            TextField("Filter", text: $search).textFieldStyle(.roundedBorder).frame(width: 180)
        }
    }

    private var rows: [LogEntry] {
        let base = filter.map { model.log.byKind[$0] ?? [] } ?? model.log.all
        guard !search.isEmpty else { return base }
        return base.filter { ($0.url ?? "").localizedCaseInsensitiveContains(search) || $0.message.localizedCaseInsensitiveContains(search) }
    }

    private var logTable: some View {
        Table(rows, selection: $selection) {
            TableColumn("Time") { Text($0.date, format: .dateTime.hour().minute().second()).monospacedDigit().foregroundStyle(.secondary) }.width(80)
            TableColumn("Message") { e in
                Text(e.message).foregroundStyle(color(e.kind)).help(e.message)
            }.width(min: 120, ideal: 240)
            TableColumn("Address") { e in Text(e.url ?? "").truncationMode(.middle).help(e.url ?? "") }.width(min: 160, ideal: 320)
            TableColumn("Size") { e in Text(e.size.map { $0.formatted(.byteCount(style: .file)) } ?? "").monospacedDigit() }.width(70)
        }
        .contextMenu(forSelectionType: LogEntry.ID.self) { ids in
            let chosen = entries(ids)
            let files = chosen.compactMap(file)
            let urls = chosen.compactMap(\.url)
            if !files.isEmpty {
                Button("Open") { files.forEach { NSWorkspace.shared.open($0) } }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(files) }
                Divider()
            }
            if !urls.isEmpty {
                Button("Copy Address") { copy(urls.joined(separator: "\n")) }
                Button("Open in Browser") { urls.compactMap(URL.init(string:)).forEach { NSWorkspace.shared.open($0) } }
                Button("Exclude from Next Download") { urls.forEach(model.exclude) }
                Divider()
            }
            if !chosen.isEmpty { Button("Copy Log Lines") { copy(chosen.map(\.line).joined(separator: "\n")) } }
        } primaryAction: { ids in
            entries(ids).compactMap(file).forEach { NSWorkspace.shared.open($0) }
        }
        .overlay {
            if rows.isEmpty {
                Text(model.log.all.isEmpty ? "Enter a website address and press Return to download it." : "No entries")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func color(_ kind: LogEntry.Kind) -> Color {
        switch kind {
        case .error: return .red
        case .warning: return .orange
        case .skipped, .status: return .secondary
        case .file: return .primary
        }
    }

    private func entries(_ ids: Set<LogEntry.ID>) -> [LogEntry] { rows.filter { ids.contains($0.id) } }
    private func file(_ e: LogEntry) -> URL? { e.path.map { model.destination.appendingPathComponent($0) } }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.isRunning {
                Button { model.togglePause() } label: {
                    model.snapshot.state == .paused ? Label("Resume", systemImage: "play.fill") : Label("Pause", systemImage: "pause.fill")
                }
                .disabled(!model.canPause)
                Button { model.stop() } label: { Label("Stop", systemImage: "stop.fill") }.help("Stop (⌘.)")
            } else {
                Button { model.start() } label: { Label("Download", systemImage: "arrow.down.circle.fill") }
                    .disabled(!model.canStart).help("Download (⌘↩)")
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { showsQueue.toggle() } label: { Label("Queue", systemImage: "list.bullet") }
                .help("Queue")
                .popover(isPresented: $showsQueue, arrowEdge: .bottom) { QueueView(model: model) }
            Button { model.isShowingBrowser = true } label: { Label("Log In", systemImage: "person.crop.circle") }
                .help("Log in to the website before downloading")
            Button { model.showInFinder() } label: { Label("Show in Finder", systemImage: "folder") }.help("Show in Finder")
            Button { model.openStartFile() } label: { Label("Open Page", systemImage: "safari") }
                .help("Open the downloaded page").disabled(model.startFile == nil)
            Button { model.isShowingSettings = true } label: { Label("Settings", systemImage: "gearshape") }.help("Download settings (⌘,)")
        }
    }
}

private struct QueueView: View {
    @ObservedObject var model: DownloadModel
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Queue").font(.headline)
            Text("These websites are downloaded one after another, with the same settings.").font(.callout).foregroundStyle(.secondary)
            List {
                ForEach(model.queue, id: \.self) { url in
                    HStack {
                        Text(url).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { model.queue.removeAll { $0 == url } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("Remove")
                    }
                }
                .onMove { model.queue.move(fromOffsets: $0, toOffset: $1) }
            }
            .frame(height: 160)
            Text("Add addresses, one per line:").font(.callout)
            TextEditor(text: $text).font(.body.monospaced()).frame(height: 60).border(.separator)
            HStack {
                Spacer()
                Button("Add") {
                    for line in text.split(whereSeparator: \.isNewline) {
                        if let u = URLTools.userURL(String(line))?.absoluteString, !model.queue.contains(u) { model.queue.append(u) }
                    }
                    text = ""
                }
                .disabled(!text.split(whereSeparator: \.isNewline).contains { URLTools.userURL(String($0)) != nil })
            }
        }
        .padding(16)
        .frame(width: 400)
    }
}
