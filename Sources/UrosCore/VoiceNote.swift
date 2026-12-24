import Foundation

/// A short spoken note turned into a clean written one.
public struct VoiceNote: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case note, idea, todo, journal, meeting
        public var label: String {
            switch self {
            case .note: return "Note"
            case .idea: return "Idea"
            case .todo: return "To-do"
            case .journal: return "Journal"
            case .meeting: return "Meeting"
            }
        }
        public var symbol: String {
            switch self {
            case .note: return "note.text"
            case .idea: return "lightbulb"
            case .todo: return "checklist"
            case .journal: return "book"
            case .meeting: return "person.2"
            }
        }
    }

    public var title: String
    public var kind: Kind
    public var tags: [String]
    /// Markdown body. To-dos are "- [ ] …" lines.
    public var body: String
}

extension Summarizer {
    /// Recordings shorter than this are treated as voice notes (cleaned up, not summarized).
    public static let voiceNoteMaxDuration: TimeInterval = 180

    static let noteSystem = """
    You turn spoken voice memos into clean written notes. The input is a raw speech-to-text \
    transcript: remove filler words, false starts and repetition, fix punctuation and obvious \
    recognition errors, but keep the speaker's meaning, wording and first-person voice. \
    Never add facts that were not said. Write in the same language as the transcript.
    """

    static func notePrompt(
        _ transcript: String, context: RecordingContext = RecordingContext(), guideLimit: Int = .max
    ) -> String {
        let guideBlock = Self.guideBlock(context, limit: guideLimit)
        return """
        Rewrite this voice memo as a note. Reply in exactly this format and nothing else:

        Title: <3 to 7 word title>
        Type: <one of: note, idea, todo, journal, meeting>
        Tags: <1 to 3 short lowercase tags, comma separated>
        ---
        <the cleaned-up note in Markdown. Use short paragraphs. Put every task the speaker \
        actually mentions as a checkbox line starting with "- [ ] ". If no task is mentioned, write no \
        checkbox lines. Use bullet points for lists.>

        \(guideBlock)Transcript:
        \(transcript)
        """
    }

    /// Cleans up a short dictation into a titled, typed, tagged note.
    /// A memo too long for one request is cleaned up in parts: the first part also gives the
    /// title, type and tags, and the rest continue the same note.
    public func voiceNote(from transcript: Transcript, context: RecordingContext = RecordingContext()) async throws -> VoiceNote {
        try await fitting { limit in try await voiceNote(from: transcript, context: context, limit: limit) }
    }

    private func voiceNote(from transcript: Transcript, context: RecordingContext, limit: Int) async throws -> VoiceNote {
        // The user's notes share the first request with the transcript, so they come off its room.
        let guideLimit = Self.finalGuideLimit(limit)
        let room = max(limit / 2, limit - Self.cost(Self.guideBlock(context, limit: guideLimit)))
        if Self.cost(transcript.text) <= room {
            let raw = try await engine.complete(
                system: Self.noteSystem, prompt: Self.notePrompt(transcript.text, context: context, guideLimit: guideLimit))
            return Self.parseNote(raw, fallbackText: transcript.text)
        }
        let sentences = transcript.segments.isEmpty ? [transcript.text] : transcript.segments.map(\.text)
        let parts = Self.chunk(lines: sentences, limit: room)
        var note = VoiceNote(title: "", kind: .note, tags: [], body: "")
        for (i, part) in parts.enumerated() {
            try Task.checkCancellation()
            if i == 0 {
                let raw = try await engine.complete(
                    system: Self.noteSystem, prompt: Self.notePrompt(part, context: context, guideLimit: guideLimit))
                note = Self.parseNote(raw, fallbackText: part)
            } else {
                let raw = try await engine.complete(
                    system: Self.noteSystem, prompt: Self.noteContinuationPrompt(part, index: i + 1, total: parts.count))
                let body = Self.cleanNoteBody(raw, transcript: part)
                note.body += "\n\n" + (body.isEmpty ? part : body)
            }
        }
        return note
    }

    static func noteContinuationPrompt(_ transcript: String, index: Int, total: Int) -> String {
        """
        This is part \(index) of \(total) of one long voice memo. The earlier parts are already written up. \
        Rewrite this part as the next section of the same note. Reply with only the cleaned-up text in \
        Markdown: no title and no introduction. Use short paragraphs and bullet points for lists. Put every \
        task the speaker actually mentions as a checkbox line starting with "- [ ] ". If no task is \
        mentioned, write no checkbox lines.

        Transcript:
        \(transcript)
        """
    }

    /// A model's note text with checkboxes and bullets normalized and made-up tasks dropped.
    static func cleanNoteBody(_ raw: String, transcript: String) -> String {
        let body = tidy(raw)
            .replacingOccurrences(of: "- • ", with: "- ")
            .replacingOccurrences(of: "\n• ", with: "\n- ")
        return dropInventedTasks(body, transcript: transcript)
    }

    static func parseNote(_ raw: String, fallbackText: String) -> VoiceNote {
        var title = "", kind = VoiceNote.Kind.note, tags: [String] = []
        var bodyLines: [String] = []
        var inBody = false
        for line in raw.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if inBody { bodyLines.append(line); continue }
            let lower = t.lowercased().replacingOccurrences(of: "*", with: "")
            if lower.hasPrefix("title:") {
                title = String(t.drop(while: { $0 != ":" }).dropFirst())
            } else if lower.hasPrefix("type:") {
                let v = String(lower.drop(while: { $0 != ":" }).dropFirst()).trimmingCharacters(in: .whitespaces)
                kind = VoiceNote.Kind.allCases.first { v.hasPrefix($0.rawValue) } ?? (v.hasPrefix("to-do") ? .todo : .note)
            } else if lower.hasPrefix("tags:") {
                tags = String(lower.drop(while: { $0 != ":" }).dropFirst())
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " #")) }
                    .filter { !$0.isEmpty }
                    .prefix(3).map { $0 }
            } else if t.hasPrefix("---") {
                inBody = true
            } else {
                // Model skipped the "---" separator: keep non-header lines as the body.
                bodyLines.append(line)
            }
        }
        var body = cleanNoteBody(bodyLines.joined(separator: "\n"), transcript: fallbackText)
        if body.isEmpty { body = fallbackText }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " \"'*#."))
        return VoiceNote(title: String(title.prefix(80)), kind: kind, tags: tags, body: body)
    }
}

extension Summarizer {
    /// Small models sometimes copy an example task from the prompt. Drop any "- [ ]" task that
    /// shares no meaningful word (4+ letters) with what was actually said.
    static func dropInventedTasks(_ body: String, transcript: String) -> String {
        func words(_ s: String) -> Set<String> {
            Set(s.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { $0.count >= 4 })
        }
        let said = words(transcript)
        guard !said.isEmpty else { return body }
        return body.components(separatedBy: "\n").filter { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("- [ ] ") else { return true }
            let w = words(String(t.dropFirst(6)))
            return w.isEmpty || !w.isDisjoint(with: said)
        }.joined(separator: "\n")
    }
}
