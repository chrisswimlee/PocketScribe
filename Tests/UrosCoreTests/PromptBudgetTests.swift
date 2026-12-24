import XCTest
@testable import UrosCore

/// A model with a hard context limit: any prompt longer than `window` fails as too long.
private final class WindowedEngine: SummaryEngine, @unchecked Sendable {
    let displayName = "windowed"
    let maxChunkCharacters: Int
    let window: Int
    private let lock = NSLock()
    private var _prompts: [String] = []
    var prompts: [String] { lock.withLock { _prompts } }

    init(limit: Int, window: Int) {
        maxChunkCharacters = limit
        self.window = window
    }

    func complete(system: String, prompt: String) async throws -> String {
        lock.withLock { _prompts.append(prompt) }
        if Summarizer.cost(prompt) > window { throw UrosError.contextTooLong }
        return "## TL;DR\nFine."
    }
}

final class PromptBudgetTests: XCTestCase {
    private func transcript(sentences: Int) -> Transcript {
        let segs = (0..<sentences).map { i in
            TranscriptSegment(start: Double(i) * 5, end: Double(i) * 5 + 4, text: "We talked about item number \(i) at length today.")
        }
        return Transcript(text: segs.map(\.text).joined(separator: " "), segments: segs,
                          audioDuration: Double(sentences) * 5, processingTime: 0)
    }

    func testLongTypedNotesAreClippedInTheFinalPrompt() {
        let notes = String(repeating: "A point I typed. ", count: 2_000)  // ~34k characters
        let context = RecordingContext(notes: notes)
        let prompts = Summarizer.recordingPrompts(context: context, limit: 6_000)
        let prompt = prompts.final("[00:00] hello", false)
        XCTAssertLessThanOrEqual(prompts.finalExtra, 6_000 / 3 + 2)
        XCTAssertLessThan(Summarizer.cost(prompt), 6_000)
        XCTAssertTrue(prompt.contains("A point I typed."))
    }

    func testNotesTakeRoomFromTheTranscriptSoTheRequestFits() async throws {
        // Without notes this transcript fits in one request; with long notes it must be split.
        let t = transcript(sentences: 80)
        let limit = Summarizer.cost(t.timestampedText) + 200
        let engine = WindowedEngine(limit: limit, window: .max)
        let notes = String(repeating: "Remember the budget. ", count: 200)
        _ = try await Summarizer(engine: engine).summarize(t, context: RecordingContext(notes: notes))
        XCTAssertGreaterThan(engine.prompts.count, 1, "long notes should push the transcript into parts")
    }

    func testRetriesInSmallerPartsWhenTheModelSaysTooLong() async throws {
        // The engine claims 6,000 fits, but the model only takes 3,500 (prompt included).
        let t = transcript(sentences: 120)
        let engine = WindowedEngine(limit: 6_000, window: 3_500)
        let summary = try await Summarizer(engine: engine).summarize(t)
        XCTAssertTrue(summary.contains("Fine."))
        XCTAssertTrue(engine.prompts.contains { Summarizer.cost($0) > 3_500 }, "first try was too long")
    }

    func testGivesUpWhenEvenTheSmallestPartIsTooLong() async {
        let engine = WindowedEngine(limit: 6_000, window: 100)
        do {
            _ = try await Summarizer(engine: engine).summarize(transcript(sentences: 40))
            XCTFail("expected contextTooLong")
        } catch UrosError.contextTooLong {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRecentSpeechKeepsTheChangingWordsWhole() {
        let settled = String(repeating: "settled words here ", count: 30)
        let (s, c) = LiveCaptureState.recentSpeech(settled: settled, changing: "still changing", limit: 60)
        XCTAssertEqual(c, "still changing")
        XCTAssertTrue(s.hasPrefix("…"))
        XCTAssertLessThanOrEqual(s.count + c.count, 62)
        XCTAssertFalse(s.dropFirst().hasPrefix(" "))
    }
}
