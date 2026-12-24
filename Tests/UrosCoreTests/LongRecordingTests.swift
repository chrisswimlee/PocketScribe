import XCTest
@testable import UrosCore

/// A stand-in model that answers with a closure and records every prompt. If `tooLong` says so,
/// the request fails the way a model does when its context window is full.
private final class ScriptedEngine: SummaryEngine, @unchecked Sendable {
    let displayName = "scripted"
    let maxChunkCharacters: Int
    private let answer: (String) -> String
    private let tooLong: (String) -> Bool
    private let lock = NSLock()
    private var _prompts: [String] = []
    var prompts: [String] { lock.withLock { _prompts } }

    init(limit: Int, tooLong: @escaping (String) -> Bool = { _ in false }, answer: @escaping (String) -> String) {
        maxChunkCharacters = limit
        self.tooLong = tooLong
        self.answer = answer
    }

    func complete(system: String, prompt: String) async throws -> String {
        lock.withLock { _prompts.append(prompt) }
        if tooLong(prompt) { throw UrosError.contextTooLong }
        return answer(prompt)
    }
}

final class LongRecordingTests: XCTestCase {
    private func transcript(_ sentences: [String]) -> Transcript {
        let segs = sentences.enumerated().map { i, s in
            TranscriptSegment(start: Double(i) * 60, end: Double(i) * 60 + 4, text: s)
        }
        return Transcript(text: sentences.joined(separator: " "), segments: segs,
                          audioDuration: Double(sentences.count) * 60, processingTime: 0)
    }

    /// An hour-long meeting: filler, with a task near the start and one near the end.
    private func longMeeting() -> Transcript {
        transcript((0..<60).map { i in
            switch i {
            case 3: return "Maria will send the signed contract to legal by Friday."
            case 56: return "Tom will book the venue for the offsite."
            default: return "We went over item number \(i) of the quarterly planning list."
            }
        })
    }

    /// Notes for a part of the transcript, with a task when the part mentions one.
    private func partAnswer(_ prompt: String) -> String {
        var out = "### Notes\n- [00:00] Went over the planning list.\n\n### Decisions\n- None\n\n### Action items\n"
        if prompt.contains("signed contract") { out += "- [ ] Maria: send the signed contract to legal (by Friday) [03:00]\n" }
        if prompt.contains("book the venue") { out += "- [ ] Tom: book the venue for the offsite [56:00]\n" }
        return out
    }

    func testTasksFromEveryPartReachTheSummaryEvenIfTheFinalModelSkipsThem() async throws {
        let engine = ScriptedEngine(limit: 1_500) { prompt in
            if prompt.contains("## TL;DR") {
                // The final request forgets the tasks, as small models do with long input.
                return "## TL;DR\nA planning meeting.\n\n## Key points\n- The planning list"
            }
            return prompt.contains("of a longer transcript") ? self.partAnswer(prompt) : "- [00:00] Planning list."
        }
        let summary = try await Summarizer(engine: engine).summarize(longMeeting())
        let actions = try XCTUnwrap(Summarizer.section("Action items", in: summary))
        XCTAssertTrue(actions.contains("send the signed contract to legal"), summary)
        XCTAssertTrue(actions.contains("book the venue for the offsite"), summary)
        XCTAssertEqual(Summarizer.section("TL;DR", in: summary), "A planning meeting.")
        // Action items come right after the TL;DR, and "None" isn't a decision.
        let headings = summary.components(separatedBy: "\n").filter { $0.hasPrefix("## ") }
        XCTAssertEqual(headings, ["## TL;DR", "## Action items", "## Key points"])
    }

    func testALongTalkGetsNoActionItemsOrDecisions() async throws {
        // A video: even if the model lists tasks for a part, a talk's summary has none.
        let engine = ScriptedEngine(limit: 1_500) { prompt in
            if prompt.contains("## TL;DR") { return "## TL;DR\nA lecture.\n\n## Key points\n- Planning" }
            return self.partAnswer(prompt) + "\n### Decisions\n- Ship in May"
        }
        let talk = RecordingContext(source: "This transcript is from a YouTube video.", isTalk: true)
        let summary = try await Summarizer(engine: engine).summarize(longMeeting(), context: talk)
        XCTAssertNil(Summarizer.section("Action items", in: summary), summary)
        XCTAssertNil(Summarizer.section("Decisions", in: summary), summary)
        XCTAssertEqual(Summarizer.section("TL;DR", in: summary), "A lecture.")
        XCTAssertFalse(engine.prompts.contains { $0.contains("### Action items") }, "parts aren't asked for tasks")
    }

