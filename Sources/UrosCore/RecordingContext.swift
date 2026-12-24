import Foundation

/// What the user already knows about a recording before the model writes it up:
/// notes they typed while it was going, and the names of people invited.
public struct RecordingContext: Sendable, Equatable {
    public var notes: String
    public var attendees: [String]
    /// What the recording is, when known: a video's title, channel and chapters.
    public var source: String
    /// A talk to learn from (a video), not a meeting: the summary has no Action items or Decisions.
    public var isTalk: Bool

    public init(notes: String = "", attendees: [String] = [], source: String = "", isTalk: Bool = false) {
        self.notes = notes
        self.attendees = attendees
        self.source = source
        self.isTalk = isTalk
    }

    /// The source line for a YouTube video: its title, channel and chapters.
    public static func describing(_ video: VideoSource, title: String) -> String {
        var s = "This transcript is from the YouTube video \"\(title)\""
        if let channel = video.channel, !channel.isEmpty { s += " by \(channel)" }
        s += "."
        if video.origin != .audio { s += " It comes from the video's captions, so it has no speaker labels." }
        if let chapters = video.chapters, !chapters.isEmpty {
            s += " The video's chapters are:\n"
                + chapters.map { "[\(formatTimestamp($0.start))] \($0.title)" }.joined(separator: "\n")
        }
        return s
    }

    /// Instructions placed ahead of the transcript. Empty when there is nothing to add.
    public var promptSection: String {
        var parts: [String] = []
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if !source.isEmpty { parts.append(source) }
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            parts.append(
                """
                The user wrote these notes during the recording. Treat them as the outline: \
                keep each point the transcript supports, in this order, and prefer the user's wording \
                where it matches. If a note conflicts with the transcript, follow the transcript.
                \(notes)
                """)
        }
        var seen = Set<String>()
        let names = attendees.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { name in
            let key = name.lowercased()
            guard name.count >= 2, seen.insert(key).inserted else { return false }
            return true
        }
        if !names.isEmpty {
            parts.append(
                "People invited to this meeting: \(names.joined(separator: ", ")). When the transcript clearly refers to one of them, use that name.")
        }
        return parts.joined(separator: "\n\n")
    }
}

/// One question the user asked about a saved recording, and the answer.
public struct AskedTurn: Codable, Sendable, Equatable {
    public var question: String
    public var answer: String

    public init(question: String, answer: String) {
        self.question = question
        self.answer = answer
    }
}
