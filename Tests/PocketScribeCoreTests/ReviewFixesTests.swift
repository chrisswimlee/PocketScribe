import XCTest
@testable import PocketScribeCore

/// A stand-in model: answers with whatever the closure returns, and counts the requests.
private final class FakeEngine: SummaryEngine, @unchecked Sendable {
    let displayName = "fake"
    let maxChunkCharacters: Int
    private let answer: (String) -> String
    private let lock = NSLock()
    private var _prompts: [String] = []
    var prompts: [String] { lock.withLock { _prompts } }

    init(limit: Int, answer: @escaping (String) -> String) {
        maxChunkCharacters = limit
        self.answer = answer
    }

    func complete(system: String, prompt: String) async throws -> String {
        lock.withLock { _prompts.append(prompt) }
        return answer(prompt)
    }
}

final class ReviewFixesTests: XCTestCase {
    private func transcript(_ sentences: [String], speakers: [Int?]? = nil) -> Transcript {
        let segs = sentences.enumerated().map { i, s in
            TranscriptSegment(start: Double(i) * 5, end: Double(i) * 5 + 4, text: s, speaker: speakers?[i])
        }
        return Transcript(text: sentences.joined(separator: " "), segments: segs,
                          audioDuration: Double(sentences.count) * 5, processingTime: 0)
    }

    // MARK: Sizes

    func testKoreanTextCountsFourTimesLatin() {
        XCTAssertEqual(Summarizer.cost("hello"), 5)
        XCTAssertEqual(Summarizer.cost("안녕하세요"), 20)
        XCTAssertEqual(Summarizer.cost("привет"), 12)
    }

    func testChunksOfKoreanTextAreAQuarterTheLength() {
        let line = String(repeating: "가", count: 50)
        let chunks = Summarizer.chunk(lines: Array(repeating: line, count: 8), limit: 420)
        XCTAssertEqual(chunks.count, 4)
        XCTAssertTrue(chunks.allSatisfy { Summarizer.cost($0) <= 420 })
        // One line with no breaks is still cut to fit.
        let long = Summarizer.chunk(lines: [String(repeating: "가", count: 250)], limit: 400)
        XCTAssertEqual(long.map(\.count), [100, 100, 50])
    }

    // MARK: Too long to finish

    func testSummarySaysWhenTheEndWasLeftOut() async throws {
        // Notes that are as long as what they summarize never get short enough to fit.
        let engine = FakeEngine(limit: 300) { prompt in
            prompt.contains("## TL;DR") ? "## TL;DR\nShort." : String(repeating: "note words here ", count: 20)
        }
        let t = transcript((0..<30).map { "Sentence number \($0) about the quarterly budget review." })
        let summary = try await Summarizer(engine: engine).summarize(t)
        XCTAssertTrue(summary.hasPrefix(Summarizer.cutNotice))
        XCTAssertEqual(Summarizer.section("TL;DR", in: summary), "Short.")
        XCTAssertTrue(engine.prompts.allSatisfy { Summarizer.cost($0) < 300 + 1_500 })
    }

    func testSummaryThatFitsHasNoNotice() async throws {
        let engine = FakeEngine(limit: 300) { prompt in
            prompt.contains("## TL;DR") ? "## TL;DR\nShort." : "- brief"
        }
        let t = transcript((0..<30).map { "Sentence number \($0) about the quarterly budget review." })
        let summary = try await Summarizer(engine: engine).summarize(t)
        XCTAssertFalse(summary.contains(Summarizer.cutNotice))
    }

    // MARK: Tidy

    func testTidyKeepsTickedBoxesAndLinkBullets() {
        XCTAssertEqual(Summarizer.tidy("- [X] Send the report"), "- [X] Send the report")
        XCTAssertEqual(Summarizer.tidy("- [Q3 report](https://example.com/q3) is out"), "- [Q3 report](https://example.com/q3) is out")
        XCTAssertEqual(Summarizer.tidy("- [00:14] Budget approved"), "- [00:14] Budget approved")
        // The mangled checkbox it was written for is still fixed.
        XCTAssertEqual(Summarizer.tidy("- [- [Maria]: send the report]"), "- [ ] Maria: send the report")
    }

    // MARK: Long voice notes

    func testLongVoiceNoteIsWrittenInParts() async throws {
        let engine = FakeEngine(limit: 200) { prompt in
            prompt.contains("Title: <") ? "Title: Garden plans\nType: idea\nTags: garden\n---\nFirst part." : "Next part."
        }
        let t = transcript((0..<12).map { "Thought \($0) about planting tomatoes along the fence." })
        let note = try await Summarizer(engine: engine).voiceNote(from: t)
        XCTAssertEqual(note.title, "Garden plans")
        XCTAssertEqual(note.kind, .idea)
        XCTAssertGreaterThan(engine.prompts.count, 1)
        XCTAssertEqual(note.body, (["First part."] + Array(repeating: "Next part.", count: engine.prompts.count - 1))
            .joined(separator: "\n\n"))
        // Every sentence was sent, and no request was over the limit.
        for i in 0..<12 { XCTAssertTrue(engine.prompts.contains { $0.contains("Thought \(i) ") }) }
    }