    func testATaskEveryPartMentionsIsListedOnce() async throws {
        let engine = ScriptedEngine(limit: 1_500) { prompt in
            if prompt.contains("## TL;DR") { return "## TL;DR\nPlanning." }
            return "### Notes\n- [00:00] Planning.\n\n### Decisions\n- The offsite is in March\n\n### Action items\n"
                + "- [ ] Maria: send the signed contract to legal [03:00]"
        }
        let summary = try await Summarizer(engine: engine).summarize(longMeeting())
        let actions = try XCTUnwrap(Summarizer.section("Action items", in: summary))
        XCTAssertEqual(actions.components(separatedBy: "\n").filter { $0.contains("signed contract") }.count, 1, summary)
        let decisions = try XCTUnwrap(Summarizer.section("Decisions", in: summary))
        XCTAssertEqual(decisions.components(separatedBy: "\n").filter { $0.contains("offsite") }.count, 1, summary)
    }

    func testOnlyThePartThatIsTooLongIsReadAgain() async throws {
        // Part 2 is too long for the model; once it's halved it fits. Part 1 is read once.
        let engine = ScriptedEngine(
            limit: 2_000,
            tooLong: { $0.contains("part 2 of ") && Summarizer.cost($0) > 2_000 },
            answer: { $0.contains("## TL;DR") ? "## TL;DR\nFine." : "### Notes\n- [00:00] Point." })
        let t = transcript((0..<60).map { "We went over item number \($0) of the quarterly planning list." })
        XCTAssertGreaterThan(Summarizer.cost(t.timestampedText), 3_000, "needs several parts")
        let summary = try await Summarizer(engine: engine).summarize(t)
        XCTAssertEqual(Summarizer.section("TL;DR", in: summary), "Fine.")
        XCTAssertEqual(engine.prompts.filter { $0.contains("part 1 of ") }.count, 1)
        XCTAssertEqual(engine.prompts.filter { $0.contains("part 2 of ") }.count, 3, "the failed try, then two halves")
    }

    func testCondensingRoundsCallThemNotesNotTranscript() async throws {
        // Notes about as long as each part force a second round of condensing.
        let engine = ScriptedEngine(limit: 1_500) { prompt in
            if prompt.contains("## TL;DR") { return "## TL;DR\nDone." }
            if prompt.contains("These are notes from part") { return "- [00:00] Short." }
            return "### Notes\n" + String(repeating: "- [00:00] A fairly long note about the list.\n", count: 20)
        }
        _ = try await Summarizer(engine: engine).summarize(longMeeting())
        XCTAssertTrue(engine.prompts.contains { $0.contains("These are notes from part") })
        XCTAssertFalse(engine.prompts.contains { $0.contains("These are notes") && $0.contains("of a longer transcript") })
    }

    func testPartNotesReadLooseFormats() {
        let raw = """
        Here are the notes:
        - [00:10] Budget came up

        **Decisions:**
        - Approved the budget
        Hire a designer

        Action items:
        - Maria: send the contract
        - None

        ### Notes
        - [00:40] Hiring timeline
        - [ ] Tom: post the job ad
        """
        let notes = Summarizer.PartNotes(parsing: raw)
        XCTAssertEqual(notes.decisions, ["- Approved the budget", "- Hire a designer"])
        XCTAssertEqual(notes.tasks, ["- [ ] Maria: send the contract", "- [ ] Tom: post the job ad"])
        XCTAssertEqual(notes.points, ["Here are the notes:", "- [00:10] Budget came up", "- [00:40] Hiring timeline"])
    }

    func testTasksNotSaidInThePartAreDropped() {
        let part = "[00:00] Speaker 1: Maria, please send the contract to legal."
        let kept = Summarizer.realTasks([
            "- [ ] Maria: send the contract to legal",
            "- [ ] Speaker 2: send the budget report (by Friday)",  // the prompt's example
            "- [ ] Speaker 1: water plants",                        // nothing like it was said
        ], in: part)
        XCTAssertEqual(kept, ["- [ ] Maria: send the contract to legal"])
    }

    func testAssemblePutsListsAfterTheTLDRAndReplacesTheModelsOwn() {
        let narrative = "## TL;DR\nShort.\n\n## Action items\n- [ ] made up\n\n## Key points\n- One"
        let out = Summarizer.assemble(narrative, decisions: ["- Ship in May"], tasks: ["- [ ] Tom: book the venue"])
        XCTAssertEqual(out, "## TL;DR\nShort.\n\n## Action items\n- [ ] Tom: book the venue\n\n## Decisions\n- Ship in May\n\n## Key points\n- One")
    }

    func testAppleChunkSizeFollowsTheContextWindow() {
        XCTAssertEqual(AppleIntelligenceEngine.chunkCharacters(contextSize: 4_096), 6_000)
        XCTAssertEqual(AppleIntelligenceEngine.chunkCharacters(contextSize: 8_192), 12_144)
        XCTAssertEqual(AppleIntelligenceEngine.chunkCharacters(contextSize: 512), Summarizer.minimumLimit)
    }
}
