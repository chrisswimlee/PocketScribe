import AVFoundation
import Foundation
import UniformTypeIdentifiers

// Shared by the Mac and iPhone apps: starting a recording, copying imports, writing a new
// summary without forgetting which tasks were already sent, and the transcribe → summarize queue.
// The apps keep their own screens, playback and platform recording session.

/// Stops a second tap, Shortcut or Action-button press from starting another recorder
/// while the microphone permission prompt or the first recorder is still coming up.
public struct RecordingStart: Equatable, Sendable {
    public private(set) var isRecording = false
    public private(set) var isStarting = false

    public init() {}

    /// False when a recording is already starting or in progress.
    public mutating func claim() -> Bool {
        guard !isRecording, !isStarting else { return false }
        isStarting = true
        return true
    }

    public mutating func began() {
        isStarting = false
        isRecording = true
    }

    /// Permission was denied, or the recorder failed before anything was captured.
    public mutating func failed() {
        isStarting = false
        isRecording = false
    }

    public mutating func ended() {
        isStarting = false
        isRecording = false
    }
}

extension LibraryItem {
    /// Stores a summary or note the model just wrote. Ticks and "sent to Reminders / Calendar"
    /// marks follow tasks whose text is still there; marks for tasks that disappeared are dropped.
    /// The previous edited copy is cleared, because this text replaces it.
    public mutating func applyGeneratedSummary(
        _ summary: String,
        noteKind: VoiceNote.Kind?,
        tags: [String]?,
        engineName: String,
        automaticTitle: String? = nil
    ) {
        let before = actionLines
        self.summary = summary
        self.noteKind = noteKind
        self.tags = tags
        self.engineName = engineName
        self.status = .ready
        self.errorMessage = nil
        self.originalSummary = nil
        self.editedAt = nil
        if let automaticTitle, titleIsAutomatic, !automaticTitle.isEmpty { title = automaticTitle }
        remapActionMarks(from: before)
    }
}

/// Copies audio, video and documents into the library and reports every problem, not only the last one.
public enum LibraryImport {
    public struct Result: Sendable, Equatable {
        public var items: [LibraryItem]
        public var message: String?
    }

    public static func importFiles(_ urls: [URL], into audioDirectory: URL, audioTypes: [UTType]) -> Result {
        try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        var added: [LibraryItem] = []
        var skipped: [String] = []
        var problems: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let why = DocumentReader.unsupportedReason(fileName: url.lastPathComponent) {
                problems.append(why)
                continue
            }
            let isDocument = DocumentReader.canRead(fileName: url.lastPathComponent)
            guard isDocument || UTType(filenameExtension: url.pathExtension).map({ type in
                audioTypes.contains(where: { type.conforms(to: $0) }) }) == true else {
                skipped.append(url.lastPathComponent)
                continue
            }
            let id = UUID()
            let name = "\(id.uuidString).\(url.pathExtension.lowercased())"
            let destination = audioDirectory.appending(path: name)
            do {
                try FileManager.default.copyItem(at: url, to: destination)
            } catch {
                problems.append("Couldn't import \(url.lastPathComponent): \(error.localizedDescription)")
                continue
            }
            var item = LibraryItem(id: id, title: url.deletingPathExtension().lastPathComponent, audioFileName: name)
            item.originalFileName = url.lastPathComponent
            if isDocument {
                // A document's file name usually says what it is, so keep it as the title.
                item.titleIsAutomatic = false
            } else {
                item.duration = LibraryFiles.duration(of: destination)
            }
            added.append(item)
        }
        if !skipped.isEmpty {
            problems.append("Skipped files that aren't audio, video, PDF, Word, PowerPoint or text: \(skipped.joined(separator: ", "))")
        }
        return Result(items: added, message: problems.isEmpty ? nil : problems.joined(separator: "\n\n"))
    }
}

#if os(iOS)
/// Lets the iOS 17 export callback touch an otherwise non-Sendable session.
private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
}
#endif

