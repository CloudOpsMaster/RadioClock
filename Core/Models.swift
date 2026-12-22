import Foundation

enum Theme: String, CaseIterable, Codable {
    case teal, amber, red, ice, violet, rose, lime, silver
}

enum ClockFace: String, CaseIterable, Codable {
    case flip, railway, minimal, studio, classic, neon
    case vector, matrix, nixie, prism, deco

    var analog: Bool { self == .railway || self == .deco }
}

enum HolidaySkin: String, CaseIterable, Codable {
    case evergreen = "Evergreen"
    case midnight = "Midnight Gold"
    case aurora = "Polar Night"
    case classic = "Classic Winter"
    case fir3D = "Nordic Fir 3D"
    case forest3D = "Golden Forest 3D"
    case globe3D = "Snow Globe 3D"

    var uses3DScene: Bool { self == .fir3D || self == .forest3D || self == .globe3D }
}

enum Snowfall: String, Codable, CaseIterable {
    case light, gentle, heavy
    var count: Int {
        switch self {
        case .light: return 18
        case .gentle: return 42
        case .heavy: return 80
        }
    }
}

enum WinterStyle: String, CaseIterable, Codable {
    case automatic, always, off

    func isVisible(inWinter: Bool) -> Bool {
        self == .always || (self == .automatic && inWinter)
    }
}

struct Station: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var url: URL
    var tags: String

    static func streamURL(_ input: String) -> URL? {
        guard input.count <= 2048, let parts = URLComponents(string: input),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return nil }
        return parts.url
    }
}

struct Alarm: Codable, Identifiable, Equatable {
    var id = UUID()
    var hour = 7
    var minute = 0
    var enabled = true
    var weekdays: Set<Int> = []
    var stationID: UUID?
    var fade = 30
    var snooze = 9

    var valid: Bool {
        (0...23).contains(hour) && (0...59).contains(minute) &&
        weekdays.allSatisfy { (1...7).contains($0) } &&
        (0...120).contains(fade) && (1...30).contains(snooze)
    }

    func next(after date: Date, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        guard enabled, valid else { return nil }
        let days: [Int?] = weekdays.isEmpty ? [nil] : weekdays.map(Optional.some)
        return days.compactMap { weekday in
            calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute, second: 0, weekday: weekday),
                              matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
        }.min()
    }
}

struct Snooze: Codable, Equatable {
    var alarm: Alarm
    var due: Date

    init(alarm: Alarm, from date: Date) {
        self.alarm = alarm
        due = date.addingTimeInterval(Double(alarm.snooze * 60))
    }
}

struct Settings: Codable, Equatable {
    var theme = Theme.teal
    var clockFace: ClockFace?
    var showSeconds: Bool?
    var snowfall: Snowfall?
    var winterVisitors: Bool?
    var holidaySkin: HolidaySkin?
    var winterStyle: WinterStyle?
    var treeStyle: WinterStyle?
    var protectedClock: Bool?
    var brightness = 0.65
    var volume = 0.75
    var twentyFourHour = true
    var onboarded = false
    var weatherPlace: WeatherPlace?
    var alarms: [Alarm] = []
    var snoozes: [Snooze] = []
    var favorites: [Station] = []
    var manual: [Station] = []
    var alarmStations: [Station] = []

    var selected: Station?
    var remoteEnabled = false
    var sleepUntil: Date?
    var revision = UUID()
}

protocol SettingsPersistence {
    func load() throws -> Settings
    func save(_ settings: Settings) throws
}

struct SettingsStore: SettingsPersistence {
    let file: URL

    func load() throws -> Settings {
        guard FileManager.default.fileExists(atPath: file.path) else { return Settings() }
        return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file))
    }

    func save(_ settings: Settings) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(settings).write(to: file, options: .atomic)
    }
}

struct PlaybackRecovery {
    private(set) var attempts = 0
    mutating func nextDelay() -> TimeInterval? {
        guard attempts < 4 else { return nil }
        defer { attempts += 1 }
        return Double(1 << attempts)
    }
}

enum AlarmAudio {
    static func useFallback(hasStream: Bool, playing: Bool, elapsed: TimeInterval) -> Bool {
        !hasStream || (!playing && elapsed >= 12)
    }
}
