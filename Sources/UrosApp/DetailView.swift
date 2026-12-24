import UrosCore
import MarkdownUI
import SwiftUI

struct DetailView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: AudioPlayer
    let recording: Recording
    @Binding var tab: DetailTab
    @AppStorage("textSize") private var textSize: Double = 14
    /// A page or slide the user tapped in the summary ("p. 3"), to show in the Text tab.
    @State private var pageTarget: Int?

    var body: some View {
        VStack(spacing: 0) {
            content
            if player.isAvailable {
                Divider()
                PlayerBar()
            }
        }
        .overlay(alignment: .bottom) {
            if let notice = model.notice {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 4, y: 2)
                    .padding(.bottom, player.isAvailable ? 64 : 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: model.notice)
        .navigationTitle(recording.title)
        .navigationSubtitle(subtitle)
        .environment(\.openURL, OpenURLAction { url in
            // [mm:ss] timestamps are rendered as seek://<seconds> links.
            if url.scheme == "seek", let s = url.host().flatMap(Double.init) {
                // A video read from its captions has no audio here: open it on YouTube at that moment.
                if !recording.hasAudio, let video = recording.video {
                    NSWorkspace.shared.open(video.url(at: s))
                } else {
                    player.seek(to: s)
                }
                return .handled
            }
            // "p. 3" / "slide 7" in a document's notes open that page in the Text tab.
            if let n = SourceLinker.pageNumber(url) {
                pageTarget = n
                tab = .transcript
                return .handled
            }
            return .systemAction
        })
    }

    private var subtitle: String {
        var parts = [recording.createdAt.formatted(date: .abbreviated, time: .shortened)]
        if let d = recording.duration { parts.append(formatTimestamp(d)) }
        if let doc = recording.document { parts.append(doc.sizeDescription) }
        if let channel = recording.video?.channel { parts.append(channel) }
        if let origin = recording.video?.originDescription { parts.append(origin) }
        if let e = recording.engineName { parts.append(e) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var content: some View {
        if recording.deletedAt != nil { DeletedBanner(recording: recording) }
        if model.editingID == recording.id {
            NoteEditor(recording: recording, textSize: textSize)
                .id(recording.id)
        } else if model.isWorking(on: recording.id) || recording.status == .queued {
            ProcessingView(recording: recording)
        } else if recording.status == .failed && recording.transcript == nil && recording.document == nil {
            FailedView(recording: recording)
        } else {
            switch tab {
            case .summary:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if recording.status == .failed { FailedBanner(recording: recording) }
                        if let video = recording.video { VideoLinkRow(video: video) }
                        if recording.noteKind == nil { NameSuggestionCard(recording: recording) }
                        if let notes = recording.scratchpad?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("Your notes", systemImage: "pencil.line")
                                    .font(.headline)
                                Text(notes)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(12)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        }
                        if let summary = recording.summary {
                            if summary.isEmpty, recording.isWritten {
                                Button("Start writing…") { model.beginEdit(recording.id) }
                                    .buttonStyle(.link)
                            } else {
                                SummaryBody(recording: recording, summary: summary, textSize: textSize)
                            }
                        }
                        if recording.editedAt != nil, recording.originalSummary != nil {
                            HStack(spacing: 8) {
                                Label("You edited this", systemImage: "pencil").foregroundStyle(.secondary)
                                Button("Restore the AI's Version") { model.restoreOriginal(recording.id) }
                                    .buttonStyle(.link)
                            }
                            .font(.caption)
                        }
                        if recording.status == .ready, recording.deletedAt == nil {
                            ConnectedSection(recording: recording)
                        }
                        if recording.transcript != nil, recording.deletedAt == nil {
                            AskBox(recording: recording)
                        }
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(28)
                    .frame(maxWidth: .infinity)
                }
            case .transcript:
                if let doc = recording.document {
                    DocumentTextView(document: doc, textSize: textSize, target: $pageTarget)
                } else {
                    TranscriptView(recording: recording, textSize: textSize)
                }
            }
        }
    }
}

/// The video's channel and a link to watch it, above a video's summary.
struct VideoLinkRow: View {
    let video: VideoSource

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "play.rectangle.fill").foregroundStyle(.red)
            if let channel = video.channel { Text(channel).foregroundStyle(.secondary) }
            Link("Watch on YouTube", destination: video.url)
        }
        .font(.callout)
    }
}

// MARK: - Processing / failure states

