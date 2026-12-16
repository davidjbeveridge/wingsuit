import EventKit
import Foundation
import os

public struct CalendarEventSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let startDate: Date
    public let endDate: Date
    public let location: String?
    public let notes: String?
    public let joinURL: String?

    public init(
        id: String = UUID().uuidString,
        title: String,
        startDate: Date,
        endDate: Date,
        location: String? = nil,
        notes: String? = nil,
        joinURL: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.location = location
        self.notes = notes
        self.joinURL = joinURL
    }
}

/// Native macOS EventKit calendar bridge enabling capability-first meeting lookup & join without GUI clicking.
public final class CalendarBridge: @unchecked Sendable {
    public typealias EventLoader = @Sendable (_ now: Date) async -> [CalendarEventSnapshot]

    private let customLoader: EventLoader?
    private let queue = DispatchQueue(label: "com.wingsuit.calendar-bridge", qos: .userInitiated)

    public init(customLoader: EventLoader? = nil) {
        self.customLoader = customLoader
    }

    /// Extracts Zoom, Google Meet, Microsoft Teams, Webex, or general https URLs from meeting fields.
    public static func extractMeetingURL(from text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let priorityPatterns = [
            #"https?://(?:[a-z0-9-]+\.)?zoom\.us/[jw]/[^\s<>\"')\]}]+"#,
            #"https?://meet\.google\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}(?:\?[^\s<>\"')\]}]+)?"#,
            #"https?://teams\.microsoft\.com/l/meetup-join/[^\s<>\"')\]}]+"#,
            #"https?://(?:[a-z0-9-]+\.)?webex\.com/(?:meet|join)/[^\s<>\"')\]}]+"#,
            #"https?://facetime\.apple\.com/join[^\s<>\"')\]}]+"#,
            #"https?://[^\s<>\"')\]}]+"#
        ]
        for pattern in priorityPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
                if let match = regex.firstMatch(in: text, range: nsRange),
                   let swiftRange = Range(match.range, in: text) {
                    return String(text[swiftRange])
                }
            }
        }
        return nil
    }

    /// Finds the current ongoing or next upcoming appointment within `lookaheadHours`.
    public func nextUpcomingEvent(now: Date = Date(), lookaheadHours: Int = 12) async -> CalendarEventSnapshot? {
        let events: [CalendarEventSnapshot]
        if let customLoader {
            events = await customLoader(now)
        } else {
            events = await fetchFromEventKit(now: now, lookaheadHours: lookaheadHours)
        }

        let cutoff = now.addingTimeInterval(TimeInterval(lookaheadHours * 3600))
        return events
            .filter { $0.endDate >= now && $0.startDate <= cutoff }
            .sorted { lhs, rhs in
                // Prefer an event starting very soon or currently active.
                lhs.startDate < rhs.startDate
            }
            .first
    }

    private func fetchFromEventKit(now: Date, lookaheadHours: Int) async -> [CalendarEventSnapshot] {
        await withCheckedContinuation { continuation in
            queue.async {
                let store = EKEventStore()
                let status = EKEventStore.authorizationStatus(for: .event)

                switch status {
                case .fullAccess, .authorized:
                    continuation.resume(returning: Self.queryEvents(store: store, now: now, lookaheadHours: lookaheadHours))
                case .notDetermined:
                    store.requestFullAccessToEvents { granted, _ in
                        guard granted else {
                            continuation.resume(returning: [])
                            return
                        }
                        let freshStore = EKEventStore()
                        continuation.resume(returning: Self.queryEvents(store: freshStore, now: now, lookaheadHours: lookaheadHours))
                    }
                default:
                    continuation.resume(returning: [])
                }
            }
        }
    }

    private static func queryEvents(store: EKEventStore, now: Date, lookaheadHours: Int) -> [CalendarEventSnapshot] {
        let start = now.addingTimeInterval(-15 * 60)
        let end = now.addingTimeInterval(TimeInterval(lookaheadHours * 3600))
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let rawEvents = store.events(matching: predicate)
        return rawEvents.map { ev in
            let explicitURL = ev.url?.absoluteString
            let extracted = explicitURL
                ?? Self.extractMeetingURL(from: ev.location)
                ?? Self.extractMeetingURL(from: ev.notes)
            return CalendarEventSnapshot(
                id: ev.eventIdentifier ?? UUID().uuidString,
                title: ev.title ?? "Calendar Event",
                startDate: ev.startDate,
                endDate: ev.endDate,
                location: ev.location,
                notes: ev.notes,
                joinURL: extracted
            )
        }
    }
}
