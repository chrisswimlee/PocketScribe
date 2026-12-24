import Foundation

extension LibraryItem {
    /// The text the editor starts from: what the summary or note shows, with speaker names filled in.
    public var editableText: String { displaySummary ?? "" }

    /// Saves what the editor holds. The AI's first version is kept so it can be restored.
    /// Saving without changing the text doesn't count as an edit.
    public mutating func applyEdit(title newTitle: String, body: String, at now: Date = Date()) {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if text != editableText.trimmingCharacters(in: .whitespacesAndNewlines) {
            let before = actionLines
            if !isWritten, originalSummary == nil { originalSummary = summary }
            // Speaker names shown in the editor are saved as "Speaker 1" labels again.
            summary = storedSummary(forEdited: text)
            editedAt = now
            remapActionMarks(from: before)
        }
        if isWritten {
            titleIsAutomatic = newTitle.isEmpty
            title = newTitle.isEmpty ? Self.title(forNote: text, createdAt: createdAt) : newTitle
        } else if !newTitle.isEmpty, newTitle != title {
            title = newTitle
            titleIsAutomatic = false
        }
    }
}