/// One recording or document through transcription (when it needs it) and a summary.
/// Both apps call this so a queue fix only has to be made once.
@MainActor
public enum LibraryWorker {
    public struct Callbacks {
        public var progress: (Double?, String) -> Void
        public var update: ((inout LibraryItem) -> Void) -> Void
        public var current: () -> LibraryItem?
        /// The playable audio file changed (a video's audio was extracted).
        public var audioReady: (URL) -> Void
        public var stopped: (String) -> Void

        public init(
            progress: @escaping (Double?, String) -> Void,
            update: @escaping ((inout LibraryItem) -> Void) -> Void,
            current: @escaping () -> LibraryItem?,
            audioReady: @escaping (URL) -> Void = { _ in },
            stopped: @escaping (String) -> Void
        ) {
            self.progress = progress
            self.update = update
            self.current = current
            self.audioReady = audioReady
            self.stopped = stopped
        }
    }

    public static func run(
        id: UUID,
        transcriber: Transcriber,
        asrModel: ASRModelChoice,
        labelSpeakers: Bool,
        engineSettings: EngineSettings,
        suggestTitles: Bool,
        audioDirectory: URL,
        callbacks: Callbacks
    ) async {
        guard let item = callbacks.current() else { return }
        if item.isDocument {
            await runDocument(engineSettings: engineSettings, suggestTitles: suggestTitles, audioDirectory: audioDirectory, callbacks: callbacks)
        } else {
            if item.video != nil, item.transcript == nil, item.audioFileName.isEmpty {
                guard await prepareVideo(id: id, audioDirectory: audioDirectory, callbacks: callbacks) else { return }
            }
            await runAudio(
                id: id, transcriber: transcriber, asrModel: asrModel, labelSpeakers: labelSpeakers,
                engineSettings: engineSettings, suggestTitles: suggestTitles, audioDirectory: audioDirectory, callbacks: callbacks)
        }
    }

    private static func runAudio(
        id: UUID,
        transcriber: Transcriber,
        asrModel: ASRModelChoice,
        labelSpeakers: Bool,
        engineSettings: EngineSettings,
        suggestTitles: Bool,
        audioDirectory: URL,
        callbacks: Callbacks
    ) async {
        guard let item = callbacks.current() else { return }
        do {
            if item.transcript == nil {
                try await transcriber.prepare(model: asrModel) { fraction, text in
                    Task { @MainActor in callbacks.progress(fraction * 0.4, text) }
                }
                try Task.checkCancellation()
                callbacks.progress(0.42, "Preparing audio…")
                _ = try await readableAudio(for: id, audioDirectory: audioDirectory, callbacks: callbacks)
                try Task.checkCancellation()
                callbacks.progress(0.45, "Transcribing…")
                guard let audio = callbacks.current().map({ audioDirectory.appending(path: $0.audioFileName) }) else { return }
                let transcription = try await transcriber.transcribe(
                    fileAt: audio, model: asrModel, labelSpeakers: labelSpeakers
                ) { text in
                    Task { @MainActor in callbacks.progress(0.47, text) }
                }
                try Task.checkCancellation()
                let remembered = VoiceMemoryStore.names(matching: transcription.speakerEmbeddings)
                callbacks.update {
                    $0.transcript = transcription.transcript
                    $0.duration = $0.duration ?? transcription.transcript.audioDuration
                    $0.speakerEmbeddings = transcription.speakerEmbeddings.isEmpty ? nil : transcription.speakerEmbeddings
                    $0.speakerNames = remembered.isEmpty ? nil : remembered
                    $0.nameSuggestionsDismissed = nil
                }
            }
            guard let transcript = callbacks.current()?.transcript else { return }
            let current = callbacks.current()
            let context = RecordingContext(
                notes: current?.scratchpad ?? "", attendees: current?.attendees ?? [],
                source: current.flatMap { item in item.video.map { RecordingContext.describing($0, title: item.title) } } ?? "",
                isTalk: current?.video != nil)
            let summarizer = Summarizer(engine: engineSettings.makeEngine())
            // A short video is still a talk to summarize, not a memo to clean up in the speaker's voice.
            let style = current?.summaryStyle ?? (current?.video != nil ? .meeting : nil)
            let willNote = !transcript.text.isEmpty && (style ?? Summarizer.automaticStyle(for: transcript)) == .note
            callbacks.progress(willNote ? 0.6 : 0.5, willNote ? "Writing your note…" : "Summarizing…")
            let written = try await summarizer.write(transcript, style: style, context: context) { progress in
                Task { @MainActor in
                    switch progress {
                    case .summarizingChunk(let i, let n):
                        callbacks.progress(0.5 + 0.4 * Double(i - 1) / Double(max(n, 1)), "Reading part \(i) of \(n)…")
                    case .combining:
                        callbacks.progress(0.9, "Writing summary…")
                    }
                }
            }
            try Task.checkCancellation()
            switch written {
            case .note(let note):
                callbacks.update {
                    $0.applyGeneratedSummary(
                        note.body, noteKind: note.kind, tags: note.tags, engineName: summarizer.engine.displayName,
                        automaticTitle: suggestTitles ? note.title : nil)
                }
            case .meeting(let summary):
                callbacks.update {
                    $0.applyGeneratedSummary(summary, noteKind: nil, tags: nil, engineName: summarizer.engine.displayName)
                }
                if suggestTitles, !transcript.text.isEmpty, callbacks.current()?.titleIsAutomatic == true {
                    callbacks.progress(0.97, "Naming…")
                    if let title = try? await summarizer.suggestTitle(for: summary), !title.isEmpty,
                       callbacks.current()?.titleIsAutomatic == true {
                        callbacks.update { $0.title = title }
                    }
                }
            }
        } catch is CancellationError {
            callbacks.stopped("Cancelled.")
        } catch {
            callbacks.stopped(Task.isCancelled ? "Cancelled." : error.localizedDescription)
        }
    }

