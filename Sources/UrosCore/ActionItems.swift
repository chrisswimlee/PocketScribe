import EventKit
import Foundation

/// An action item line from a summary ("Sam: send the budget report (by Friday) [12:30]"),
/// cleaned up into what a reminder or calendar event needs.
public struct ActionItem: Sendable, Equatable {
    /// The task without timestamps, Markdown links or the deadline parenthetical.
    public var title: String
    /// A date found in the text ("by Friday", "Nov 14 at 3pm"), if any.
    public var due: Date?
    /// True when the text gave a time of day, not just a day.
    public var dueHasTime: Bool

    /// `spokenOn` is when the words were said or written (the note's date): "tomorrow" and
    /// "by Thursday" count from that day, not from today. Without it they count from `now`.
    public init(_ line: String, speakerNames: [Int: String]? = nil, spokenOn: Date? = nil, now: Date = Date()) {
        var text = Speakers.apply(speakerNames, to: line)
        // "[01:23](seek://83)" or "[01:23]" → gone; "[label](url)" → "label"; strip emphasis.
        text = text.replacingOccurrences(of: #"\[(?:\d{1,2}:)?\d{1,2}:\d{2}\](\([^)]*\))?"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        // "(p. 3)" / "(slide 7)" source references.
        text = text.replacingOccurrences(of: #"\s*\((?:p\.|pp\.|pages?|slides?)\s?\d+[^()]*\)"#, with: "",
                                         options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")

        var due: Date?
        var hasTime = false
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
           let match = detector.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let date = match.date, let range = Range(match.range, in: text) {
            due = date
            // "next" may sit just outside what the detector matched.
            let saysNext = text[..<range.lowerBound].lowercased().hasSuffix("next ")
            let phrase = String(text[range])
            hasTime = phrase.range(of: #"\d{1,2}(:\d{2})?\s*(am|pm|a\.m\.|p\.m\.)|\d{1,2}:\d{2}|\b(noon|midnight|morning|afternoon|evening|tonight)\b"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil
            // A deadline in parentheses, "(by Friday)", isn't part of the task name.
            text = text.replacingOccurrences(of: #"\s*\((?:by|due|before|until)?[^()]*\)\s*$"#, with: "",
                                             options: [.regularExpression, .caseInsensitive])
            let cal = Calendar.current
            if let spokenOn, let day = Self.relativeDay((saysNext ? "next " : "") + phrase, from: spokenOn, calendar: cal) {
                // The detector always counts from today; count from the day it was said instead.
                if hasTime {
                    let t = cal.dateComponents([.hour, .minute], from: date)
                    due = cal.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day) ?? day
                } else {
                    due = day
                }
            } else if let d = due, d < now, !hasTime {
                // A date that only says "today" at a time already passed means today, not a past moment.
                due = cal.startOfDay(for: now)
            }
        }
        title = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—:")))
        if title.isEmpty { title = line.trimmingCharacters(in: .whitespacesAndNewlines) }
        self.due = due
        self.dueHasTime = hasTime
    }

    /// The day a relative date phrase means, counted from `reference`: "today", "tonight",
    /// "tomorrow", "the day after tomorrow", "in 3 days", "in two weeks", "next week", "Thursday",
    /// "next Monday". Nil for anything else, including dates that name a month or a number date.
    static func relativeDay(_ phrase: String, from reference: Date, calendar cal: Calendar) -> Date? {
        let p = phrase.lowercased()
        func has(_ pattern: String) -> Bool { p.range(of: pattern, options: .regularExpression) != nil }
        if has(#"\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s*\d"#)
            || has(#"\d\s*(st|nd|rd|th)?\s+(of\s+)?(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)"#)
            || has(#"\d{1,4}[/.-]\d{1,2}"#) { return nil }
        let start = cal.startOfDay(for: reference)
        func after(_ days: Int) -> Date? { cal.date(byAdding: .day, value: days, to: start) }

        if has(#"\bday after tomorrow\b"#) { return after(2) }
        if has(#"\btomorrow\b"#) { return after(1) }
        if has(#"\b(today|tonight|this (morning|afternoon|evening))\b"#) { return after(0) }
        let numbers = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "ten": 10]
        if let r = p.range(of: #"\bin (\d+|an?|one|two|three|four|five|six|seven|ten) (day|week)s?\b"#, options: .regularExpression) {
            let words = p[r].split(separator: " ")
            let n = Int(words[1]) ?? numbers[String(words[1])] ?? 1
            return after(words[2].hasPrefix("week") ? n * 7 : n)
        }
        if has(#"\bnext week\b"#) { return after(7) }
        let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        for (i, name) in weekdays.enumerated() where has("\\b" + String(name.prefix(3)) + "(" + name.dropFirst(3) + ")?\\b") {
            var days = (i + 1 - cal.component(.weekday, from: start) + 7) % 7
            if days == 0 { days = 7 }  // "Thursday", said on a Thursday, means next week's
            if has("\\bnext " + String(name.prefix(3))) { days += 7 }  // as the system reads "next Monday"
            return after(days)
        }
        return nil
    }

    /// When a calendar event for this item should start: its time, 9:00 on its day, or tomorrow at 9:00.
    public func suggestedEventStart(now: Date = Date()) -> Date {
        let cal = Calendar.current
        if let due, dueHasTime { return due }
        let day = due ?? cal.date(byAdding: .day, value: 1, to: now)!
        return cal.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
    }
}

public enum ActionItemError: LocalizedError {
    case remindersDenied, calendarDenied, noDefaultList, noDefaultCalendar

    public var errorDescription: String? {
        switch self {
        case .remindersDenied:
            return "Uros isn't allowed to add reminders. Turn it on in System Settings › Privacy & Security › Reminders."
        case .calendarDenied:
            return "Uros isn't allowed to add events. Turn it on in System Settings › Privacy & Security › Calendars."
        case .noDefaultList: return "There's no default Reminders list to add to."
        case .noDefaultCalendar: return "There's no default calendar to add to."
        }
    }
}

/// Sends action items to Reminders and Calendar with EventKit. Everything stays on the device
/// (and in whatever account the user's Reminders and Calendar already sync with).
@MainActor
public final class ActionItemSender {
    public static let shared = ActionItemSender()
    public let store = EKEventStore()

    public init() {}

    /// Adds one reminder per item to the default Reminders list. Returns how many were added.
    @discardableResult
    public func addReminders(_ items: [ActionItem], from recordingTitle: String, link: URL? = nil) async throws -> Int {
        guard try await store.requestFullAccessToReminders() else { throw ActionItemError.remindersDenied }
        guard let list = store.defaultCalendarForNewReminders() else { throw ActionItemError.noDefaultList }
        for item in items {
            let r = EKReminder(eventStore: store)
            r.calendar = list
            r.title = item.title
            r.notes = "From “\(recordingTitle)” in Uros"
            r.url = link
            if let due = item.due {
                let comps: Set<Calendar.Component> = item.dueHasTime
                    ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
                r.dueDateComponents = Calendar.current.dateComponents(comps, from: due)
                if item.dueHasTime { r.addAlarm(EKAlarm(absoluteDate: due)) }
            }
            try store.save(r, commit: false)
        }
        try store.commit()
        return items.count
    }

    /// A new, unsaved event for the item (30 minutes, or all day when only a day was given),
    /// for the system event editor on iOS. Needs no Calendar permission until it is saved there.
    public func draftEvent(_ item: ActionItem, from recordingTitle: String, link: URL? = nil) -> EKEvent {
        let e = EKEvent(eventStore: store)
        e.title = item.title
        e.notes = "From “\(recordingTitle)” in Uros"
        e.url = link
        let start = item.suggestedEventStart()
        e.startDate = start
        e.endDate = start.addingTimeInterval(30 * 60)
        return e
    }

    /// Saves an event straight to the default calendar (asks for add-only Calendar access).
    /// Returns its start date so the UI can say when it was added.
    @discardableResult
    public func addEvent(_ item: ActionItem, from recordingTitle: String, link: URL? = nil) async throws -> Date {
        guard try await store.requestWriteOnlyAccessToEvents() else { throw ActionItemError.calendarDenied }
        let e = draftEvent(item, from: recordingTitle, link: link)
        guard let cal = store.defaultCalendarForNewEvents else { throw ActionItemError.noDefaultCalendar }
        e.calendar = cal
        try store.save(e, span: .thisEvent, commit: true)
        return e.startDate
    }
}
