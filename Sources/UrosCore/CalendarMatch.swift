import EventKit
import Foundation

/// The calendar event happening now, used to title a recording and to tell the
/// summary who was invited. Reading the calendar is separate from adding events.
public enum CalendarMatch {
    public struct Event: Sendable, Equatable {
        public var title: String
        public var start: Date
        public var end: Date
        public var attendees: [String]
        public var allDay: Bool

        public init(title: String, start: Date, end: Date, attendees: [String], allDay: Bool) {
            self.title = title
            self.start = start
            self.end = end
            self.attendees = attendees
            self.allDay = allDay
        }
    }

    /// The timed event that contains `now`, or the next one starting within `startingWithin`.
    /// All-day events are skipped so a holiday doesn't take the title of a meeting.
    /// When two events overlap, the one that started later wins.
    public static func current(in events: [Event], at now: Date, startingWithin: TimeInterval = 600) -> Event? {
        let timed = events.filter {
            !$0.allDay && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.end > $0.start
        }
        let ongoing = timed.filter { $0.start <= now && $0.end > now }
        if let best = ongoing.max(by: { $0.start < $1.start }) { return best }
        let upcoming = timed.filter { $0.start > now && $0.start <= now.addingTimeInterval(startingWithin) }
        return upcoming.min(by: { $0.start < $1.start })
    }

    /// The event the user is in, if Calendar access was granted. Nil when it wasn't, or when nothing matches.
    public static func currentMeeting(at now: Date = Date()) async -> Event? {
        let store = EKEventStore()
        let allowed = (try? await store.requestFullAccessToEvents()) ?? false
        guard allowed else { return nil }
        let start = now.addingTimeInterval(-6 * 3600)
        let end = now.addingTimeInterval(6 * 3600)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate).map { event in
            Event(
                title: event.title ?? "",
                start: event.startDate,
                end: event.endDate,
                attendees: attendeeNames(event),
                allDay: event.isAllDay)
        }
        return current(in: events, at: now)
    }

    private static func attendeeNames(_ event: EKEvent) -> [String] {
        var seen = Set<String>()
        return (event.attendees ?? []).compactMap { person in
            let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard name.count >= 2, seen.insert(name.lowercased()).inserted else { return nil }
            return name
        }
    }
}
