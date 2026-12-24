import AVFoundation
import EventKit
import Foundation
import UrosCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var recordings: [Recording] = []
    /// Items in Recently Deleted, most recently deleted first. Kept for 30 days.
    @Published var trash: [Recording] = []
    /// The item whose text is open in the editor.
    @Published var editingID: Recording.ID?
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
    /// The new-note sheet is open.
    @Published var composingNote = false
    @Published var showTrash = false
    @Published var path: [Recording.ID] = []
    /// Which tab is showing, and the text in the Search tab (people chips fill it in).
    @Published var tab: AppTab = .notes
    @Published var searchText = ""
    @Published var errorMessage: String?
    /// A short confirmation shown at the bottom of the detail screen, e.g. "Added 3 reminders".
    @Published var notice: String?

    // Progress of the item being processed
    @Published var progress: Double?
    @Published var progressText = ""
    /// When the current job started, for the processing screen's elapsed time.
    @Published var workStartedAt: Date?

    // Recording
    @Published var isRecording = false
    /// A quick voice note (from the mic button, Siri, Shortcuts or the Action button), not a long recording.
    @Published var isQuickNote = false
    @Published var recordingStartedAt: Date?
    /// Input level and live transcript. Its own object, so the many updates a second while
    /// recording only redraw the meter and the caption, not every view that reads this model.
    let liveState = LiveCaptureState()
    /// Notes typed while recording. The summary uses them as its outline.
    @Published var recordingNotes = ""
    @Published var askingID: Recording.ID?

    @Published var showImporter = false
    @Published var showAddLink = false
    @Published var showSettings = false

    let settings = AppSettings()
    let player = AudioPlayer()

    private let transcriber = Transcriber()
    private var capture: CaptureEngine?
    private var live: LiveTranscriber?
    /// Set synchronously, before the permission prompt, so a second tap cannot start another recorder.
    private var recordingGate = RecordingStart()
    private var currentRecordingID: Recording.ID?
    private var worker: Task<Void, Never>?
    private var workingOn: Recording.ID?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pendingMeeting: CalendarMatch.Event?
    private var meetingGeneration = UUID()
    /// The live speech model is still unloading. Transcription waits so it doesn't load a second copy.
    private var releasingSpeechModel = false

    static let audioTypes: [UTType] = [.audio, .movie]
    /// Everything the importer accepts: audio, video and documents.
    static let importTypes: [UTType] = audioTypes + DocumentReader.contentTypes

    // MARK: Storage

    static var supportDir: URL { SupportFolder.directory }
    private var libraryDir: URL { Self.supportDir.appending(path: "Library") }
    private var audioDir: URL { Self.supportDir.appending(path: "Audio") }

    func audioURL(for r: Recording) -> URL { audioDir.appending(path: r.audioFileName) }
    func recording(_ id: Recording.ID) -> Recording? { recordings.first { $0.id == id } }

    private init() {
        load()
        recoverInterruptedRecordings()
        // Anything interrupted when the app was closed goes back in the queue.
        for i in recordings.indices where recordings[i].status == .processing {
            recordings[i].status = .queued
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            // A phone call or Siri took the mic: keep what was recorded so far.
            if type == .began { Task { @MainActor in self?.stopRecording() } }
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
        if workingOn == id { requeueWhenStopped = id; cancelProcessing() }
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        var r = recordings[i]
        path.removeAll { $0 == id }
        if player.loadedURL == audioURL(for: r) { player.load(nil) }
        recordings.remove(at: i)
        if editingID == id { editingID = nil }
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
        removeFiles(of: r)
    }

    func emptyTrash() {
        for r in trash { removeFiles(of: r) }
        trash.removeAll()
    }

    private func removeFiles(of r: Recording) {
        try? FileManager.default.removeItem(at: libraryDir.appending(path: "\(r.id.uuidString).json"))
        // A typed note has no file of its own: never remove the Audio folder itself.
        if !r.audioFileName.isEmpty { try? FileManager.default.removeItem(at: audioURL(for: r)) }
    }

    // MARK: Writing and editing

    /// Adds a note typed in the app and opens it.
    func addWrittenNote(title: String, body: String) {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !t.isEmpty else { return }
        var r = Recording.writtenNote()
        r.summary = text
        r.titleIsAutomatic = t.isEmpty
        r.title = t.isEmpty ? Recording.title(forNote: text, createdAt: r.createdAt) : t
        save(r)
        recordings.insert(r, at: 0)
        tab = .notes
        path = [r.id]
    }

    /// Saves the editor. The AI's first version is kept so it can be restored.
    func saveEdit(_ id: Recording.ID, title: String, body: String) {
        editingID = nil
        guard let r = recordings.first(where: { $0.id == id }) else { return }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.isWritten, text.isEmpty, newTitle.isEmpty {
            // An empty typed note: drop it rather than keep a blank page.
            recordings.removeAll { $0.id == id }
            removeFiles(of: r)
            return
        }
        update(id) { $0.applyEdit(title: title, body: body) }
    }

    /// Closes the editor without saving. A new typed note that was never saved goes away.
    func cancelEdit() {
        guard let id = editingID else { return }
        editingID = nil
        if let r = recordings.first(where: { $0.id == id }), r.isWritten, !isSaved(id) {
            recordings.removeAll { $0.id == id }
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
            if let embedding = recording(id)?.speakerEmbeddings?[speaker] {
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
        guard let r = recording(id) else { return }
        let lines = actionItems(of: r)
        let picked = indices.filter { $0 < lines.count }
        guard !picked.isEmpty else { return }
        let items = picked.map { ActionItem(lines[$0], speakerNames: r.speakerNames, spokenOn: r.createdAt) }
        Task {
            do {
                let n = try await ActionItemSender.shared.addReminders(items, from: r.title)
                update(id) { $0.sentToReminders = ($0.sentToReminders ?? []).union(picked) }
                showNotice(n == 1 ? "Added to Reminders" : "Added \(n) reminders")
            } catch {
                errorMessage = error.localizedDescription
                    .replacingOccurrences(of: "System Settings › Privacy & Security", with: "Settings › Privacy & Security")
            }
        }
    }

    /// An unsaved event for the system event editor, where the user picks the time and saves.
    func draftEvent(_ index: Int, in id: Recording.ID) -> EKEvent? {
        guard let r = recording(id) else { return nil }
        let lines = actionItems(of: r)
        guard index < lines.count else { return nil }
        return ActionItemSender.shared.draftEvent(ActionItem(lines[index], speakerNames: r.speakerNames, spokenOn: r.createdAt), from: r.title)
    }

    func markAddedToCalendar(_ index: Int, in id: Recording.ID) {
        update(id) { $0.sentToCalendar = ($0.sentToCalendar ?? []).union([index]) }
        showNotice("Added to Calendar")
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
        guard !q.isEmpty, askingID == nil, let r = recording(id), let transcript = r.transcript else {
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
        guard let r = recording(id) else { return }
        VoiceMemoryStore.remember(names, embeddings: r.speakerEmbeddings)
    }

    /// A Markdown file of the summary and transcript, for the share sheet. The note's screen asks
    /// for it on every redraw (ten times a second while audio plays), so it is only written again
    /// when the note changed.
    func exportFile(for r: Recording) -> URL {
        if let last = lastExport, last.item == r { return last.url }
        let safe = r.title.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
        let url = FileManager.default.temporaryDirectory.appending(path: "\(safe).md")
        try? r.markdown.write(to: url, atomically: true, encoding: .utf8)
        lastExport = (r, url)
        return url
    }
    private var lastExport: (item: Recording, url: URL)?

    // MARK: Import

    /// Copies files into the library and queues them. Audio and video get transcribed;
    /// PDFs, Word files, slide decks and text files get read. Anything else is skipped.
    func importFiles(_ urls: [URL]) {
        let result = LibraryImport.importFiles(urls, into: audioDir, audioTypes: Self.audioTypes)
        if let message = result.message { errorMessage = message }
        guard !result.items.isEmpty else { return }
        for r in result.items { save(r) }
        recordings.insert(contentsOf: result.items, at: 0)
        if result.items.count == 1, let id = result.items.first?.id { path = [id] }
        processQueue()
    }

    /// Adds the YouTube video linked in `text` and queues it. False when there is no video link.
    /// A video already in the library is opened instead of added twice.
    @discardableResult
    func addVideoLink(_ text: String) -> Bool {
        guard let videoID = YouTubeLink.firstVideoID(in: text) else { return false }
        tab = .notes
        if let existing = recordings.first(where: { $0.video?.videoID == videoID }) {
            path = [existing.id]
            showNotice("This video is already in your library")
            return true
        }
        let item = Recording.youTube(videoID: videoID)
        save(item)
        recordings.insert(item, at: 0)
        path = [item.id]
        processQueue()
        return true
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

    func cancelProcessing() { worker?.cancel() }

    private func processQueue() {
        // A running job keeps its background time: adding to the queue must not end it.
        guard !releasingSpeechModel, workingOn == nil else { return }
        guard let next = recordings.filter({ $0.status == .queued }).min(by: { $0.createdAt < $1.createdAt })
        else { endBackgroundTask(); return }
        let id = next.id
        workingOn = id
        update(id) { $0.status = .processing; $0.errorMessage = nil }
        progress = 0
        progressText = "Starting…"
        workStartedAt = Date()
        beginBackgroundTask()
        worker = Task { [weak self] in
            await self?.run(id)
            guard let self else { return }
            if self.requeueWhenStopped == id { self.requeueWhenStopped = nil }
            self.workingOn = nil
            self.progress = nil
            self.processQueue()
        }
    }

    /// Asks iOS for extra time so a job started just before leaving the app can finish.
    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Transcribe") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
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

    /// Transcription and summary. The work itself is shared with the Mac app.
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
                current: { [weak self] in self?.recording(id) },
                stopped: { [weak self] message in self?.markStopped(id, message) }
            )
        )
    }

    // MARK: Recording

    /// Hold-to-talk: the release came before the recorder finished starting (permission prompt etc.).
    private var pendingStopAfterStart = false

    func toggleRecording(quick: Bool = false) {
        if isRecording { stopRecording() }
        else if !recordingGate.isStarting { startRecording(quick: quick) }
    }

    /// Hold-to-talk on the quick note button.
    func holdBegan() {
        guard !isRecording, !recordingGate.isStarting else { return }
        pendingStopAfterStart = false
        startRecording(quick: true)
    }

    func holdEnded() {
        if isRecording { stopRecording() } else if recordingGate.isStarting { pendingStopAfterStart = true }
    }

    func startRecording(quick: Bool) {
        guard recordingGate.claim() else { return }
        // Left over from a hold that never started recording, it would stop this one at once.
        pendingStopAfterStart = false
        player.pause()
        pendingMeeting = nil
        let generation = UUID()
        meetingGeneration = generation
        if !quick {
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
                    self.errorMessage = "Microphone access is off. Turn it on in Settings › Privacy & Security › Microphone."
                    return
                }
                let id = UUID()
                let name = "\(id.uuidString).\(LibraryFiles.recordingExtension)"
                let url = self.audioDir.appending(path: name)
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetoothHFP])
                    try session.setActive(true)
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
                    try engine.start(url: url, mixCallAudio: false)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.recordingGate.began()
                    self.capture = engine
                    self.currentRecordingID = id
                    self.isQuickNote = quick
                    self.isRecording = true
                    self.recordingStartedAt = Date()
                    self.recordingNotes = ""
                    self.liveState.reset()
                    if !quick, LiveTranscriber.isInstalled(self.settings.asrModel) { self.beginLiveTranscript() }
                    if self.pendingStopAfterStart { self.pendingStopAfterStart = false; self.stopRecording() }
                } catch {
                    self.recordingGate.failed()
                    self.errorMessage = error.localizedDescription
                    // Let music or another app have the audio back.
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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

    /// Stops and discards the current recording.
    func discardRecording() {
        guard let engine = capture else { return }
        let url = engine.url
        let finishing = live
        do { try engine.stop() } catch { errorMessage = error.localizedDescription }
        resetRecorder()
        if let url { try? FileManager.default.removeItem(at: url) }
        releaseSpeechModel(finishing)
    }

    func stopRecording() {
        guard let engine = capture, let id = currentRecordingID else { return }
        let started = recordingStartedAt ?? Date()
        let quick = isQuickNote
        let url = engine.url
        let finishing = live
        do { try engine.stop() } catch { errorMessage = error.localizedDescription }
        resetRecorder()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        guard let url else {
            releaseSpeechModel(finishing)
            return
        }
        var rec = Recording(id: id, title: Recording.defaultRecordingTitle(started), createdAt: started,
                            audioFileName: url.lastPathComponent)
        rec.duration = LibraryFiles.duration(of: url)
        if quick { rec.summaryStyle = .note }
        if (rec.duration ?? 0) < 0.6 {
            try? FileManager.default.removeItem(at: url)
            pendingMeeting = nil
            releaseSpeechModel(finishing)
            return
        }
        let notes = recordingNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        recordingNotes = ""
        liveState.reset()
        if !notes.isEmpty { rec.scratchpad = notes }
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
        if !quick {
            tab = .notes
            path = [id]
        }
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
        beginBackgroundTask()
        Task { @MainActor in
            await live.stop()
            self.releasingSpeechModel = false
            self.processQueue()
        }
    }

    private func resetRecorder() {
        live = nil
        capture = nil
        currentRecordingID = nil
        recordingGate.ended()
        isRecording = false
        isQuickNote = false
        recordingStartedAt = nil
        liveState.reset()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Debug hooks for simulator testing

    func applyLaunchArguments() {
        #if DEBUG
        let args = UserDefaults.standard
        if let p = args.string(forKey: "importPath") {
            let url = URL(filePath: p)
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
               !recordings.contains(where: { $0.title == url.deletingPathExtension().lastPathComponent }) {
                importFiles([url])
            }
        }
        if args.bool(forKey: "openFirst"), let first = recordings.first { path = [first.id] }
        if let s = args.string(forKey: "openID"), let id = UUID(uuidString: s), let r = recording(id) {
            path = [id]
            // -sendToReminders YES: sends the opened recording's action items (grant access with simctl privacy first).
            if args.bool(forKey: "sendToReminders") { sendToReminders(Array(actionItems(of: r).indices), in: id) }
        }
        if args.bool(forKey: "openSettings") { showSettings = true }
        // -tab todos / -tab search, and -search <text> for the Search tab.
        switch args.string(forKey: "tab") {
        case "todos": tab = .todos
        case "search": tab = .search
        default: break
        }
        if let q = args.string(forKey: "search") { searchText = q; tab = .search }
        // -composeNote YES / -showTrash YES / -editOpened YES (with -openID)
        if args.bool(forKey: "composeNote") { composingNote = true }
        if args.bool(forKey: "showTrash") { showTrash = true }
        if args.bool(forKey: "editOpened"), let id = path.last { editingID = id }
        #endif
    }
}
