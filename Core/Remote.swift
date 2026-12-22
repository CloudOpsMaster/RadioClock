import Foundation

struct RemoteRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    enum Invalid: Error { case request }

    static func parse(_ data: Data) throws -> RemoteRequest? {
        guard data.count <= 24_576 else { throw Invalid.request }
        guard let boundary = data.range(of: Data([13, 10, 13, 10])) else {
            if data.count >= 8_192 { throw Invalid.request }
            return nil
        }
        guard boundary.lowerBound < 8_192,
              let head = String(data: data.prefix(boundary.lowerBound), encoding: .ascii) else { throw Invalid.request }
        let lines = head.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard start.count == 3, ["GET", "POST"].contains(start[0]), start[2] == "HTTP/1.1" else { throw Invalid.request }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw Invalid.request }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  value.utf8.allSatisfy({ (32...126).contains($0) }),
                  headers.updateValue(value, forKey: key) == nil else { throw Invalid.request }
        }
        let lengthText = headers["content-length"] ?? "0"
        guard headers["transfer-encoding"] == nil, headers["host"] != nil,
              !lengthText.isEmpty, lengthText.utf8.allSatisfy({ (48...57).contains($0) }),
              let length = Int(lengthText), length <= 16_384,
              start[0] == "POST" || length == 0 else { throw Invalid.request }
        let body = data.suffix(from: boundary.upperBound)
        guard body.count <= length else { throw Invalid.request }
        guard body.count == length else { return nil }
        return RemoteRequest(method: String(start[0]), path: String(start[1]), headers: headers, body: Data(body))
    }
}

struct RemoteAccess {
    struct Session {
        let token = UUID().uuidString
        let csrf = UUID().uuidString
        let expiry: Date
    }

    private(set) var code: String?
    private(set) var expiry: Date?
    private var sessions: [String: Session] = [:]
    private var attempts: [Date] = []

    mutating func issue(now: Date) {
        code = String(format: "%06d", Int.random(in: 0...999_999))
        expiry = now.addingTimeInterval(300)
    }

    mutating func pair(_ supplied: String, now: Date) -> Session? {
        attempts.removeAll { now.timeIntervalSince($0) >= 60 }
        guard attempts.count < 8 else { return nil }
        attempts.append(now)
        guard let expiry = expiry, now < expiry, supplied == code else { return nil }
        code = nil
        self.expiry = nil
        sessions = sessions.filter { $0.value.expiry > now }
        guard sessions.count < 12 else { return nil }
        let session = Session(expiry: now.addingTimeInterval(43_200))
        sessions[session.token] = session
        return session
    }

    func authorize(token: String?, csrf: String?, mutation: Bool, now: Date) -> Session? {
        guard let token = token, let session = sessions[token], now < session.expiry,
              !mutation || csrf == session.csrf else { return nil }
        return session
    }

    mutating func revoke() {
        sessions.removeAll()
        code = nil
        expiry = nil
    }
}

struct RemoteSettings: Codable {
    var revision: UUID
    var brightness: Double
    var volume: Double
    var theme: Theme
    var twentyFourHour: Bool
    var alarms: [Alarm]
    var stationID: UUID?

    init(_ settings: Settings) {
        revision = settings.revision
        brightness = settings.brightness
        volume = settings.volume
        theme = settings.theme
        twentyFourHour = settings.twentyFourHour
        alarms = settings.alarms
        stationID = settings.selected?.id
    }

    enum Rejected: Error { case stale, invalid }

    func apply(to settings: inout Settings, stations: [Station]) throws {
        guard revision == settings.revision else { throw Rejected.stale }
        let selected = stations.first { $0.id == stationID }
        guard (0.05...1).contains(brightness), (0...1).contains(volume), alarms.count <= 48,
              Set(alarms.map(\.id)).count == alarms.count, stationID == nil || selected != nil,
              alarms.allSatisfy({ alarm in
                  alarm.valid && (alarm.stationID == nil || stations.contains { $0.id == alarm.stationID })
              }) else { throw Rejected.invalid }
        settings.brightness = brightness
        settings.volume = volume
        settings.theme = theme
        settings.twentyFourHour = twentyFourHour
        settings.alarms = alarms
        settings.snoozes.removeAll { !alarms.contains($0.alarm) }
        settings.selected = selected
        settings.revision = UUID()
    }
}