struct ProcessingView: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording

    var body: some View {
        VStack(spacing: 14) {
            if model.isWorking(on: recording.id) {
                ProgressView(value: model.progress ?? 0) {
                    Text(model.progressText)
                } currentValueLabel: {
                    Text("\(Int((model.progress ?? 0) * 100))%")
                }
                .frame(maxWidth: 360)
                Button("Cancel") { model.cancelProcessing() }
                Text("You can keep working. Drop more files and they'll be queued.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView()
                Text("Waiting for the file ahead of this one…").foregroundStyle(.secondary)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct FailedView: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording
    var body: some View {
        ContentUnavailableView {
            Label(recording.isDocument ? "Couldn't read this file" : recording.video != nil ? "Couldn't get this video" : "Couldn't transcribe this file",
                  systemImage: "exclamationmark.triangle")
        } description: {
            Text(recording.errorMessage ?? "Unknown error.")
        } actions: {
            Button("Try Again") { model.retry(recording.id) }.controlSize(.large)
        }
    }
}

struct FailedBanner: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    let recording: Recording
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(recording.isDocument ? "The text is saved, but the summary failed." : "The transcript is saved, but the summary failed.").font(.headline)
                Text(recording.errorMessage ?? "").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Retry Summary") { model.retry(recording.id) }
                    Button("Summarizer Settings…") { openSettings() }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Summary

/// Renders the summary as Markdown, with the "Action items" section as real, saved checkboxes
/// and every [mm:ss] turned into a link that plays the audio from there.
struct SummaryBody: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording
    let summary: String
    let textSize: Double
    @State private var momentsOpen = false

    /// The summary with any renamed speakers ("Speaker 2" → "Maria").
    private var text: String {
        recording.summary == summary ? (recording.displaySummary ?? summary) : Speakers.apply(recording.speakerNames, to: summary)
    }

    var body: some View {
        if recording.noteKind != nil { noteBody } else { summaryBody }
    }

    /// Voice note: tags on top, then the note with every "- [ ]" line as a real checkbox.
    private var noteBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                if let kind = recording.noteKind {
                    Label(kind.label, systemImage: kind.symbol)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.tint.opacity(0.15), in: Capsule())
                }
                ForEach(recording.tags ?? [], id: \.self) { tag in
                    Text("#\(tag)").font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                }
            }
            ForEach(Array(SummaryLayout.noteBlocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let t): md(t)
                case .task(let i, let t): checkbox(i, t)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func checkbox(_ i: Int, _ item: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            toggle(i, item)
            Spacer(minLength: 8)
            sendMenu(i)
        }
    }

    /// Bell / calendar badges once sent, and a menu to send the item.
    private func sendMenu(_ i: Int) -> some View {
        let inReminders = recording.sentToReminders?.contains(i) == true
        let inCalendar = recording.sentToCalendar?.contains(i) == true
        return HStack(spacing: 6) {
            if inReminders {
                Image(systemName: "checklist").foregroundStyle(.secondary).help("Sent to Reminders")
                    .accessibilityLabel("Sent to Reminders")
            }
            if inCalendar {
                Image(systemName: "calendar").foregroundStyle(.secondary).help("Added to Calendar")
                    .accessibilityLabel("Added to Calendar")
            }
            Menu {
                Button { model.sendToReminders([i], in: recording.id) } label: {
                    Label(inReminders ? "Add to Reminders Again" : "Add to Reminders", systemImage: "checklist")
                }
                Button { model.addToCalendar(i, in: recording.id) } label: {
                    Label(inCalendar ? "Add to Calendar Again" : "Add to Calendar", systemImage: "calendar.badge.plus")
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Send to Reminders or Calendar")
            .accessibilityLabel("Send to Reminders or Calendar")
        }
        .font(.system(size: textSize * 0.9))
    }

    private func toggle(_ i: Int, _ item: String) -> some View {
        Toggle(isOn: Binding(
            get: { recording.checkedActions.contains(i) },
            set: { _ in model.toggleAction(i, in: recording.id) })
        ) {
            Text(SourceLinkStyle.attributed(SourceLinker.linkAll(item, pages: recording.isDocument), size: textSize))
                .font(.system(size: textSize))
                .strikethrough(recording.checkedActions.contains(i))
                .foregroundStyle(recording.checkedActions.contains(i) ? .secondary : .primary)
        }
        .toggleStyle(.checkbox)
    }

    private var summaryBody: some View {
        // Notable moments repeats much of Key points, so it starts collapsed at the end.
        let (main, moments) = SummaryLayout.extractSection("Notable moments", from: text)
        let parts = SummaryLayout.splitActions(main)
        return VStack(alignment: .leading, spacing: 14) {
            if !parts.before.isEmpty { md(parts.before) }
            if !parts.actions.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text("Action items").font(.system(size: textSize * 1.3, weight: .semibold))
                    Spacer()
                    let unsent = parts.actions.indices.filter { recording.sentToReminders?.contains($0) != true }
                    if !unsent.isEmpty {
                        Button {
                            model.sendToReminders(unsent, in: recording.id)
                        } label: {
                            Label(unsent.count == parts.actions.count ? "Add All to Reminders" : "Add \(unsent.count) to Reminders",
                                  systemImage: "checklist")
                        }
                        .controlSize(.small)
                        .help("Adds each action item to your default Reminders list, with its deadline when one was said")
                    }
                }
                .padding(.top, 6)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(parts.actions.enumerated()), id: \.offset) { i, item in
                        checkbox(i, item)
                    }
                }
            }
            if !parts.after.isEmpty { md(parts.after) }
            if let moments {
                DisclosureGroup(isExpanded: $momentsOpen) {
                    md(moments).padding(.top, 6)
                } label: {
                    Text("Notable moments").font(.system(size: textSize * 1.3, weight: .semibold))
                }
            }
            sourcesNote
        }
        .textSelection(.enabled)
    }

    /// Says whether every point links back to the recording or document, so the reader knows
    /// what they can check and which points to double-check.
    @ViewBuilder private var sourcesNote: some View {
        let c = SourceLinker.coverage(of: text)
        let source = recording.isDocument ? (recording.document?.kind == .slides ? "slide" : "page") : "moment"
        let what = recording.isDocument ? "the document" : recording.video != nil ? "the video" : "the recording"
        if c.linked > 0 {
            Divider().padding(.top, 6)
            if c.unlinked == 0 {
                Label("Every point links to the \(source) it came from. Click a \(recording.isDocument ? "page number" : "time") to check it.",
                      systemImage: "checkmark.seal")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Label("\(c.unlinked) point\(c.unlinked == 1 ? "" : "s") without a link couldn't be found in \(what). Double-check \(c.unlinked == 1 ? "it" : "them") before relying on \(c.unlinked == 1 ? "it" : "them").",
                      systemImage: "exclamationmark.magnifyingglass")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func md(_ text: String) -> some View {
        Markdown(SourceLinker.linkAll(SummaryLayout.forDisplay(text), pages: recording.isDocument))
            .markdownTextStyle { FontSize(textSize) }
            .markdownTextStyle(\.link) { ForegroundColor(.accentColor); FontWeight(.semibold); FontDigitVariant(.monospaced) }
            .summaryHeadings()
    }
}

// MARK: - Document text

/// The text of a PDF, Word file or slide deck, page by page, with find.
struct DocumentTextView: View {
    let document: DocumentText
    let textSize: Double
    /// Page or slide to scroll to and highlight (set by tapping "p. 3" in the summary).
    @Binding var target: Int?
    @State private var highlighted: Int?
    @State private var find = ""
    @FocusState private var findFocused: Bool

    private var parts: [DocumentText.Part] {
        let q = find.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? document.parts : document.parts.filter { $0.text.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Find in text", text: $find).textFieldStyle(.plain).focused($findFocused)
                if !find.isEmpty {
                    if let unit = document.unitName {
                        Text("\(parts.count) \(unit.lowercased())\(parts.count == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button { find = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
                Button("Find") { findFocused = true }.keyboardShortcut("f")
                    .opacity(0).frame(width: 0).accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            if let pages = document.recognizedPages, !pages.isEmpty {
                Label(pages.count == document.parts.count
                      ? "This PDF is a scan, so its text was read from the page images on this Mac. Check names and numbers."
                      : "\(pages.count) scanned page\(pages.count == 1 ? " was" : "s were") read from the page image. Check names and numbers.",
                      systemImage: "text.viewfinder")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(parts) { part in
                        VStack(alignment: .leading, spacing: 6) {
                            if let label = document.label(part) {
                                Text(label).font(.system(size: textSize * 0.85, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            let split = part.slideTextAndNotes
                            Text(split.text.isEmpty ? "(No text on this \(document.unitName?.lowercased() ?? "page"))" : split.text)
                                .font(.system(size: textSize))
                                .foregroundStyle(split.text.isEmpty ? .secondary : .primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let notes = split.notes {
                                // Speaker notes: smaller and quieter, so they don't read as slide text.
                                VStack(alignment: .leading, spacing: 2) {
                                    Label("Notes", systemImage: "text.bubble")
                                        .font(.system(size: textSize * 0.8, weight: .semibold)).foregroundStyle(.secondary)
                                    Text(notes)
                                        .font(.system(size: textSize * 0.9)).foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.leading, 10)
                                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
                                .padding(.top, 4)
                            }
                        }
                        .padding(highlighted == part.number ? 10 : 0)
                        .background(highlighted == part.number ? Color.accentColor.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .id(part.number)
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(28)
                .frame(maxWidth: .infinity)
            }
            .onAppear { reveal(target, proxy) }
            .onChange(of: target) { _, n in reveal(n, proxy) }
            }
        }
    }

    private func reveal(_ n: Int?, _ proxy: ScrollViewProxy) {
        guard let n else { return }
        find = ""
        highlighted = n
        target = nil
        // Let the list lay out the unfiltered pages first.
        DispatchQueue.main.async { withAnimation { proxy.scrollTo(n, anchor: .top) } }
    }
}

// MARK: - Transcript

struct TranscriptView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: AudioPlayer
    let recording: Recording
    let textSize: Double
    @State private var find = ""
    @FocusState private var findFocused: Bool
    @State private var renaming: Int?
    @State private var newName = ""

    private var transcript: Transcript? { recording.transcript }
    private func name(_ n: Int) -> String { Speakers.name(n, in: recording.speakerNames) }

    /// Plays from that moment, or for a video read from its captions, opens it on YouTube there.
    private func jump(to seconds: TimeInterval) {
        if !recording.hasAudio, let video = recording.video {
            NSWorkspace.shared.open(video.url(at: seconds))
        } else {
            player.seek(to: seconds)
        }
    }

    /// (index in the full transcript, segment), filtered by the find field (text or speaker name).
    private var segments: [(Int, TranscriptSegment)] {
        let all = Array((transcript?.segments ?? []).enumerated())
        let q = find.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? all : all.filter {
            $0.1.text.localizedCaseInsensitiveContains(q)
                || ($0.1.speaker.map { name($0).localizedCaseInsensitiveContains(q) } ?? false)
        }
    }

    private var activeIndex: Int? {
        guard player.isPlaying || player.currentTime > 0 else { return nil }
        return transcript?.segments.lastIndex { $0.start <= player.currentTime + 0.05 }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Find in transcript", text: $find)
                    .textFieldStyle(.plain)
                    .focused($findFocused)
                if !find.isEmpty {
                    Text("\(segments.count) matches").font(.caption).foregroundStyle(.secondary)
                    Button { find = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
                // ⌘F focuses the find field.
                Button("Find") { findFocused = true }.keyboardShortcut("f")
                    .opacity(0).frame(width: 0).accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            NameSuggestionCard(recording: recording).padding(.horizontal, 16).padding(.bottom, 8)
            speakerBar
            Divider()
            if let transcript, transcript.segments.isEmpty {
                ScrollView { Text(transcript.text).font(.system(size: textSize)).textSelection(.enabled).padding(28) }
            } else {
                ScrollViewReader { proxy in
                    // Worked out once per redraw, not once per line.
                    let rows = segments
                    let active = activeIndex
                    List(Array(rows.enumerated()), id: \.element.0) { pos, entry in
                        let (index, seg) = entry
                        VStack(alignment: .leading, spacing: 4) {
                            // Name the speaker whenever it changes.
                            if let n = seg.speaker, pos == 0 || rows[pos - 1].1.speaker != n {
                                speakerLabel(n).padding(.top, pos == 0 ? 0 : 6)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Button(formatTimestamp(seg.start)) { jump(to: seg.start) }
                                    .buttonStyle(.link)
                                    .font(.system(size: textSize * 0.85).monospacedDigit())
                                    .accessibilityLabel(recording.hasAudio ? "Play from \(spokenTime(seg.start))" : "Watch from \(spokenTime(seg.start)) on YouTube")
                                Text(seg.text).font(.system(size: textSize)).textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 2)
                        .listRowBackground(index == active ? Color.accentColor.opacity(0.12) : Color.clear)
                        .id(index)
                    }
                    .listStyle(.inset)
                    .onChange(of: activeIndex) { _, i in
                        if let i, player.isPlaying, find.isEmpty { withAnimation { proxy.scrollTo(i, anchor: .center) } }
                    }
                }
            }
        }
        .alert("Rename \(renaming.map(name) ?? "speaker")", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } })
        ) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let n = renaming { model.renameSpeaker(n, to: newName, in: recording.id) }
                renaming = nil
            }
            .keyboardShortcut(.defaultAction)
            if let n = renaming, recording.speakerNames?[n] != nil {
                Button("Use “\(Speakers.defaultName(n))”") {
                    model.renameSpeaker(n, to: "", in: recording.id)
                    renaming = nil
                }
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("The new name is used in the transcript, the summary and exports.")
        }
    }

    /// Everyone who speaks, as chips you click to rename. For older recordings, a button to add labels.
    @ViewBuilder private var speakerBar: some View {
        let speakers = transcript?.speakers ?? []
        if !speakers.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Text("Speakers").font(.caption).foregroundStyle(.secondary)
                    ForEach(speakers, id: \.self) { n in
                        Button { startRename(n) } label: {
                            HStack(spacing: 5) {
                                Circle().fill(SpeakerColor.color(n)).frame(width: 8, height: 8)
                                Text(name(n))
                                Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Rename \(name(n))")
                        .accessibilityLabel("Rename \(name(n))")
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
        } else if let t = transcript, !t.text.isEmpty, t.audioDuration >= Speakers.minimumDuration,
                  recording.noteKind == nil {
            HStack {
                Image(systemName: "person.2").foregroundStyle(.secondary)
                Text("This transcript doesn't say who's speaking.").font(.caption).foregroundStyle(.secondary)
                Button("Label Speakers") { model.labelSpeakers(recording.id) }
                    .controlSize(.small)
                    .help("Transcribes again with speaker labels, then rewrites the summary")
                Spacer()
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
        }
    }

    private func speakerLabel(_ n: Int) -> some View {
        Button { startRename(n) } label: {
            HStack(spacing: 5) {
                Circle().fill(SpeakerColor.color(n)).frame(width: 8, height: 8)
                Text(name(n))
                    .font(.system(size: textSize * 0.85, weight: .semibold))
                    .foregroundStyle(.primary)
            }
        }
        .buttonStyle(.plain)
        .help("Rename \(name(n))")
    }

    private func startRename(_ n: Int) {
        newName = recording.speakerNames?[n] ?? ""
        renaming = n
    }
}

/// A steady color per speaker, used on the dot beside the name. The name stays in the label color so it remains readable.
enum SpeakerColor {
    static let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .brown, .indigo]
    static func color(_ n: Int) -> Color { palette[(max(n, 1) - 1) % palette.count] }
}

func spokenTime(_ t: TimeInterval) -> String {
    Duration.seconds(Int(t)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
}

// MARK: - Player

struct PlayerBar: View {
    @EnvironmentObject var player: AudioPlayer
    @State private var scrubbing: Double?

    var body: some View {
        HStack(spacing: 12) {
            Button { player.skip(-10) } label: { Image(systemName: "gobackward.10") }
                .accessibilityLabel("Back 10 seconds")
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Button { player.skip(10) } label: { Image(systemName: "goforward.10") }
                .accessibilityLabel("Forward 10 seconds")
            Text(formatTimestamp(scrubbing ?? player.currentTime))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Slider(value: Binding(
                get: { scrubbing ?? player.currentTime },
                set: { scrubbing = $0 }),
                   in: 0...max(player.duration, 1)) { editing in
                if !editing, let s = scrubbing { player.seek(to: s, andPlay: player.isPlaying); scrubbing = nil }
            }
            .accessibilityLabel("Playback position")
            .accessibilityValue(spokenTime(player.currentTime))
            Text(formatTimestamp(player.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Picker("Speed", selection: $player.rate) {
                ForEach([0.75, 1, 1.25, 1.5, 2] as [Float], id: \.self) { Text("\($0.formatted())×").tag($0) }
            }
            .labelsHidden()
            .frame(width: 70)
            .help("Playback speed")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }
}

/// "Speaker 1 might be Maria…" with a button to use the names, guessed from people introducing
/// themselves or being addressed in the recording.
struct NameSuggestionCard: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording

    var body: some View {
        let names = recording.pendingNameSuggestions
        if !names.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.badge.questionmark").foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Speakers.suggestionSentence(names))
                    Text("Based on what people said in the recording.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Not Now") { model.dismissNameSuggestions(in: recording.id) }
                Button(names.count == 1 ? "Use Name" : "Use Names") { model.acceptSuggestedNames(names, in: recording.id) }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .padding(10)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// Links in plain text (action items) styled like the summary's: accent color, semibold,
/// even-width digits, so a time looks the same everywhere.
enum SourceLinkStyle {
    static func attributed(_ markdown: String, size: Double) -> AttributedString {
        guard var out = try? AttributedString(markdown: markdown) else { return AttributedString(markdown) }
        for run in out.runs where run.link != nil {
            out[run.range].font = .system(size: size, weight: .semibold).monospacedDigit()
            out[run.range].foregroundColor = .accentColor
        }
        return out
    }
}

// MARK: - Writing and editing

/// Edits a summary or note as Markdown, or writes a new note.
struct NoteEditor: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording
    let textSize: Double
    @State private var title = ""
    @State private var text = ""
    @FocusState private var focus: Field?
    enum Field { case title, body }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(recording.isWritten ? "Title (or leave empty to use the first line)" : "Title", text: $title)
                .textFieldStyle(.plain)
                .font(.system(size: textSize + 8, weight: .semibold))
                .focused($focus, equals: .title)
                .onSubmit { focus = .body }
            Divider()
            TextEditor(text: $text)
                .font(.system(size: textSize))
                .scrollContentBackground(.hidden)
                .focused($focus, equals: .body)
                .accessibilityLabel("Note text")
            Divider()
            HStack(spacing: 10) {
                Text("Markdown works: # heading, - list, - [ ] task. Times like [01:23] stay linked to the audio.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelEdit() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { model.saveEdit(recording.id, title: title, body: text) }
                    .keyboardShortcut("s")
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: 760)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if let draft = model.draft, draft.id == recording.id {
                title = draft.title
                text = draft.body
            } else {
                title = recording.isWritten && recording.titleIsAutomatic ? "" : recording.title
                text = recording.editableText
            }
            focus = recording.isWritten && text.isEmpty && title.isEmpty ? .title : .body
        }
        .onChange(of: title) { keepDraft() }
        .onChange(of: text) { keepDraft() }
    }

    private func keepDraft() {
        guard model.editingID == recording.id else { return }
        model.draft = .init(id: recording.id, title: title, body: text)
    }
}

/// Shown on an item in Recently Deleted.
struct DeletedBanner: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "trash").foregroundStyle(.secondary)
            Text(daysLeft).font(.callout)
            Spacer()
            Button("Put Back") { model.restore(recording.id) }
            Button("Delete Now…", role: .destructive) { model.pendingDelete = recording.id }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.quaternary.opacity(0.5))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var daysLeft: String {
        guard let d = recording.deletedAt else { return "" }
        let left = max(0, LibraryFiles.trashDays - (Calendar.current.dateComponents([.day], from: d, to: Date()).day ?? 0))
        return "In Recently Deleted. Removed for good in \(left) day\(left == 1 ? "" : "s")."
    }
}

/// Questions about this recording. Answers stay on the device, using the same summarizer as the note.
struct AskBox: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording
    @State private var question = ""

    private var asking: Bool { model.askingID == recording.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Ask", systemImage: "text.bubble")
                .font(.headline)
            if (recording.questions ?? []).isEmpty && !asking {
                Text("Ask what was decided, who is doing what, or what was said about a topic.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array((recording.questions ?? []).enumerated()), id: \.offset) { _, turn in
                VStack(alignment: .leading, spacing: 6) {
                    Text(turn.question)
                        .font(.subheadline.weight(.semibold))
                    Text(turn.answer)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(alignment: .center, spacing: 8) {
                TextField("Ask a question", text: $question)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                    .disabled(asking)
                if asking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Writing an answer")
                }
                Button("Ask", action: send)
                    .disabled(asking || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.top, 4)
    }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        question = ""
        model.ask(q, about: recording.id) { question = q }
    }
}

extension View {
    /// Section headings sized below the note's title: "In short", "Key points" read as sections, not banners.
    func summaryHeadings() -> some View {
        self
            .markdownBlockStyle(\.heading1) { c in
                c.label.markdownMargin(top: 20, bottom: 8).markdownTextStyle { FontWeight(.bold); FontSize(.em(1.3)) }
            }
            .markdownBlockStyle(\.heading2) { c in
                c.label.markdownMargin(top: 18, bottom: 6).markdownTextStyle { FontWeight(.semibold); FontSize(.em(1.15)) }
            }
            .markdownBlockStyle(\.heading3) { c in
                c.label.markdownMargin(top: 14, bottom: 4).markdownTextStyle { FontWeight(.semibold); FontSize(.em(1.0)) }
            }
    }
}
