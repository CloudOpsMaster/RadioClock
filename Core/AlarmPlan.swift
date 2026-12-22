import Foundation

struct AlarmOccurrence {
    let alarm: Alarm
    let date: Date
    let isSnooze: Bool

    var isMorning: Bool { (4..<12).contains(Calendar.autoupdatingCurrent.component(.hour, from: date)) }

    var key: String {
        "\(alarm.id.uuidString)-\(Int(date.timeIntervalSince1970))-\(isSnooze ? "snooze" : "regular")"
    }

    static func ordered(_ left: Self, _ right: Self) -> Bool {
        left.date == right.date ? left.key < right.key : left.date < right.date
    }
}

enum AlarmPlan {
    private static func next(_ alarm: Alarm, after date: Date, calendar: Calendar) -> AlarmOccurrence? {
        alarm.next(after: date, calendar: calendar).map {
            AlarmOccurrence(alarm: alarm, date: $0, isSnooze: false)
        }
    }

    private static func snoozes(_ settings: Settings, after date: Date) -> [AlarmOccurrence] {
        settings.snoozes.filter { $0.due > date }.map {
            AlarmOccurrence(alarm: $0.alarm, date: $0.due, isSnooze: true)
        }
    }

    static func upcoming(_ settings: Settings, after date: Date,
                         calendar: Calendar = .autoupdatingCurrent) -> [AlarmOccurrence] {
        (snoozes(settings, after: date) + settings.alarms.compactMap { next($0, after: date, calendar: calendar) })
            .sorted(by: AlarmOccurrence.ordered)
    }

    static func notifications(_ settings: Settings, after date: Date, limit: Int = 60,
                              calendar: Calendar = .autoupdatingCurrent) -> [AlarmOccurrence] {
        var candidates = upcoming(settings, after: date, calendar: calendar)
        var result: [AlarmOccurrence] = []
        while result.count < limit, !candidates.isEmpty {
            let occurrence = candidates.removeFirst()
            result.append(occurrence)
            if !occurrence.isSnooze, let next = next(occurrence.alarm, after: occurrence.date, calendar: calendar) {
                let index = candidates.firstIndex { AlarmOccurrence.ordered(next, $0) } ?? candidates.endIndex
                candidates.insert(next, at: index)
            }
        }
        return result
    }
}
