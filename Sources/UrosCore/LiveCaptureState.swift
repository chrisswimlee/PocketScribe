import Combine
import Foundation

/// What changes many times a second while recording: the input level and the live transcript.
///
/// Kept apart from the app model on purpose. Every view that reads the app model redraws when
/// any of its published values change, so a level meter fed from there redraws the sidebar,
/// the note list and the open transcript about a dozen times a second. Only the meter and the
/// live caption watch this object.
@MainActor
public final class LiveCaptureState: ObservableObject {
    @Published public private(set) var level: Float = 0
    /// The most recent levels, oldest first, for a scrolling bar meter.
    @Published public private(set) var levelHistory: [Float]
    /// Words the speech model has settled on. They don't change any more.
    @Published public private(set) var settled = ""
    /// The last few words, which the model may still revise as it hears more.
    @Published public private(set) var changing = ""
    /// Shown before any words arrive, e.g. "Preparing live transcript…".
    @Published public var status = ""

    /// How much settled text to keep. The caption only shows the end of it.
    static let keptCharacters = 800

    public init(historyCount: Int = 48) {
        levelHistory = Array(repeating: 0, count: historyCount)
    }

    public var hasText: Bool { !settled.isEmpty || !changing.isEmpty }
    public var isVisible: Bool { hasText || !status.isEmpty }

    public func setLevel(_ value: Float) {
        level = value
        if !levelHistory.isEmpty { levelHistory.removeFirst() }
        levelHistory.append(value)
    }

    public func setText(settled: String, changing: String) {
        let s = settled.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = s.count > Self.keptCharacters ? String(s.suffix(Self.keptCharacters)) : s
        if trimmed != self.settled { self.settled = trimmed }
        let c = changing.trimmingCharacters(in: .whitespacesAndNewlines)
        if c != self.changing { self.changing = c }
        if !status.isEmpty { status = "" }
    }

    public func reset() {
        level = 0
        levelHistory = Array(repeating: 0, count: levelHistory.count)
        settled = ""
        changing = ""
        status = ""
    }

    /// The end of the live transcript, about `limit` characters, starting on a word:
    /// (settled part, changing part). The changing part is always kept whole.
    public func recentSpeech(limit: Int = 240) -> (settled: String, changing: String) {
        Self.recentSpeech(settled: settled, changing: changing, limit: limit)
    }

    nonisolated static func recentSpeech(settled: String, changing: String, limit: Int) -> (settled: String, changing: String) {
        let room = max(0, limit - changing.count)
        guard settled.count > room else { return (settled, changing) }
        let tail = settled.suffix(room)
        guard let space = tail.firstIndex(where: { $0 == " " || $0 == "\n" }) else {
            return (room == 0 ? "…" : "…" + tail, changing)
        }
        return ("…" + tail[tail.index(after: space)...].trimmingCharacters(in: .whitespacesAndNewlines), changing)
    }
}
