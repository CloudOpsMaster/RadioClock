import Foundation
import Testing
@testable import ClockCore

struct ClockCoreTests {
    @Test func testWeatherConditionsAndOptionalCity() throws {
        let fixtures = [(0, 1, "Sunny"), (0, 0, "Clear"), (63, 1, "Rain"), (73, 0, "Snow")]
        for (code, daylight, expected) in fixtures {
            let payload = Data("""
                {"temperature_2m":-2.5,"wind_speed_10m":17,"weather_code":\(code),"is_day":\(daylight)}
                """.utf8)
            let weather = try JSONDecoder().decode(ClockWeather.self, from: payload)
            #expect(weather.condition.name == expected)
            #expect(weather.temperature == -2.5)
            #expect(weather.wind == 17)
        }
        let original = Settings()
        let saved = try JSONEncoder().encode(original)
        #expect(try JSONDecoder().decode(Settings.self, from: saved).weatherPlace == nil)
    }

    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    @Test func testWeekdaysAndDisabledAlarm() {
        var alarm = Alarm(hour: 7, minute: 15, weekdays: [2, 3, 4, 5, 6])
        let after = date("2026-11-27T07:15:00Z")
        #expect(alarm.next(after: after, calendar: calendar("UTC")) == date("2026-11-30T07:15:00Z"))
        #expect(alarm.next(after: after, calendar: calendar("America/New_York")) == date("2026-11-27T12:15:00Z"))
        alarm.enabled = false
        #expect(alarm.next(after: after, calendar: calendar("UTC")) == nil)
    }

    @Test func testSpringDSTGapAndFallDSTOverlap() {
        let ny = calendar("America/New_York")
        let spring = Alarm(hour: 2, minute: 30, weekdays: [1])
        #expect(spring.next(after: date("2026-03-08T05:00:00Z"), calendar: ny) == date("2026-03-08T07:00:00Z"))
        let fall = Alarm(hour: 1, minute: 30, weekdays: [1])
        let first = date("2026-11-01T05:30:00Z")
        #expect(fall.next(after: date("2026-11-01T04:00:00Z"), calendar: ny) == first)
        #expect(fall.next(after: first, calendar: ny) == date("2026-11-08T06:30:00Z"))
    }

    @Test func testAbsoluteSnoozeAcrossDST() {
        let alarm = Alarm(snooze: 9)
        let snooze = Snooze(alarm: alarm, from: date("2026-03-08T06:57:00Z"))
        #expect(snooze.due == date("2026-03-08T07:06:00Z"))
        #expect(snooze.alarm == alarm)
    }