    /// Fetches a YouTube video's details and its captions as the transcript. A video without
    /// captions has its audio downloaded on the Mac (with yt-dlp), and is transcribed like a recording.
    /// False when it stopped; the item then says why.
    private static func prepareVideo(id: UUID, audioDirectory: URL, callbacks: Callbacks) async -> Bool {
        guard let source = callbacks.current()?.video else { return false }
        do {
            callbacks.progress(0.05, "Opening the video…")
            let video = try await YouTubeClient.video(source.videoID)
            try Task.checkCancellation()
            callbacks.update {
                if $0.titleIsAutomatic {
                    $0.title = video.title
                    // The video's own title says what it is, so a summary doesn't rename it.
                    $0.titleIsAutomatic = false
                }
                $0.video?.channel = video.channel
                let chapters = video.chapters
                $0.video?.chapters = chapters.isEmpty ? nil : chapters
                if let d = video.duration, d > 0 { $0.duration = d }
            }
            var captionError: YouTubeError?
            if let track = video.bestTrack() {
                callbacks.progress(0.15, "Reading the captions…")
                do {
                    let cues = try await YouTubeClient.captions(track)
                    try Task.checkCancellation()
                    let transcript = CaptionTranscript.transcript(cues, duration: video.duration)
                    if !transcript.text.isEmpty {
                        callbacks.update {
                            $0.transcript = transcript
                            $0.video?.origin = track.isAutomatic ? .autoCaptions : .captions
                            $0.video?.language = track.languageCode
                        }
                        return true
                    }
                } catch let error as YouTubeError where error == .noCaptions || error == .captionsBlocked {
                    // Empty or withheld captions: fall through to the audio.
                    captionError = error
                }
            }
            #if os(macOS)
            guard YouTubeAudio.isAvailable else { throw captionError ?? YouTubeError.noCaptions }
            callbacks.progress(0.2, "Downloading the audio…")
            try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
            let name = "\(id.uuidString).m4a"
            let out = audioDirectory.appending(path: name)
            try? FileManager.default.removeItem(at: out)
            try await YouTubeAudio.download(source.videoID, to: out)
            try Task.checkCancellation()
            callbacks.update {
                $0.audioFileName = name
                $0.duration = LibraryFiles.duration(of: out) ?? $0.duration
                $0.video?.origin = .audio
            }
            callbacks.audioReady(out)
            return true
            #else
            throw captionError == .captionsBlocked ? YouTubeError.captionsBlocked : YouTubeError.noCaptionsOnThisDevice
            #endif
        } catch is CancellationError {
            callbacks.stopped("Cancelled.")
        } catch {
            callbacks.stopped(Task.isCancelled ? "Cancelled." : error.localizedDescription)
        }
        return false
    }

