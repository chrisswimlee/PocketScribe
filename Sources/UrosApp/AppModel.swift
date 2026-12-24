import AppKit
import AVFoundation
import Foundation
import UrosCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var recordings: [Recording] = []
    /// Items in Recently Deleted, most recently deleted first. Kept for 30 days.
    @Published var trash: [Recording] = []
    /// The item whose text is open in the editor.
    @Published private(set) var editingID: Recording.ID?
    /// What has been typed in the open editor but not saved yet. Kept here, not in the view, so
    /// looking at another note (or a recording finishing) doesn't lose it.
    var draft: EditDraft?
    struct EditDraft {
        let id: Recording.ID
        var title: String
        var body: String
    }
    /// Just moved to Recently Deleted: a toast offers Undo for a few seconds.
    @Published var undoDeleteID: Recording.ID?
    /// A new summary the user has to confirm, because it would replace text they edited.
    struct RewriteRequest: Identifiable {
        let id: Recording.ID
        /// Captured when the dialog is shown, so dismissing the dialog cannot drop the rewrite.
        let run: () -> Void
    }
    @Published var rewriteRequest: RewriteRequest?
    @Published var confirmEmptyTrash = false
    @Published var selection: Recording.ID? {
        didSet {
            player.load(selected.flatMap { $0.hasAudio ? audioURL(for: $0) : nil })
            if selection != nil { page = .notes }
        }
    }
    /// What the detail area shows when no note is picked: the library or the To-dos list.
    @Published var page: SidebarPage = .notes
    /// The sidebar's search text (people and tags in a note fill it in).
    @Published var search = ""
    /// The Open Quickly panel (⇧⌘O).
    @Published var showQuickOpen = false
    @Published var errorMessage: String?
    /// A short confirmation shown at the bottom of the detail view, e.g. "Added 3 reminders".
    @Published var notice: String?

    // Progress of the item being processed
    @Published var progress: Double?
    @Published var progressText = ""

    // Recording
    @Published var isRecording = false
    @Published var recordingStartedAt: Date?
    /// Input level and live transcript. Its own object, so the many updates a second while
    /// recording only redraw the meter and the caption, not every view that reads this model.
    let liveState = LiveCaptureState()
    /// Notes typed while recording. The summary uses them as its outline.
    @Published var recordingNotes = ""
    /// True for the voice shortcut and the Voice Note command, which stay microphone-only.
    @Published var recordingIsVoiceNote = false
    /// A call app came to the front. Recording starts only if the user accepts.
    @Published var meetingOffer: MeetingOffer?
    /// Which note an answer is being written for.
    @Published var askingID: Recording.ID?

    struct MeetingOffer: Equatable {
        var bundleID: String
        var appName: String
    }

    // UI requests coming from menus / menu bar
    @Published var showImporter = false
    @Published var showAddLink = false
    @Published var pendingDelete: Recording.ID?
    @Published var pendingRename: Recording.ID?

    let settings = AppSettings()
    let player = AudioPlayer()

    private let transcriber = Transcriber()
    private var capture: CaptureEngine?
    private var systemAudio: SystemAudioTap?
    private var live: LiveTranscriber?
    /// Set synchronously, before the permission prompt, so a second tap cannot start another recorder.
    private var recordingGate = RecordingStart()
    private var currentRecordingID: Recording.ID?
    private var worker: Task<Void, Never>?
    private var workingOn: Recording.ID?
    private var meetingObserver: NSObjectProtocol?
    private var meetingDismissedUntil: [String: Date] = [:]
    private var pendingMeeting: CalendarMatch.Event?
    private var meetingGeneration = UUID()
    /// The live speech model is still unloading. Transcription waits so it doesn't load a second copy.
    private var releasingSpeechModel = false
    private var forceCallAudio = false
    private var callAudioNoticeShown = false

    static let audioTypes: [UTType] = [.audio, .movie]
    /// Everything the importer and drag and drop accept: audio, video and documents.
    static let importTypes: [UTType] = audioTypes + DocumentReader.contentTypes

    // MARK: Storage

    static var supportDir: URL { SupportFolder.directory }
    private var libraryDir: URL { Self.supportDir.appending(path: "Library") }
    private var audioDir: URL { Self.supportDir.appending(path: "Audio") }

    func audioURL(for r: Recording) -> URL { audioDir.appending(path: r.audioFileName) }

    var selected: Recording? { recordings.first { $0.id == selection } ?? trash.first { $0.id == selection } }

    private init() {
        load()
        recoverInterruptedRecordings()
        GlobalHotKey.shared.onPress = { [weak self] in self?.voiceShortcutPressed() }
        GlobalHotKey.shared.onRelease = { [weak self] in self?.voiceShortcutReleased() }
        DispatchQueue.main.async { self.applyVoiceShortcut() }
        // Anything interrupted by a quit goes back in the queue.
        for i in recordings.indices where recordings[i].status == .processing {
            recordings[i].status = .queued
        }
        processQueue()
    }

    private func load() {
        let loaded = LibraryFiles.load(Recording.self, from: libraryDir)
        let all = loaded.items.sorted { $0.createdAt > $1.createdAt }
        // Recently Deleted keeps items for 30 days.
        for r in all where LibraryFiles.isExpired(deletedAt: r.deletedAt) { removeFiles(of: r) }
        recordings = all.filter { $0.deletedAt == nil }
        trash = all.filter { $0.deletedAt != nil && !LibraryFiles.isExpired(deletedAt: $0.deletedAt) }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        errorMessage = LibraryFiles.unreadableMessage(loaded.unreadable, in: libraryDir)
    }

    /// A recording that was still going when the app quit, crashed or ran out of battery is
    /// added back to the library and transcribed. Recordings are CAF files, which stay
    /// playable up to the moment they were cut off.
    private func recoverInterruptedRecordings() {
        let known = Set((recordings + trash).map(\.audioFileName))
        let orphans = LibraryFiles.orphanRecordings(in: audioDir, known: known)
        guard !orphans.isEmpty else { return }
        for url in orphans {
            let started = LibraryFiles.creationDate(of: url)
            let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) ?? UUID()
            var r = Recording(id: id, title: Recording.defaultRecordingTitle(started), createdAt: started,
                              audioFileName: url.lastPathComponent)
            r.duration = LibraryFiles.duration(of: url)
            save(r)
            recordings.append(r)
        }
        recordings.sort { $0.createdAt > $1.createdAt }
        let n = orphans.count
        let message = (n == 1 ? "A recording" : "\(n) recordings")
            + " stopped when Uros quit unexpectedly. Everything up to that moment was saved and is being transcribed now."
        errorMessage = [errorMessage, message].compactMap { $0 }.joined(separator: "\n\n")
    }

    private func save(_ r: Recording) {
        do {
            try LibraryFiles.save(r, id: r.id, in: libraryDir)
        } catch {
            errorMessage = "Couldn't save “\(r.title)”: \(error.localizedDescription)"
        }
    }

    private func isSaved(_ id: Recording.ID) -> Bool {
        FileManager.default.fileExists(atPath: libraryDir.appending(path: "\(id.uuidString).json").path(percentEncoded: false))
    }

    private func update(_ id: Recording.ID, _ change: (inout Recording) -> Void) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        change(&recordings[i])
        save(recordings[i])
    }

    // MARK: Library actions

    func rename(_ id: Recording.ID, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        update(id) { $0.title = t; $0.titleIsAutomatic = false }
    }

    /// Moves an item to Recently Deleted, where it can be put back for 30 days.
    func delete(_ id: Recording.ID) {
        if editingID == id { finishOpenEdit() }
        if workingOn == id { requeueWhenStopped = id; cancelProcessing() }
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        var r = recordings[i]
        if selection == id { selection = nil }
        recordings.remove(at: i)
        // A typed note with nothing in it isn't worth keeping.
        if r.isWritten, (r.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            removeFiles(of: r)
            return
        }
        r.deletedAt = Date()
        // Put back mid-processing: it goes back in the queue.
        if r.status == .processing { r.status = .queued }
        save(r)
        trash.insert(r, at: 0)
        if let undo = NSApp.keyWindow?.undoManager {
            undo.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { model.restore(id) } }
            undo.setActionName("Delete")
        }
        undoDeleteID = id
        undoTask?.cancel()
        undoTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled, self?.undoDeleteID == id { self?.undoDeleteID = nil }
        }
    }
    private var undoTask: Task<Void, Never>?

    /// Puts an item from Recently Deleted back in the library.
    func restore(_ id: Recording.ID) {
        guard let i = trash.firstIndex(where: { $0.id == id }) else { return }
        var r = trash.remove(at: i)
        r.deletedAt = nil
        save(r)
        recordings.append(r)
        recordings.sort { $0.createdAt > $1.createdAt }
        if undoDeleteID == id { undoDeleteID = nil }
        processQueue()
    }

    /// Removes an item from Recently Deleted for good: its text, summary and file.
    func deleteForever(_ id: Recording.ID) {
        guard let i = trash.firstIndex(where: { $0.id == id }) else { return }
        let r = trash.remove(at: i)
        if selection == id { selection = nil }
        removeFiles(of: r)
    }

    func emptyTrash() {
        if let s = selection, trash.contains(where: { $0.id == s }) { selection = nil }
        for r in trash { removeFiles(of: r) }
        trash.removeAll()
    }

    private func removeFiles(of r: Recording) {
        try? FileManager.default.removeItem(at: libraryDir.appending(path: "\(r.id.uuidString).json"))
        // A typed note has no file of its own: never remove the Audio folder itself.
        if !r.audioFileName.isEmpty { try? FileManager.default.removeItem(at: audioURL(for: r)) }
    }

    // MARK: Writing and editing

    /// Starts a new typed note and opens it in the editor. It is saved when the editor is.
    func newNote() {
        finishOpenEdit()
        let r = Recording.writtenNote()
        recordings.insert(r, at: 0)
        selection = r.id
        editingID = r.id
    }

    func beginEdit(_ id: Recording.ID) {
        guard editingID != id else { return }
        finishOpenEdit()
        editingID = id
    }

    /// Saves what was typed before the editor goes away without Save or Cancel: another note is
    /// opened for editing, this one is deleted, or the app quits.
    func finishOpenEdit() {
        guard let id = editingID else { return }
        if let draft, draft.id == id {
            saveEdit(id, title: draft.title, body: draft.body)
        } else {
            cancelEdit()
        }
    }

    /// Saves the editor. The AI's first version is kept so it can be restored.
    func saveEdit(_ id: Recording.ID, title: String, body: String) {
        editingID = nil
        draft = nil
        guard let r = recordings.first(where: { $0.id == id }) else { return }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.isWritten, text.isEmpty, newTitle.isEmpty {
            // An empty typed note: drop it rather than keep a blank page.
            recordings.removeAll { $0.id == id }
            removeFiles(of: r)
            if selection == id { selection = nil }
            return
        }
        update(id) { $0.applyEdit(title: title, body: body) }
    }

    /// Closes the editor without saving. A new typed note that was never saved goes away.
    func cancelEdit() {
        guard let id = editingID else { return }
        editingID = nil
        draft = nil
        if let r = recordings.first(where: { $0.id == id }), r.isWritten, !isSaved(id) {
            recordings.removeAll { $0.id == id }
            if selection == id { selection = nil }
        }
    }

    /// Goes back to the version the AI wrote, before the user's edits.
    func restoreOriginal(_ id: Recording.ID) {
        update(id) { r in
            guard let original = r.originalSummary else { return }
            let before = r.actionLines
            r.summary = original
            r.originalSummary = nil
            r.editedAt = nil
            r.remapActionMarks(from: before)
        }
    }

    /// True when rewriting would replace the user's own edits, so we ask first.
    private func asksBeforeRewrite(_ id: Recording.ID, then action: @escaping () -> Void) -> Bool {
        guard recordings.first(where: { $0.id == id })?.editedAt != nil else { return false }
        rewriteRequest = RewriteRequest(id: id, run: action)
        return true
    }

    func cancelPendingRewrite() { rewriteRequest = nil }

    func toggleAction(_ index: Int, in id: Recording.ID) {
        update(id) { r in
            if r.checkedActions.contains(index) { r.checkedActions.remove(index) } else { r.checkedActions.insert(index) }
        }
    }

    // MARK: Speakers

    func renameSpeaker(_ speaker: Int, to name: String, in id: Recording.ID) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        update(id) { r in
            var names = r.speakerNames ?? [:]
            names[speaker] = (t.isEmpty || t == Speakers.defaultName(speaker)) ? nil : t
            r.speakerNames = names.isEmpty ? nil : names
        }
        if t.isEmpty || t == Speakers.defaultName(speaker) {
            if let embedding = recordings.first(where: { $0.id == id })?.speakerEmbeddings?[speaker] {
                VoiceMemoryStore.forget(embedding: embedding)
            }
        } else {
            rememberVoices([speaker: t], in: id)
        }
    }

    /// Transcribes again with speaker labels (for recordings made before labels existed),
    /// then writes a new summary that can say who does what.
    func labelSpeakers(_ id: Recording.ID, replacingEdits: Bool = false) {
        if !replacingEdits, asksBeforeRewrite(id, then: { [weak self] in self?.labelSpeakers(id, replacingEdits: true) }) { return }
        if !settings.labelSpeakers { settings.labelSpeakers = true }
        update(id) { $0.transcript = nil; $0.speakerNames = nil; $0.speakerEmbeddings = nil; $0.status = .queued; $0.errorMessage = nil }
        processQueue()
    }

    /// Rewrites a recording as a note or as a meeting summary (keeps the transcript).
    func setSummaryStyle(_ style: SummaryStyle, for id: Recording.ID, replacingEdits: Bool = false) {
        if !replacingEdits, asksBeforeRewrite(id, then: { [weak self] in self?.setSummaryStyle(style, for: id, replacingEdits: true) }) { return }
        update(id) { r in
            r.summaryStyle = style
            // Notes made before speakers were labeled on short recordings: label them now,
            // so the meeting summary can say who does what.
            if style == .meeting, settings.labelSpeakers, let t = r.transcript, t.speakers.isEmpty,
               t.audioDuration >= Speakers.minimumDuration {
                r.transcript = nil
                r.speakerNames = nil
                r.speakerEmbeddings = nil
            }
            r.status = .queued
            r.errorMessage = nil
        }
        processQueue()
    }

    /// Uses the speaker names guessed from the conversation ("I'm Maria").
    func acceptSuggestedNames(_ names: [Int: String], in id: Recording.ID) {
        update(id) { r in
            var all = r.speakerNames ?? [:]
            for (n, name) in names where (all[n] ?? "").isEmpty { all[n] = name }
            r.speakerNames = all.isEmpty ? nil : all
            r.nameSuggestionsDismissed = true
        }
        rememberVoices(names, in: id)
    }

    func dismissNameSuggestions(in id: Recording.ID) {
        update(id) { $0.nameSuggestionsDismissed = true }
    }

    // MARK: Action items → Reminders / Calendar

    /// Action item lines of a recording: the "Action items" section, or a voice note's tasks.
    func actionItems(of r: Recording) -> [String] {
        guard let s = r.summary else { return [] }
        if r.noteKind != nil {
            return SummaryLayout.noteBlocks(s).compactMap { if case .task(_, let t) = $0 { return t } else { return nil } }
        }
        // With owners shown as the names guessed from the recording, as on screen.
        return SummaryLayout.splitActions(r.displaySummary ?? s).actions
    }

    func sendToReminders(_ indices: [Int], in id: Recording.ID) {
        guard let r = recordings.first(where: { $0.id == id }) else { return }
        let lines = actionItems(of: r)
        let picked = indices.filter { $0 < lines.count }
        guard !picked.isEmpty else { return }
        let items = picked.map { ActionItem(lines[$0], speakerNames: r.speakerNames, spokenOn: r.createdAt) }
        Task {
            do {
                let n = try await ActionItemSender.shared.addReminders(items, from: r.title)
                update(id) { $0.sentToReminders = ($0.sentToReminders ?? []).union(picked) }
                showNotice(n == 1 ? "Added to Reminders: \(items[0].title)" : "Added \(n) reminders")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func addToCalendar(_ index: Int, in id: Recording.ID) {
        guard let r = recordings.first(where: { $0.id == id }) else { return }
        let lines = actionItems(of: r)
        guard index < lines.count else { return }
        let item = ActionItem(lines[index], speakerNames: r.speakerNames, spokenOn: r.createdAt)
        Task {
            do {
                let start = try await ActionItemSender.shared.addEvent(item, from: r.title)
                update(id) { $0.sentToCalendar = ($0.sentToCalendar ?? []).union([index]) }
                showNotice("Added to Calendar, \(start.formatted(date: .abbreviated, time: .shortened))")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private var noticeTask: Task<Void, Never>?
    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func ask(_ question: String, about id: Recording.ID, restore: @escaping () -> Void = {}) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, askingID == nil, let r = recordings.first(where: { $0.id == id }), let transcript = r.transcript else {
            restore()
            return
        }
        askingID = id
        let history = r.questions ?? []
        let summary = r.summary
        let names = r.speakerNames
        let engine = settings.engineSettings.makeEngine()
        Task { [weak self] in
            do {
                let answer = try await Summarizer(engine: engine).ask(
                    q, transcript: transcript, summary: summary, history: history, speakerNames: names)
                self?.update(id) { item in
                    var turns = item.questions ?? []
                    turns.append(AskedTurn(question: q, answer: answer))
                    item.questions = turns
                }
            } catch {
                self?.errorMessage = error.localizedDescription
                restore()
            }
            if self?.askingID == id { self?.askingID = nil }
        }
    }

    private func rememberVoices(_ names: [Int: String], in id: Recording.ID) {
        guard let r = recordings.first(where: { $0.id == id }) else { return }
        VoiceMemoryStore.remember(names, embeddings: r.speakerEmbeddings)
    }

    func copySummary(_ id: Recording.ID? = nil) {
        guard let r = recordings.first(where: { $0.id == (id ?? selection) }), let s = r.summary else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(r.displaySummary ?? s, forType: .string)
    }

    func exportSelected() {
        guard let r = selected else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(r.title).md"
        if panel.runModal() == .OK, let url = panel.url {
            do { try r.markdown.write(to: url, atomically: true, encoding: .utf8) } catch { errorMessage = error.localizedDescription }
        }
    }

    // MARK: Import

    /// Copies files into the library and queues them. Audio and video get transcribed;
    /// PDFs, Word files, slide decks and text files get read. Anything else is skipped.
    func importFiles(_ urls: [URL]) {
        let result = LibraryImport.importFiles(urls, into: audioDir, audioTypes: Self.audioTypes)
        if let message = result.message { errorMessage = message }
        guard !result.items.isEmpty else { return }
        for r in result.items { save(r) }
        recordings.insert(contentsOf: result.items, at: 0)
        selection = result.items.first?.id
        processQueue()
    }

    /// Adds the YouTube video linked in `text` and queues it. False when there is no video link.
    /// A video already in the library is opened instead of added twice.
    @discardableResult
    func addVideoLink(_ text: String) -> Bool {
        guard let videoID = YouTubeLink.firstVideoID(in: text) else { return false }
        if let existing = recordings.first(where: { $0.video?.videoID == videoID }) {
            selection = existing.id
            showNotice("This video is already in your library")
            return true
        }
        let item = Recording.youTube(videoID: videoID)
        save(item)
        recordings.insert(item, at: 0)
        selection = item.id
        processQueue()
        return true
    }

    /// Drag and drop: files are imported, and YouTube links (dragged from a browser) are added.
    func importDropped(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        let links = urls.filter { !$0.isFileURL }
        var added = false
        for link in links where addVideoLink(link.absoluteString) { added = true }
        if !files.isEmpty { importFiles(files) }
        if files.isEmpty, !links.isEmpty, !added {
            errorMessage = "Only YouTube video links can be added. Drop a link to one video, like youtube.com/watch?v=…"
        }
    }

    // MARK: Processing queue

    var isProcessing: Bool { workingOn != nil }
    func isWorking(on id: Recording.ID) -> Bool { workingOn == id }
    var queuedCount: Int { recordings.filter { $0.status == .queued }.count }

    func retry(_ id: Recording.ID, replacingEdits: Bool = false) {
        guard recordings.first(where: { $0.id == id })?.isWritten == false else { return }
        if !replacingEdits, asksBeforeRewrite(id, then: { [weak self] in self?.retry(id, replacingEdits: true) }) { return }
        update(id) { $0.status = .queued; $0.errorMessage = nil }
        processQueue()
    }

    func cancelProcessing() {
        worker?.cancel()
    }

    private func processQueue() {
        guard !releasingSpeechModel else { return }
        guard workingOn == nil,
              let next = recordings.filter({ $0.status == .queued }).min(by: { $0.createdAt < $1.createdAt })
        else { return }
        let id = next.id
        workingOn = id
        update(id) { $0.status = .processing; $0.errorMessage = nil }
        progress = 0
        progressText = "Starting…"
        worker = Task { [weak self] in
            await self?.run(id)
            guard let self else { return }
            if self.requeueWhenStopped == id { self.requeueWhenStopped = nil }
            self.workingOn = nil
            self.progress = nil
            self.processQueue()
        }
    }

    /// Set when the item being worked on is deleted, which stops the job.
    private var requeueWhenStopped: Recording.ID?

    /// A job that stopped early. Stopped by the user or by an error, the item says so.
    /// Stopped because the item was deleted, it isn't a failure: if the item has been put
    /// back by the time the job winds down, it waits its turn again.
    private func markStopped(_ id: Recording.ID, _ message: String) {
        if requeueWhenStopped == id {
            update(id) { $0.status = .queued; $0.errorMessage = nil }
        } else {
            update(id) { $0.status = .failed; $0.errorMessage = message }
        }
    }

    private func setProgress(_ value: Double?, _ text: String, for id: Recording.ID? = nil) {
        // Late callbacks from a finished/cancelled job must not overwrite the next job's progress.
        if let id, id != workingOn { return }
        progress = value
        progressText = text
    }

    /// Transcription and summary. The work itself is shared with the iPhone app.
    private func run(_ id: Recording.ID) async {
        let settings = self.settings
        await LibraryWorker.run(
            id: id,
            transcriber: transcriber,
            asrModel: settings.asrModel,
            labelSpeakers: settings.labelSpeakers,
            engineSettings: settings.engineSettings,
            suggestTitles: settings.suggestTitles,
            audioDirectory: audioDir,
            callbacks: .init(
                progress: { [weak self] value, text in self?.setProgress(value, text, for: id) },
                update: { [weak self] change in self?.update(id, change) },
                current: { [weak self] in self?.recordings.first { $0.id == id } },
                audioReady: { [weak self] url in
                    guard let self, self.selection == id else { return }
                    self.player.load(url)
                },
                stopped: { [weak self] message in self?.markStopped(id, message) }
            )
        )
    }


    // MARK: Voice shortcut (tap to start/stop, or hold to talk)

    private var shortcutDownAt: Date?
    private var recordingFromShortcut = false

    func applyVoiceShortcut() {
        if settings.voiceShortcutEnabled { GlobalHotKey.shared.register() } else { GlobalHotKey.shared.unregister() }
    }

    private func voiceShortcutPressed() {
        if isRecording {
            shortcutDownAt = nil
            stopRecording()
        } else if recordingGate.isStarting {
            pendingStopAfterStart = true
        } else {
            shortcutDownAt = Date()
            recordingFromShortcut = true
            pendingStopAfterStart = false
            startRecording()
        }
    }

    private func voiceShortcutReleased() {
        guard let down = shortcutDownAt else { return }
        shortcutDownAt = nil
        // Held longer than half a second: push-to-talk, so releasing stops.
        if Date().timeIntervalSince(down) > 0.5 {
            if isRecording { stopRecording() } else { pendingStopAfterStart = true }
        }
    }

    /// Release arrived before the recorder finished starting (permission prompt etc.).
    private var pendingStopAfterStart = false

    // MARK: Recording

    /// A voice note from the + menu: same as pressing the voice shortcut once (tap it again to stop).
    func startVoiceNote() {
        guard !isRecording, !recordingGate.isStarting else { return }
        recordingFromShortcut = true
        pendingStopAfterStart = false
        startRecording()
    }

    func toggleRecording() {
        if isRecording { stopRecording() }
        else if !recordingGate.isStarting {
            recordingFromShortcut = false
            pendingStopAfterStart = false
            startRecording()
        }
    }

    func recordMeetingOffer() {
        meetingOffer = nil
        guard !isRecording, !recordingGate.isStarting else { return }
        recordingFromShortcut = false
        pendingStopAfterStart = false
        forceCallAudio = true
        startRecording()
    }

    func dismissMeetingOffer() {
        if let id = meetingOffer?.bundleID {
            meetingDismissedUntil[id] = Date().addingTimeInterval(30 * 60)
        }
        meetingOffer = nil
    }

    func watchForMeetings() {
        guard meetingObserver == nil else { return }
        meetingObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.considerMeeting(note) }
        }
        considerMeeting(nil)
    }

    private func considerMeeting(_ note: Notification?) {
        guard settings.offerToRecordCalls, !isRecording, !recordingGate.isStarting else { return }
        let app: NSRunningApplication?
        if let note {
            app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        } else {
            app = NSWorkspace.shared.frontmostApplication
        }
        guard let app, let bundleID = app.bundleIdentifier, bundleID != Bundle.main.bundleIdentifier else { return }
        if let until = meetingDismissedUntil[bundleID], until > Date() { return }
        let title = MeetingWindows.title(pid: app.processIdentifier)
        guard let name = MeetingApps.offer(bundleID: bundleID, windowTitle: title) else { return }
        guard meetingOffer?.bundleID != bundleID else { return }
        meetingOffer = MeetingOffer(bundleID: bundleID, appName: name)
        NSApp.requestUserAttention(.informationalRequest)
    }

    private func startRecording() {
        guard recordingGate.claim() else { return }
        let voiceNote = recordingFromShortcut
        let mixCall = !voiceNote && (forceCallAudio || settings.captureCallAudio)
        forceCallAudio = false
        meetingOffer = nil
        pendingMeeting = nil
        let generation = UUID()
        meetingGeneration = generation
        if !voiceNote {
            Task { @MainActor [weak self] in
                let meeting = await CalendarMatch.currentMeeting()
                guard let self, self.meetingGeneration == generation else { return }
                self.pendingMeeting = meeting
            }
        }
        AVAudioApplication.requestRecordPermission { granted in
            Task { @MainActor in
                guard granted else {
                    self.recordingGate.failed()
                    self.errorMessage = "Microphone access is off. Turn it on in System Settings › Privacy & Security › Microphone."
                    return
                }
                let id = UUID()
                let name = "\(id.uuidString).\(LibraryFiles.recordingExtension)"
                let url = self.audioDir.appending(path: name)
                do {
                    let engine = CaptureEngine()
                    engine.onLevel = { level in
                        Task { @MainActor in self.liveState.setLevel(level) }
                    }
                    engine.onSamples = { samples in
                        Task { @MainActor in self.live?.push(samples) }
                    }
                    engine.onInputLost = { message in
                        Task { @MainActor in
                            guard self.capture === engine else { return }
                            self.stopRecording()
                            self.errorMessage = message
                        }
                    }
                    try engine.start(url: url, mixCallAudio: mixCall)
                    self.recordingGate.began()
                    self.capture = engine
                    self.currentRecordingID = id
                    self.isRecording = true
                    self.recordingStartedAt = Date()
                    self.recordingNotes = ""
                    self.recordingIsVoiceNote = voiceNote
                    self.liveState.reset()
                    // Not while the speech model still has to download: that would fetch ~500 MB
                    // during the call, and stopping would cancel it halfway.
                    if !voiceNote, LiveTranscriber.isInstalled(self.settings.asrModel) { self.beginLiveTranscript() }
                    if mixCall { self.beginCallAudio() }
                    if voiceNote { ListeningHUD.shared.show(model: self) }
                    if self.pendingStopAfterStart { self.pendingStopAfterStart = false; self.stopRecording() }
                } catch {
                    self.recordingGate.failed()
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func beginLiveTranscript() {
        let transcriber = LiveTranscriber(model: settings.asrModel)
        live = transcriber
        liveState.status = "Preparing live transcript…"
        transcriber.start(onText: { [weak self] settled, changing in
            Task { @MainActor in self?.liveState.setText(settled: settled, changing: changing) }
        }, onFailure: { [weak self] in
            Task { @MainActor in self?.liveState.status = "" }
        })
    }

    private func beginCallAudio() {
        let tap = SystemAudioTap()
        systemAudio = tap
        tap.onSamples = { [weak self] samples, hostTime in
            Task { @MainActor in
                self?.capture?.addCallAudio(samples, at: hostTime)
            }
        }
        tap.onFailure = { [weak self] message in
            Task { @MainActor in
                guard let self, !self.callAudioNoticeShown else { return }
                self.callAudioNoticeShown = true
                self.errorMessage = message
            }
        }
        Task { [weak self] in
            do {
                try await tap.start()
            } catch {
                await MainActor.run {
                    guard let self, !self.callAudioNoticeShown else { return }
                    self.callAudioNoticeShown = true
                    self.errorMessage = "Recording the microphone. Allow Screen Recording in System Settings › Privacy & Security to include call audio."
                }
            }
        }
    }

    private func stopRecording() {
        guard let engine = capture, let id = currentRecordingID else { return }
        let started = recordingStartedAt ?? Date()
        let url = engine.url
        systemAudio?.stop()
        systemAudio = nil
        do { try engine.stop() } catch { errorMessage = error.localizedDescription }
        let finishing = self.live
        self.live = nil
        capture = nil
        currentRecordingID = nil
        recordingGate.ended()
        isRecording = false
        recordingIsVoiceNote = false
        recordingStartedAt = nil
        liveState.reset()
        let notes = recordingNotes
        recordingNotes = ""
        guard let url else {
            releaseSpeechModel(finishing)
            return
        }
        var rec = Recording(id: id, title: Recording.defaultRecordingTitle(started), createdAt: started,
                            audioFileName: url.lastPathComponent)
        rec.duration = LibraryFiles.duration(of: url)
        let tooShort = (rec.duration ?? 0) < 0.6
        if recordingFromShortcut { rec.summaryStyle = .note }
        if recordingFromShortcut {
            recordingFromShortcut = false
            ListeningHUD.shared.hide(after: tooShort ? 0 : 1.4)
        }
        if tooShort {
            try? FileManager.default.removeItem(at: url)
            pendingMeeting = nil
            releaseSpeechModel(finishing)
            return
        }
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { rec.scratchpad = trimmed }
        if let meeting = pendingMeeting {
            let title = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                rec.title = title
                rec.titleIsAutomatic = false
            }
            if !meeting.attendees.isEmpty { rec.attendees = meeting.attendees }
        }
        pendingMeeting = nil
        save(rec)
        recordings.insert(rec, at: 0)
        selection = id
        releaseSpeechModel(finishing)
    }

    /// Waits until the live speech model is gone, then carries on with the queue. Transcription
    /// stays queued until then, so it doesn't load a second copy of the model. The queue runs even
    /// when the recording was thrown away: other items may have been held back meanwhile.
    private func releaseSpeechModel(_ live: LiveTranscriber?) {
        guard let live else {
            processQueue()
            return
        }
        releasingSpeechModel = true
        Task { @MainActor in
            await live.stop()
            self.releasingSpeechModel = false
            self.processQueue()
        }
    }
}
