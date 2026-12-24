import XCTest
@testable import UrosCore

final class NoteEditingTests: XCTestCase {
    private func meeting() -> UrosCore.LibraryItem {
        var r = UrosCore.LibraryItem(id: UUID(), title: "Standup", createdAt: Date(), audioFileName: "a.caf")
        r.summary = "## In short\nSpeaker 1 ships it.\n"
        r.speakerNames = [1: "Maria"]
        return r
    }

    func testSavingWithoutChangesIsNotAnEdit() {
        var r = meeting()
        let before = r.summary
        r.applyEdit(title: "Standup", body: r.editableText)
        XCTAssertNil(r.editedAt)
        XCTAssertNil(r.originalSummary)
        XCTAssertEqual(r.summary, before)
    }

    func testAnEditKeepsTheFirstAIVersion() {
        var r = meeting()
        let first = r.summary
        r.applyEdit(title: "Standup", body: r.editableText + "\nAnd Friday off.")
        r.applyEdit(title: "Monday standup", body: r.editableText + "\nReally.")
        XCTAssertEqual(r.originalSummary, first)
        XCTAssertNotNil(r.editedAt)
        XCTAssertTrue(r.summary?.contains("Speaker 1 ships it.") == true, "names go back to labels")
        XCTAssertEqual(r.title, "Monday standup")
        XCTAssertFalse(r.titleIsAutomatic)
    }

    func testAWrittenNoteTakesItsTitleFromTheTextUntilGivenOne() {
        var r = UrosCore.LibraryItem.writtenNote()
        r.applyEdit(title: " ", body: "Buy milk\nand eggs")
        XCTAssertEqual(r.title, "Buy milk")
        XCTAssertTrue(r.titleIsAutomatic)
        XCTAssertNil(r.originalSummary)
        r.applyEdit(title: "Shopping", body: "Buy milk\nand eggs")
        XCTAssertEqual(r.title, "Shopping")
        XCTAssertFalse(r.titleIsAutomatic)
    }
}
