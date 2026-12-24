import UniformTypeIdentifiers
import XCTest
@testable import UrosCore

final class LibraryWorkTests: XCTestCase {
    func testASecondStartIsRefusedUntilTheFirstFinishes() {
        var gate = RecordingStart()
        XCTAssertTrue(gate.claim())
        XCTAssertFalse(gate.claim(), "a second tap while the first recorder is starting does nothing")
        gate.began()
        XCTAssertTrue(gate.isRecording)
        XCTAssertFalse(gate.claim())
        gate.ended()
        XCTAssertFalse(gate.isRecording)
        XCTAssertTrue(gate.claim())
        gate.failed()
        XCTAssertFalse(gate.isStarting)
        XCTAssertTrue(gate.claim())
    }

    func testANewSummaryKeepsMarksForTasksThatRemain() {
        var item = LibraryItem(title: "Sync", audioFileName: "a.caf", status: .ready)
        item.summary = """
        ## TL;DR
        A sync.

        ## Action items
        - [ ] Send the build
        - [ ] Review the articles
        - [ ] Set up the inbox
        """
        item.checkedActions = [0, 2]
        item.sentToReminders = [0]
        item.sentToCalendar = [2]
        item.editedAt = Date()
        item.originalSummary = "the user's copy"
        item.applyGeneratedSummary(
            """
            ## TL;DR
            A shorter sync.

            ## Action items
            - [ ] Set up the inbox
            - [ ] Send the build
            """,
            noteKind: nil, tags: nil, engineName: "test")
        XCTAssertEqual(item.checkedActions, [0, 1])
        XCTAssertEqual(item.sentToReminders, [1])
        XCTAssertEqual(item.sentToCalendar, [0])
        XCTAssertNil(item.editedAt)
        XCTAssertNil(item.originalSummary)
        XCTAssertEqual(item.status, .ready)
        XCTAssertEqual(item.engineName, "test")
    }

    func testANewSummaryDropsMarksWhenTheTasksAreGone() {
        var item = LibraryItem(title: "Sync", audioFileName: "a.caf", status: .ready)
        item.summary = "## Action items\n- [ ] Send the build"
        item.checkedActions = [0]
        item.sentToReminders = [0]
        item.applyGeneratedSummary("## TL;DR\nNothing to do.", noteKind: nil, tags: nil, engineName: "test")
        XCTAssertTrue(item.checkedActions.isEmpty)
        XCTAssertEqual(item.sentToReminders, [])
    }

    func testImportReportsEveryProblem() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "import-\(UUID().uuidString)", directoryHint: .isDirectory)
        let audio = root.appending(path: "Audio", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = root.appending(path: "notes.txt")
        try "Remember the milk.".write(to: notes, atomically: true, encoding: .utf8)
        let missing = root.appending(path: "gone.m4a")
        let oldWord = root.appending(path: "minutes.doc")
        let picture = root.appending(path: "photo.dat")

        let result = LibraryImport.importFiles(
            [notes, missing, oldWord, picture], into: audio, audioTypes: [.audio, .movie])

        XCTAssertEqual(result.items.map(\.title), ["notes"])
        XCTAssertEqual(result.items.first?.titleIsAutomatic, false)
        let message = try XCTUnwrap(result.message)
        XCTAssertTrue(message.contains("Couldn't import gone.m4a"), message)
        XCTAssertTrue(message.contains("minutes.doc"), message)
        XCTAssertTrue(message.contains("photo.dat"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.appending(path: result.items[0].audioFileName).path))
    }
}
