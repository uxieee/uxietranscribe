import Foundation

/// One calendar day, from its first moment up to the first moment of the next.
/// Not always 24 hours: clock changes make some days 23 or 25.
struct DayRange {
    let start: Date
    let end: Date

    /// Oldest first; the last one is today.
    static func lastSeven(endingAt now: Date, calendar: Calendar) -> [DayRange] {
        let today = calendar.startOfDay(for: now)
        func start(_ offset: Int) -> Date {
            calendar.startOfDay(for: calendar.date(byAdding: .day, value: offset, to: today) ?? today)
        }
        return (-6...0).map { DayRange(start: start($0), end: start($0 + 1)) }
    }
}