    func testShortVoiceNoteIsStillOneRequest() async throws {
        let engine = FakeEngine(limit: 6_000) { _ in "Title: Milk\nType: todo\nTags: home\n---\n- [ ] Buy milk" }
        let note = try await Summarizer(engine: engine).voiceNote(from: transcript(["Buy milk tomorrow."]))
        XCTAssertEqual(engine.prompts.count, 1)
        XCTAssertEqual(note.body, "- [ ] Buy milk")
    }

    // MARK: Ticks follow their tasks

    private func meeting(_ actions: [String]) -> PocketScribeCore.LibraryItem {
        var item = PocketScribeCore.LibraryItem(title: "Sync", audioFileName: "a.caf", status: .ready)
        item.summary = "## TL;DR\nA sync.\n\n## Action items\n" + actions.map { "- [ ] " + $0 }.joined(separator: "\n")
            + "\n\n## Key points\n- One"
        return item
    }

    func testTicksFollowTasksWhenOneIsRemoved() {
        var item = meeting(["Send the build", "Review the articles", "Set up the inbox"])
        item.checkedActions = [1, 2]
        item.sentToReminders = [0, 2]
        let before = item.actionLines
        item.summary = meeting(["Review the articles", "Set up the inbox"]).summary
        item.remapActionMarks(from: before)
        XCTAssertEqual(item.checkedActions, [0, 1])
        XCTAssertEqual(item.sentToReminders, [1])
        XCTAssertNil(item.sentToCalendar)
    }

    func testTicksFollowTasksWhenReorderedOrReworded() {
        var item = meeting(["Send the build", "Review the articles", "Set up the inbox"])
        item.checkedActions = [0]
        var before = item.actionLines
        item.summary = meeting(["Set up the inbox", "Send the build", "Review the articles"]).summary
        item.remapActionMarks(from: before)
        XCTAssertEqual(item.checkedActions, [1])
        // Same number of tasks, one reworded: it keeps its tick.
        before = item.actionLines
        item.summary = meeting(["Set up the inbox", "Send the build to Tom", "Review the articles"]).summary
        item.remapActionMarks(from: before)
        XCTAssertEqual(item.checkedActions, [1])
    }

    // MARK: Speaker names in the editor

    func testEditedTextIsSavedWithSpeakerLabels() {
        let t = transcript(
            ["Hi everyone, I'm Maria and I'll run this sync about the launch.",
             "Thanks Maria. The articles are drafted and ready for review.",
             "Great. Tom, can you send the build by Wednesday?",
             "Yes, I'll send the build on Wednesday morning."],
            speakers: [1, 2, 1, 2])
        var item = meeting(["Speaker 1: review the articles", "Speaker 2: send the build (by Wednesday)"])
        item.transcript = t
        item.speakerNames = [2: "Thomas"]
        XCTAssertEqual(item.suggestedSpeakerNames[1], "Maria")
        let shown = item.displaySummary!
        XCTAssertTrue(shown.contains("- [ ] Maria: review the articles"))
        XCTAssertTrue(shown.contains("- [ ] Thomas: send the build"))

        // The user fixes one word; names go back to labels, so a rename still reaches them.
        let edited = shown.replacingOccurrences(of: "A sync.", with: "A launch sync with Thomas.")
        item.summary = item.storedSummary(forEdited: edited)
        XCTAssertTrue(item.summary!.contains("- [ ] Speaker 1: review the articles"))
        XCTAssertTrue(item.summary!.contains("- [ ] Speaker 2: send the build"))
        XCTAssertEqual(item.displaySummary, edited)
        item.speakerNames = [1: "Mariana", 2: "Tom"]
        XCTAssertTrue(item.displaySummary!.contains("- [ ] Mariana: review the articles"))
        XCTAssertTrue(item.displaySummary!.contains("A launch sync with Tom."))
    }

    func testTextThatCannotGoBackToLabelsIsKeptAsWritten() {
        // Two speakers given the same name: there's no telling which label a name stands for.
        let text = "## Action items\n- [ ] Sam: send the build"
        XCTAssertEqual(Speakers.unapply(text, names: [1: "Sam", 2: "Sam"], suggestions: [:]), text)
        // The user typed a label themselves next to a renamed speaker.
        let mixed = "Speaker 1 and Ana agreed."
        XCTAssertEqual(Speakers.unapply(mixed, names: [1: "Ana"], suggestions: [:]), mixed)
    }
}
