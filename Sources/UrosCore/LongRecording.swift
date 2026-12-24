import Foundation

/// Long recordings: the transcript is read in parts, and each part gives notes, decisions and
/// tasks. The notes are condensed again until they fit one request, but the decisions and tasks
/// go into the summary as they were found, so a task said in minute 50 of a long meeting isn't
/// lost when the notes are shortened a second or third time.
extension Summarizer {
    /// What the model wrote about one part of a recording.
    struct PartNotes: Equatable {
        var points: [String] = []
        var decisions: [String] = []
        var tasks: [String] = []

        mutating func append(_ other: PartNotes) {
            points += other.points
            decisions += other.decisions
            tasks += other.tasks
        }

        private enum Kind { case points, decisions, tasks }

        /// Reads the model's reply. Small models don't always keep to the format, so headings
        /// may be "### Decisions", "**Decisions:**" or "Decisions:", and a checkbox line counts
        /// as a task wherever it appears.
        init(parsing raw: String) {
            var kind = Kind.points
            for line in Summarizer.tidy(raw).components(separatedBy: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || Self.saysNothing(t) { continue }
                if let heading = Self.heading(t) { kind = heading; continue }
                if t.hasPrefix("- [ ] ") || t.hasPrefix("- [x] ") || t.hasPrefix("- [X] ") {
                    tasks.append(t)
                    continue
                }
                switch kind {
                case .points: points.append(line)
                case .decisions: decisions.append(t.hasPrefix("- ") ? t : "- " + t)
                case .tasks:
                    let body = t.hasPrefix("- ") || t.hasPrefix("* ") ? String(t.dropFirst(2)) : t
                    tasks.append("- [ ] " + body)
                }
            }
        }

        init(points: [String] = [], decisions: [String] = [], tasks: [String] = []) {
            self.points = points
            self.decisions = decisions
            self.tasks = tasks
        }

        /// The section a heading line starts, or nil if the line isn't a heading.
        private static func heading(_ line: String) -> Kind? {
            let isMarked = line.hasPrefix("#") || line.hasPrefix("**") || line.hasSuffix(":")
            guard isMarked, !line.hasPrefix("- ") else { return nil }
            let name = line.trimmingCharacters(in: CharacterSet(charactersIn: "#*_: ")).lowercased()
            switch name {
            case "decisions", "decided", "decisions made", "agreed": return .decisions
            case "action items", "action item", "tasks", "to-dos", "todos", "to do", "next steps": return .tasks
            case "notes", "points", "key points", "summary": return .points
            default:
                // Any other Markdown heading ("### Notes", "## TL;DR") starts plain notes.
                return line.hasPrefix("#") ? .points : nil
            }
        }