    private static func runDocument(
        engineSettings: EngineSettings,
        suggestTitles: Bool,
        audioDirectory: URL,
        callbacks: Callbacks
    ) async {
        guard callbacks.current() != nil else { return }
        do {
            if callbacks.current()?.document == nil {
                let name = callbacks.current()?.originalFileName ?? "the file"
                callbacks.progress(0.05, "Reading \(name)…")
                guard let url = callbacks.current().map({ audioDirectory.appending(path: $0.audioFileName) }) else { return }
                let document = try await Task.detached(priority: .userInitiated) { try DocumentReader.read(url) }.value
                try Task.checkCancellation()
                if document.isEmpty { throw DocumentError.empty("No text was found in this file.") }
                callbacks.update { $0.document = document }
            }
            guard let document = callbacks.current()?.document else { return }
            let summarizer = Summarizer(engine: engineSettings.makeEngine())
            callbacks.progress(0.2, "Writing notes…")
            let summary = try await summarizer.summarize(document: document) { progress in
                Task { @MainActor in
                    switch progress {
                    case .summarizingChunk(let i, let n):
                        callbacks.progress(0.2 + 0.7 * Double(i - 1) / Double(max(n, 1)), "Reading part \(i) of \(n)…")
                    case .combining:
                        callbacks.progress(0.92, "Writing summary…")
                    }
                }
            }
            try Task.checkCancellation()
            callbacks.update {
                $0.applyGeneratedSummary(summary, noteKind: nil, tags: nil, engineName: summarizer.engine.displayName)
            }
            if suggestTitles, callbacks.current()?.titleIsAutomatic == true,
               let title = try? await summarizer.suggestTitle(for: summary), !title.isEmpty {
                callbacks.update { $0.title = title }
            }
        } catch is CancellationError {
            callbacks.stopped("Cancelled.")
        } catch {
            callbacks.stopped(Task.isCancelled ? "Cancelled." : error.localizedDescription)
        }
    }

    /// Video files (and some containers) can't be read by AVAudioFile. Extract their audio
    /// track to .m4a once, and use that for both transcription and playback.
    private static func readableAudio(for id: UUID, audioDirectory: URL, callbacks: Callbacks) async throws -> URL {
        guard let item = callbacks.current() else { throw CancellationError() }
        let url = audioDirectory.appending(path: item.audioFileName)
        if LibraryFiles.duration(of: url) != nil { return url }
        let outName = "\(id.uuidString)-audio.m4a"
        let out = audioDirectory.appending(path: outName)
        try? FileManager.default.removeItem(at: out)
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "Uros", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "This file has no audio track that can be read."
            ])
        }
        try await exportAudio(export, to: out)
        try? FileManager.default.removeItem(at: url)
        callbacks.update {
            $0.audioFileName = outName
            $0.duration = LibraryFiles.duration(of: out)
        }
        callbacks.audioReady(out)
        return out
    }

    private static func exportAudio(_ export: AVAssetExportSession, to out: URL) async throws {
        #if os(iOS)
        if #available(iOS 18, *) {
            try await export.export(to: out, as: .m4a)
        } else {
            let box = ExportSessionBox(export)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.session.outputURL = out
                box.session.outputFileType = .m4a
                box.session.exportAsynchronously {
                    if box.session.status == .completed {
                        continuation.resume()
                    } else if box.session.status == .cancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: box.session.error ?? NSError(
                            domain: "Uros", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "This file has no audio track that can be read."]))
                    }
                }
            }
        }
        #else
        try await export.export(to: out, as: .m4a)
        #endif
    }
}
