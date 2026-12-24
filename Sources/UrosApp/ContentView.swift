import UrosCore
import SwiftUI
import UniformTypeIdentifiers

enum DetailTab: String, CaseIterable {
    case summary = "Summary", transcript = "Transcript"
    /// Documents show their text where recordings show a transcript.
    func label(for r: Recording) -> String { self == .transcript && r.isDocument ? "Text" : rawValue }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var dropTargeted = false
    @State private var tab: DetailTab = .summary
    @State private var renameText = ""

    var body: some View {
        NavigationSplitView {
            Sidebar(search: model.search)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
                .searchable(text: $model.search, placement: .sidebar, prompt: "Search notes and people")
        } detail: {
            VStack(spacing: 0) {
                if let offer = model.meetingOffer, !model.isRecording {
                    MeetingOfferBar(offer: offer)
                }
                if model.isRecording { RecordingBanner() }
                if model.selection == nil, model.page == .todos {
                    TodosView()
                } else if let r = model.selected {
                    DetailView(recording: r, tab: $tab)
                } else {
                    EmptyDetail()
                }
            }
            .overlay(alignment: .bottom) { UndoDeleteToast() }
        }
        .toolbar { toolbar }
        .sheet(isPresented: $model.showQuickOpen) { QuickOpenSheet() }
        .fileImporter(isPresented: $model.showImporter, allowedContentTypes: AppModel.importTypes,
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { model.importFiles(urls) }
        }
        .sheet(isPresented: $model.showAddLink) { AddLinkSheet() }
        .dropDestination(for: URL.self) { urls, _ in
            model.importDropped(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .overlay(Text("Drop audio, video, PDFs, Word, PowerPoint, text files or a YouTube link").font(.title3).padding(10)
                        .background(.regularMaterial, in: Capsule()))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) { Button("OK") {} } message: { Text(model.errorMessage ?? "") }
        .confirmationDialog(
            "Delete this now?",
            isPresented: Binding(get: { model.pendingDelete != nil }, set: { if !$0 { model.pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: model.pendingDelete
        ) { id in
            Button("Delete Now", role: .destructive) { model.deleteForever(id) }
        } message: { id in
            let title = model.trash.first { $0.id == id }?.title ?? "This item"
            Text("“\(title)” is removed from this Mac right away. This can't be undone.")
        }
        .confirmationDialog("Empty Recently Deleted?", isPresented: $model.confirmEmptyTrash) {
            Button("Delete \(model.trash.count == 1 ? "1 Item" : "\(model.trash.count) Items")", role: .destructive) { model.emptyTrash() }
        } message: {
            Text("Everything in Recently Deleted is removed from this Mac right away. This can't be undone.")
        }
        .confirmationDialog(
            "Replace your edits?",
            isPresented: Binding(get: { model.rewriteRequest != nil }, set: { if !$0 { model.cancelPendingRewrite() } }),
            titleVisibility: .visible,
            presenting: model.rewriteRequest
        ) { request in
            Button("Write a New Version", role: .destructive) {
                let run = request.run
                model.cancelPendingRewrite()
                run()
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("You edited this text. A new version from the AI replaces your changes.")
        }
        .alert(
            "Rename Recording",
            isPresented: Binding(get: { model.pendingRename != nil }, set: { if !$0 { model.pendingRename = nil } }),
            presenting: model.pendingRename
        ) { id in
            TextField("Title", text: $renameText)
            Button("Rename") { model.rename(id, to: renameText) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            EmptyView()
        }
        .onChange(of: model.pendingRename) { _, id in
            renameText = model.recordings.first { $0.id == id }?.title ?? ""
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            if let r = model.selected, r.transcript != nil || r.document != nil {
                Picker("View", selection: $tab) {
                    ForEach(DetailTab.allCases, id: \.self) { Text($0.label(for: r)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .help("Switch between the summary and the full text")
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if let r = model.selected, r.summary != nil {
                ShareLink(item: r.markdown, subject: Text(r.title), preview: SharePreview(r.title)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .help("Share the summary and transcript")
            }
            if let r = model.selected, r.summary != nil, r.deletedAt == nil, r.status == .ready,
               model.editingID != r.id {
                Button { tab = .summary; model.beginEdit(r.id) } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .help("Edit the text (⌘E)")
            }
            if model.isRecording { RecordButton() } else { CaptureMenu() }
        }
    }
}

struct RecordButton: View {
    @EnvironmentObject var model: AppModel
    var prominent = false

    var body: some View {
        Button { model.toggleRecording() } label: {
            Label(model.isRecording ? "Stop" : "Record",
                  systemImage: model.isRecording ? "stop.fill" : "record.circle")
        }
        .tint(.red)
        .buttonStyle(.borderedProminent)
        .controlSize(prominent ? .large : .regular)
        .help(model.isRecording ? "Stop and transcribe (⇧⌘R)" : "Start a new recording (⇧⌘R)")
    }
}

/// One button for every way in: write, dictate, record, or add files.
struct CaptureMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Menu {
            Button { model.newNote() } label: { Label("New Note", systemImage: "square.and.pencil") }
            Button { model.startVoiceNote() } label: {
                Label("Voice Note (\(GlobalHotKey.displayString))", systemImage: "mic")
            }
            Button { model.toggleRecording() } label: {
                Label("Record Meeting or Lecture", systemImage: "record.circle")
            }
            Divider()
            Toggle("Include Call Audio", isOn: Binding(
                get: { model.settings.captureCallAudio },
                set: { model.settings.captureCallAudio = $0 }
            ))
            Divider()
            Button { model.showImporter = true } label: { Label("Add Files…", systemImage: "square.and.arrow.down") }
            Button { model.showAddLink = true } label: { Label("Add YouTube Link…", systemImage: "play.rectangle") }
        } label: {
            Label("New", systemImage: "plus")
        }
        .help("Write a note (⌘N), dictate one (\(GlobalHotKey.displayString)), record a meeting (⇧⌘R), add files (⌘O) or a YouTube link (⇧⌘L)")
    }
}

struct MeetingOfferBar: View {
    @EnvironmentObject var model: AppModel
    let offer: AppModel.MeetingOffer

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(offerTitle)
                    .font(.headline)
                Text("Record it here. Audio stays on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Not Now") { model.dismissMeetingOffer() }
            Button("Record") { model.recordMeetingOffer() }
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }

    private var offerTitle: String {
        offer.appName == "a browser call" ? "A call is open in your browser" : "\(offer.appName) is open"
    }
}

struct RecordingBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                PulsingDot()
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.recordingIsVoiceNote ? "Voice note" : "Recording")
                        .font(.headline)
                    if let start = model.recordingStartedAt {
                        Text(timerInterval: start...Date.distantFuture, countsDown: false)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                LiveLevelMeter(state: model.liveState)
                    .frame(width: 120, height: 8)
                    .padding(.leading, 4)
                Spacer(minLength: 8)
                Button { model.toggleRecording() } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .help("Stop and transcribe")
            }
            if !model.recordingIsVoiceNote {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    TextField("Points to keep. The summary follows these.", text: $model.recordingNotes, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Notes for the summary")
                }
                .padding(10)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            LiveTranscriptWell(state: model.liveState)
        }
        .padding(16)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// A quiet well for the words heard so far. Shows the latest speech, not the start of a long line.
/// It keeps the same height from the first status line to a full caption, and words the speech
/// model may still revise are drawn lighter, so the caption doesn't jump about as they change.
private struct LiveTranscriptWell: View {
    @ObservedObject var state: LiveCaptureState

    var body: some View {
        if state.isVisible {
            VStack(alignment: .leading, spacing: 4) {
                Label("Live", systemImage: "waveform")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                caption
                    .font(.callout)
                    .lineLimit(4, reservesSpace: true)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Live transcript")
            .accessibilityValue(state.hasText ? plain(limit: 240) : state.status)
            .onChange(of: state.hasText) { _, has in
                guard has else { return }
                AccessibilityNotification.Announcement(plain(limit: 80)).post()
            }
        }
    }

    private var caption: Text {
        guard state.hasText else { return Text(state.status).foregroundStyle(.secondary) }
        let (settled, changing) = state.recentSpeech()
        let gap = settled.isEmpty || changing.isEmpty ? "" : " "
        return Text("\(Text(settled).foregroundStyle(.primary))\(Text(gap + changing).foregroundStyle(.secondary))")
    }

    private func plain(limit: Int) -> String {
        let (settled, changing) = state.recentSpeech(limit: limit)
        return [settled, changing].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

private struct PulsingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bright = false

    var body: some View {
        Circle()
            .fill(.red)
            .frame(width: 10, height: 10)
            .opacity(reduceMotion || bright ? 1 : 0.7)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    bright = true
                }
            }
            .accessibilityHidden(true)
    }
}

/// The level meter, watching only the live state so it redraws on its own.
struct LiveLevelMeter: View {
    @ObservedObject var state: LiveCaptureState
    var body: some View { LevelMeter(level: state.level) }
}

struct LevelMeter: View {
    var level: Float
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.tertiary)
                Capsule().fill(level > 0.85 ? Color.orange : Color.primary)
                    .frame(width: g.size.width * CGFloat(level))
                    .animation(.linear(duration: 0.08), value: level)
            }
        }
        .accessibilityLabel("Input level")
        .accessibilityValue("\(Int(level * 100)) percent")
    }
}

struct EmptyDetail: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ContentUnavailableView {
            Label(model.recordings.isEmpty ? "Write, record, or drop in audio and documents" : "Nothing selected",
                  systemImage: "waveform.badge.mic")
        } description: {
            Text("Write a note, press \(GlobalHotKey.displayString) anywhere to dictate one, record a meeting here, or drop in a PDF, Word file or slide deck for notes. Everything runs on this Mac.")
        } actions: {
            HStack {
                Button("New Note") { model.newNote() }.controlSize(.large)
                Button("Add Files…") { model.showImporter = true }.controlSize(.large)
                RecordButton(prominent: true)
            }
        }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    let search: String
    @State private var showTrash = false

    private var filtered: [Recording] {
        model.recordings.filter { LibrarySearch.matches($0, search) }
    }

    private var groups: [(String, [Recording])] {
        let cal = Calendar.current
        let now = Date()
        var buckets: [String: [Recording]] = [:]
        let order = ["Today", "Yesterday", "Previous 7 Days", "Previous 30 Days", "Older"]
        for r in filtered {
            let key: String
            if cal.isDateInToday(r.createdAt) { key = "Today" }
            else if cal.isDateInYesterday(r.createdAt) { key = "Yesterday" }
            else if r.createdAt > now.addingTimeInterval(-7 * 86_400) { key = "Previous 7 Days" }
            else if r.createdAt > now.addingTimeInterval(-30 * 86_400) { key = "Previous 30 Days" }
            else { key = "Older" }
            buckets[key, default: []].append(r)
        }
        return order.compactMap { k in buckets[k].map { (k, $0) } }
    }

    var body: some View {
        List(selection: $model.selection) {
            Section {
                pageRow("All Notes", icon: "note.text", page: .notes, count: model.recordings.count)
                pageRow("To-dos", icon: "checklist", page: .todos, count: LibraryTasks.openCount(in: model.recordings))
            }
            ForEach(groups, id: \.0) { name, items in
                Section(name) {
                    ForEach(items) { r in
                        SidebarRow(recording: r)
                            .tag(r.id)
                            .contextMenu {
                                Button("Rename…") { model.pendingRename = r.id }
                                if r.summary != nil { Button("Copy Summary") { model.copySummary(r.id) } }
                                if r.summary != nil, r.status == .ready {
                                    Button("Edit") { model.selection = r.id; model.beginEdit(r.id) }
                                }
                                if !r.isWritten, r.status == .ready || r.status == .failed {
                                    Button(r.isDocument ? "Summarize Again" : r.transcript == nil ? "Transcribe Again" : "Summarize Again") { model.retry(r.id) }
                                }
                                if let video = r.video {
                                    Button("Open on YouTube") { NSWorkspace.shared.open(video.url) }
                                    Button("Copy Video Link") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(video.url.absoluteString, forType: .string)
                                    }
                                }
                                if !r.isWritten, !r.audioFileName.isEmpty {
                                    Button(r.isDocument ? "Show File in Finder" : "Show Audio in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([model.audioURL(for: r)])
                                    }
                                }
                                Divider()
                                Button("Move to Recently Deleted", role: .destructive) { model.delete(r.id) }
                            }
                    }
                }
            }
            if !model.trash.isEmpty {
                Section(isExpanded: $showTrash) {
                    ForEach(model.trash) { r in
                        SidebarRow(recording: r)
                            .opacity(0.6)
                            .tag(r.id)
                            .contextMenu {
                                Button("Put Back") { model.restore(r.id); model.selection = r.id }
                                Divider()
                                Button("Delete Now…", role: .destructive) { model.pendingDelete = r.id }
                            }
                    }
                } header: {
                    HStack {
                        Text("Recently Deleted")
                        Spacer()
                        if showTrash {
                            Button("Empty") { model.confirmEmptyTrash = true }
                                .buttonStyle(.borderless).font(.caption)
                                .help("Delete everything in Recently Deleted now")
                        }
                    }
                }
            }
        }
        .onDeleteCommand {
            guard let id = model.selection else { return }
            if model.trash.contains(where: { $0.id == id }) { model.pendingDelete = id } else { model.delete(id) }
        }
        // ⌘V with the library focused adds a copied YouTube link.
        .onPasteCommand(of: [.url, .plainText]) { providers in
            Task { @MainActor in
                for provider in providers {
                    if let text = await AddLinkSheet.text(from: provider), model.addVideoLink(text) { return }
                }
                model.showNotice("Copy a YouTube link first, then paste it here")
            }
        }
        .overlay {
            if model.recordings.isEmpty {
                ContentUnavailableView("No recordings yet", systemImage: "tray",
                                       description: Text("Your recordings and uploads will appear here."))
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
    }
}

extension Sidebar {
    /// "All Notes" and "To-dos" at the top of the sidebar. Not list selections, so picking a note
    /// below still works as before.
    func pageRow(_ title: String, icon: String, page: SidebarPage, count: Int) -> some View {
        let current = model.selection == nil && model.page == page
        return Button {
            model.selection = nil
            model.page = page
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if count > 0 { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(current ? Color.accentColor.opacity(0.18) : Color.clear)
    }
}

struct SidebarRow: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(recording.title).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                statusIcon
            }
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
            if model.isWorking(on: recording.id) {
                ProgressView(value: model.progress ?? 0).controlSize(.small)
                Text(model.progressText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            } else if recording.status == .queued {
                Text("Waiting…").font(.caption2).foregroundStyle(.secondary)
            } else if recording.status == .failed {
                Text(recording.errorMessage ?? "Failed").font(.caption2).foregroundStyle(.red).lineLimit(2)
            } else if let tldr = recording.tldr {
                Text(tldr).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var s = recording.createdAt.formatted(date: .omitted, time: .shortened)
        if !Calendar.current.isDateInToday(recording.createdAt), !Calendar.current.isDateInYesterday(recording.createdAt) {
            s = recording.createdAt.formatted(.dateTime.month(.abbreviated).day()) + ", " + s
        }
        if let d = recording.duration { s += " · " + formatTimestamp(d) }
        if let doc = recording.document { s += " · " + doc.sizeDescription }
        return s
    }

    @ViewBuilder private var statusIcon: some View {
        switch recording.status {
        case .ready:
            // One icon per kind: meeting, recording, voice note, typed note, document.
            let kind = recording.itemKind
            Image(systemName: kind.symbol).foregroundStyle(.secondary).accessibilityLabel(kind.label)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityLabel("Failed")
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary).accessibilityLabel("Waiting")
        default: EmptyView()
        }
    }
}

/// "Moved to Recently Deleted" with an Undo button, for a few seconds after a delete.
struct UndoDeleteToast: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if let id = model.undoDeleteID, let r = model.trash.first(where: { $0.id == id }) {
                HStack(spacing: 12) {
                    Label("Moved “\(r.title)” to Recently Deleted", systemImage: "trash")
                        .lineLimit(1)
                    Button("Undo") { model.restore(id); model.selection = id }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(radius: 4, y: 2)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: model.undoDeleteID)
    }
}