    @Test func testNotificationQueueMergesSnoozesAndRecurringOccurrences() {
        let start = date("2026-11-28T06:51:00Z")
        let daily = Alarm()
        var settings = Settings()
        settings.alarms = [daily, Alarm(hour: 8), Alarm(hour: 6, enabled: false)]
        settings.snoozes = [Snooze(alarm: daily, from: start)]
        let requests = AlarmPlan.notifications(settings, after: start, limit: 4, calendar: calendar("UTC"))
        #expect(requests.map(\.date) == [
            date("2026-11-28T07:00:00Z"), date("2026-11-28T07:00:00Z"),
            date("2026-11-28T08:00:00Z"), date("2026-11-29T07:00:00Z")
        ])
        #expect(requests.filter(\.isSnooze).count == 1)
        #expect(Set(requests.map(\.key)).count == requests.count)
    }

    @Test func testAtomicPersistenceAndUnreadableData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(file: directory.appendingPathComponent("settings.json"))
        #expect(try store.load().alarms.isEmpty)
        let alarm = Alarm(snooze: 8)
        var original = Settings()
        original.alarms = [alarm]
        original.snoozes = [Snooze(alarm: alarm, from: Date())]
        original.theme = .red
        original.remoteEnabled = true
        original.sleepUntil = Date().addingTimeInterval(900)
        try store.save(original)
        #expect(try store.load() == original)
        original.brightness = 0.4
        try store.save(original)
        #expect(try store.load() == original)
        try Data("invalid".utf8).write(to: store.file)
        #expect(throws: (any Error).self) { try store.load() }
    }

    @Test func testFallbackAndBoundedStreamRetries() {
        #expect(AlarmAudio.useFallback(hasStream: false, playing: false, elapsed: 0))
        #expect(!(AlarmAudio.useFallback(hasStream: true, playing: false, elapsed: 11.99)))
        #expect(AlarmAudio.useFallback(hasStream: true, playing: false, elapsed: 12))
        #expect(!(AlarmAudio.useFallback(hasStream: true, playing: true, elapsed: 20)))
        var retries = PlaybackRecovery()
        #expect((0..<4).compactMap { _ in retries.nextDelay() } == [1, 2, 4, 8])
        #expect(retries.nextDelay() == nil)
    }

    @Test func testCatalogParsesOnlyUSHTTPSAndDeduplicates() throws {
        let id = UUID()
        func entry(_ name: String, _ country: String, _ url: String, _ uuid: UUID = UUID()) -> [String: String] {
            ["stationuuid": uuid.uuidString, "name": name, "countrycode": country, "url_resolved": url]
        }
        let body = try JSONSerialization.data(withJSONObject: [
            entry(" WNYC ", "US", "https://example.test/live", id),
            entry("Duplicate", "US", "https://example.test/duplicate", id),
            entry("Canada", "CA", "https://example.test/ca"),
            entry("Plaintext", "US", "http://example.test/a"),
            entry("Invalid", "US", "https://user@example.test/a")
        ])
        #expect(try StationRepository.parse(body).map(\.name) == ["WNYC"])
        #expect(throws: (any Error).self) { try StationRepository.parse(Data("bad JSON".utf8)) }
        #expect(Station.streamURL("https:///nohost") == nil)
    }

    @Test func testPairingCSRFExpiryAndRevocation() throws {
        var access = RemoteAccess()
        let now = date("2026-11-28T12:00:00Z")
        access.issue(now: now)
        let code = try #require(access.code)
        #expect(access.pair(code, now: now.addingTimeInterval(300)) == nil)
        access.issue(now: now)
        let validCode = try #require(access.code)
        let paired = access.pair(validCode, now: now)
        let session = try #require(paired)
        #expect(access.pair(validCode, now: now) == nil)
        #expect(access.authorize(token: nil, csrf: nil, mutation: false, now: now) == nil)
        #expect(access.authorize(token: session.token, csrf: nil, mutation: false, now: now) != nil)
        #expect(access.authorize(token: session.token, csrf: "wrong", mutation: true, now: now) == nil)
        #expect(access.authorize(token: session.token, csrf: session.csrf, mutation: true, now: now) != nil)
        #expect(access.authorize(token: session.token, csrf: nil, mutation: false, now: session.expiry) == nil)
        access.revoke()
        #expect(access.authorize(token: session.token, csrf: session.csrf, mutation: true, now: now) == nil)
        access.issue(now: now)
        let fresh = try #require(access.code)
        let pairedAgain = access.pair(fresh, now: now)
        let reconnected = try #require(pairedAgain)
        #expect(reconnected.token != session.token)
    }

    @Test func testPairingRateLimit() throws {
        var access = RemoteAccess()
        let now = Date()
        access.issue(now: now)
        let code = try #require(access.code)
        for _ in 0..<8 { #expect(access.pair("bad", now: now) == nil) }
        #expect(access.pair(code, now: now) == nil)
        #expect(access.pair(code, now: now.addingTimeInterval(60)) != nil)
    }

    @Test func testHTTPFramingRejectsInvalidRequests() throws {
        let start = "POST /settings HTTP/1.1\r\nHost: 192.168.0.1:8765\r\n"
        func read(_ remainder: String) throws -> RemoteRequest? {
            try RemoteRequest.parse(Data((start + remainder).utf8))
        }
        #expect(try read("Content-Length: 3\r\n\r\na") == nil)
        #expect(try read("Content-Length: 3\r\n\r\nabc")?.body == Data("abc".utf8))
        #expect(throws: (any Error).self) { try read("Content-Length: 1\r\nContent-Length: 3\r\n\r\nabc") }
        #expect(throws: (any Error).self) { try read("Transfer-Encoding: chunked\r\n\r\n") }
        #expect(throws: (any Error).self) { try read("Content-Length: -1\r\n\r\n") }
        #expect(throws: (any Error).self) { try read("Content-Length: 99999\r\n\r\n") }
        #expect(throws: (any Error).self) { try read("Content-Length: 1\r\n\r\nabc") }
    }

    @Test func testRemoteRejectsInvalidInputAndConcurrentRevision() throws {
        var settings = Settings()
        var first = RemoteSettings(settings)
        var second = RemoteSettings(settings)
        first.volume = 0.25
        try first.apply(to: &settings, stations: [])
        second.volume = 0.7
        #expect(throws: RemoteSettings.Rejected.stale) { try second.apply(to: &settings, stations: []) }
        #expect(settings.volume == 0.25)
        let committed = settings
        var malformed = RemoteSettings(settings)
        malformed.alarms = [Alarm(minute: 75)]
        #expect(throws: (any Error).self) { try malformed.apply(to: &settings, stations: []) }
        malformed.alarms = []
        malformed.stationID = UUID()
        #expect(throws: (any Error).self) { try malformed.apply(to: &settings, stations: []) }
        #expect(settings == committed)
    }
}

extension ClockCoreTests {
    @Test func winterSettingsUpgrade() throws {
        var current = Settings()
        current.alarms = [Alarm()]
        current.holidaySkin = .evergreen
        let old = try JSONEncoder().encode(current)
        var upgraded = try JSONDecoder().decode(Settings.self, from: old)
        #expect(upgraded.winterVisitors == nil)
        upgraded.holidaySkin = .fir3D
        upgraded.winterVisitors = false
        upgraded.snowfall = .heavy
        upgraded.showSeconds = true
        let restored = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(upgraded))
        #expect(restored == upgraded)
        #expect(restored.alarms == current.alarms)
        #expect(restored.holidaySkin?.uses3DScene == true)
    }
}

extension ClockCoreTests {
    @Test func faceSelectionPersists() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(file: directory.appendingPathComponent("settings.json"))
        for face in ClockFace.allCases {
            var settings = Settings()
            settings.clockFace = face
            try store.save(settings)
            let saved = try store.load()
            #expect(saved.clockFace == face)
            #expect(face.analog == [ClockFace.deco, .railway].contains(face))
        }
    }
}