        /// "- None", "No decisions." and the like, which small models write under an empty heading.
        private static func saysNothing(_ line: String) -> Bool {
            var s = line.lowercased()
            for p in ["- [ ] ", "- "] where s.hasPrefix(p) { s = String(s.dropFirst(p.count)) }
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: " ._*()"))
            let empty: Set<String> = [
                "none", "n/a", "nothing", "none mentioned", "no decisions", "no decisions made",
                "no action items", "no tasks", "none in this part", "nothing decided",
            ]
            return empty.contains(s)
        }
    }

    static func partPrompt(
        _ text: String, index: Int, total: Int, isNotes: Bool, context: RecordingContext = RecordingContext()
    ) -> String {
        let guideBlock = Self.guideBlock(context, limit: chunkGuideLimit)
        if isNotes {
            return """
            These are notes from part \(index) of \(total) of a long recording. \
            Condense them into fewer bullet points, keeping every topic, fact, name and number \
            and the [mm:ss] timestamp of each point. Do not add an introduction.

            ---
            \(text)
            """
        }
        if context.isTalk {
            // A talk (a video) has no tasks or decisions to collect: small models invent them.
            return """
            This is part \(index) of \(total) of a longer transcript. Write concise bullet-point notes \
            covering every topic, fact, name and number in this part. Keep the [mm:ss] timestamp of \
            where each point is discussed. Do not add an introduction.

            \(guideBlock)---
            \(text)
            """
        }
        return """
        This is part \(index) of \(total) of a longer transcript. Write notes on this part in exactly this format:

        ### Notes
        - [mm:ss] one bullet per topic, fact or number, with the timestamp where it comes up

        ### Decisions
        - anything decided or agreed in this part

        ### Action items
        - [ ] Speaker 2: send the budget report (by Friday) [mm:ss]

        Under Action items list only tasks someone said they or someone else will do. Start with \
        the owner when it is clear, add the deadline only if one was given, and end with the \
        timestamp. Leave a section empty if this part has nothing for it. Do not add an introduction.

        \(guideBlock)---
        \(text)
        """
    }

    /// The summary request once the notes fit. Decisions and tasks are shown to the model so the
    /// TL;DR can mention them, but they are put into the summary by `assemble`, not rewritten.
    static func notesFinalPrompt(
        _ points: String, lists: String, context: RecordingContext = RecordingContext(), guideLimit: Int = .max
    ) -> String {
        let guideBlock = Self.guideBlock(context, limit: guideLimit)
        return """
        Below are notes taken from consecutive parts of one recording\(lists.isEmpty ? "" : ", then the decisions and tasks found in it").
        Write a summary in Markdown with exactly these sections (omit a section only if it would be empty):

        ## TL;DR
        Two or three sentences.

        ## Key points
        Bullet list of the most important ideas, in order.

        ## Notable moments
        Bullet list of up to 6 moments worth revisiting, each starting with its [mm:ss] timestamp.

        Do not write a Decisions or Action items section; those are added separately.

        \(guideBlock)---
        \(points)\(lists.isEmpty ? "" : "\n\n" + lists)
        """
    }

    /// Decisions and tasks as reference for the final request, clipped to `limit`.
    static func listsBlock(_ found: PartNotes, limit: Int) -> String {
        var parts: [String] = []
        if !found.decisions.isEmpty { parts.append("Decisions:\n" + found.decisions.joined(separator: "\n")) }
        if !found.tasks.isEmpty { parts.append("Tasks:\n" + found.tasks.joined(separator: "\n")) }
        let block = parts.joined(separator: "\n\n")
        return cost(block) > limit ? clip(block, toCost: limit) : block
    }

    /// The model's summary with the collected decisions and tasks put in after the TL;DR,
    /// in place of any it wrote itself.
    static func assemble(_ narrative: String, decisions: [String], tasks: [String]) -> String {
        var lines = narrative.components(separatedBy: "\n")
        // Drop Action items / Decisions sections the model wrote anyway.
        var i = 0
        while i < lines.count {
            let h = lines[i].trimmingCharacters(in: .whitespaces).lowercased()
            if h == "## action items" || h == "## decisions" {
                let end = lines[(i + 1)...].firstIndex(where: { $0.hasPrefix("## ") }) ?? lines.endIndex
                lines.removeSubrange(i..<end)
            } else {
                i += 1
            }
        }
        var inserted: [String] = []
        if !tasks.isEmpty { inserted += ["## Action items"] + tasks + [""] }
        if !decisions.isEmpty { inserted += ["## Decisions"] + decisions + [""] }
        guard !inserted.isEmpty else { return lines.joined(separator: "\n") }
        // After the TL;DR section, or at the top if there isn't one.
        var at = 0
        if let tldr = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## tl;dr" }) {
            at = lines[(tldr + 1)...].firstIndex(where: { $0.hasPrefix("## ") }) ?? lines.endIndex
        }
        if at > 0, !(lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty) { inserted.insert("", at: 0) }
        lines.insert(contentsOf: inserted, at: at)
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Tasks that share no real word with the part they came from, or that copy the example
    /// task from the prompt, were made up. Speaker labels don't count as shared words.
    static func realTasks(_ tasks: [String], in text: String) -> [String] {
        let plain = text.replacingOccurrences(of: #"Speaker \d+"#, with: " ", options: .regularExpression)
        let copiedExample = !plain.lowercased().contains("budget")
        let kept = dropInventedTasks(tasks.joined(separator: "\n"), transcript: plain)
            .components(separatedBy: "\n").filter { !$0.isEmpty }
        return kept.filter { !(copiedExample && $0.lowercased().contains("send the budget report")) }
    }

    // MARK: Running it

    /// A recording summary: one request if the transcript fits, otherwise in parts.
    func meetingSummary(
        lines: [String], context: RecordingContext, limit: Int,
        progress: (@Sendable (SummaryProgress) -> Void)?
    ) async throws -> String {
        let prompts = Self.recordingPrompts(context: context, limit: limit)
        let full = lines.joined(separator: "\n")
        let finalRoom = max(limit / 2, limit - prompts.finalExtra)
        if Self.cost(full) <= finalRoom {
            progress?(.combining)
            let raw = try await engine.complete(system: prompts.system, prompt: prompts.final(full, false))
            return Self.tidy(raw)
        }
        let chunkRoom = max(limit / 2, limit - prompts.chunkExtra)
        let chunks = Self.chunk(lines: lines, limit: chunkRoom)
        var found = PartNotes()
        for (i, chunk) in chunks.enumerated() {
            progress?(.summarizingChunk(i + 1, of: chunks.count))
            found.append(try await notes(on: chunk, index: i + 1, total: chunks.count, isNotes: false, context: context))
        }
        return try await combine(found, context: context, limit: limit, sizeBefore: Self.cost(full), depth: 0, progress: progress)
    }

    /// Notes on one part. If the model says the part is too long, only this part is split in
    /// two and read again; the parts already done are kept.
    func notes(
        on text: String, index: Int, total: Int, isNotes: Bool, context: RecordingContext
    ) async throws -> PartNotes {
        do {
            let raw = try await engine.complete(
                system: Self.system, prompt: Self.partPrompt(text, index: index, total: total, isNotes: isNotes, context: context))
            var found = PartNotes(parsing: raw)
            if isNotes || context.isTalk {
                // Decisions and tasks were collected from the transcript already, or a talk has none.
                found.decisions = []
                found.tasks = []
            } else {
                found.tasks = Self.realTasks(found.tasks, in: text)
            }
            return found
        } catch UrosError.contextTooLong {
            let lines = text.components(separatedBy: "\n")
            guard lines.count >= 2, Self.cost(text) > Self.minimumLimit / 2 else { throw UrosError.contextTooLong }
            let half = lines.count / 2
            var first = try await notes(
                on: lines[..<half].joined(separator: "\n"), index: index, total: total, isNotes: isNotes, context: context)
            first.append(try await notes(
                on: lines[half...].joined(separator: "\n"), index: index, total: total, isNotes: isNotes, context: context))
            return first
        }
    }

    /// Condenses the notes until they fit, then writes the summary around the collected lists.
    func combine(
        _ found: PartNotes, context: RecordingContext, limit: Int, sizeBefore: Int, depth: Int,
        progress: (@Sendable (SummaryProgress) -> Void)?
    ) async throws -> String {
        let guideLimit = Self.finalGuideLimit(limit)
        let guideCost = Self.cost(Self.guideBlock(context, limit: guideLimit))
        let lists = Self.listsBlock(found, limit: limit / 4)
        let finalRoom = max(limit / 3, limit - guideCost - Self.cost(lists))
        let points = found.points.joined(separator: "\n")

        func finish(_ material: String, notice: Bool) async throws -> String {
            progress?(.combining)
            let raw: String
            do {
                raw = try await engine.complete(
                    system: Self.system,
                    prompt: Self.notesFinalPrompt(material, lists: lists, context: context, guideLimit: guideLimit))
            } catch UrosError.contextTooLong where limit > Self.minimumLimit {
                // Condense the notes further rather than reading the whole recording again.
                return try await combine(
                    found, context: context, limit: max(Self.minimumLimit, limit * 2 / 3),
                    sizeBefore: sizeBefore, depth: depth, progress: progress)
            }
            let summary = Self.assemble(Self.tidy(raw), decisions: found.decisions, tasks: found.tasks)
            return notice ? Self.cutNotice + "\n\n" + summary : summary
        }

        if Self.cost(points) <= finalRoom { return try await finish(points, notice: false) }
        // Notes that aren't getting shorter never will. Summarize what fits, and say so.
        if Self.cost(points) * 10 >= sizeBefore * 9 || depth >= 8 {
            return try await finish(Self.clip(points, toCost: finalRoom), notice: true)
        }
        let room = max(limit / 2, limit - Self.cost(Self.guideBlock(context, limit: Self.chunkGuideLimit)))
        let chunks = Self.chunk(lines: found.points, limit: room)
        var condensed = found
        condensed.points = []
        for (i, chunk) in chunks.enumerated() {
            progress?(.summarizingChunk(i + 1, of: chunks.count))
            condensed.points += try await notes(
                on: chunk, index: i + 1, total: chunks.count, isNotes: true, context: context).points
        }
        return try await combine(
            condensed, context: context, limit: limit, sizeBefore: Self.cost(points), depth: depth + 1, progress: progress)
    }
}
