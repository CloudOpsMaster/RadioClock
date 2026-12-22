import Combine
import Foundation
import UIKit

@MainActor final class ClockService: ObservableObject {
    @Published private(set) var now = Date()
    private var ticker: AnyCancellable?
    var onTick: ((Date) -> Void)?

    init() {
        ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.refresh() }
    }

    func refresh() {
        now = Date()
        onTick?(now)
    }
}

@MainActor final class ClockModel: ObservableObject {
    enum Screen { case clock, alarms, stations, settings, pairing }
    struct RemoteState: Encodable {
        let settings: RemoteSettings
        struct StationChoice: Encodable {
            let id: UUID
            let name: String
        }
        let stations: [StationChoice]
        let playing: Bool
        let sleepMinutes: Int
        let ringing: Bool
        let canSnooze: Bool
    }

    @Published private(set) var settings: Settings
    @Published var screen = Screen.clock { didSet { updateIdle() } }
    @Published var controls = true
    @Published var error: String?
    @Published var notice: String?
    @Published private(set) var ringing: AlarmOccurrence? { didSet { updateIdle() } }
    @Published private(set) var results: [Station] = []
    private let seedResults: [Station] = {
        guard let file = Bundle.main.url(forResource: "SeedStations", withExtension: "json"),
              let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([Station].self, from: data)) ?? []
    }()
    @Published private(set) var catalogLoading = false
    @Published private(set) var catalogNote: String?
    let clock = ClockService()
    let player = RadioPlayer()
    let remote = RemoteServer()

    private let store: SettingsPersistence
    private let repository: StationCatalog
    private let scheduler = AlarmScheduler()
    private var foreground = false
    private var visible = false
    private var lastTick = Date()
    private var revealUntil = Date().addingTimeInterval(8)
    private var queue: [AlarmOccurrence] = []
    private var handled: [String: Date] = [:]
    private var lookup: Task<Void, Never>?
    private var saveDisabled = false

    init(store: SettingsPersistence, repository: StationCatalog) {
        self.store = store
        self.repository = repository
        do { settings = try store.load() }
        catch {
            settings = Settings()
            self.error = "Saved data could not be read. Changes are disabled to protect it."
            saveDisabled = true
        }
        player.setVolume(settings.volume)
        clock.onTick = { [weak self] in self?.tick($0) }
        scheduler.onError = { [weak self] in self?.notice = $0 }
        scheduler.onForegroundDelivery = { [weak self] key in self?.notification(key) ?? false }
        remote.read = { [weak self] in self?.remoteState() }
        remote.write = { [weak self] data in
            guard let self = self else { throw RemoteSettings.Rejected.invalid }
            let changes = try JSONDecoder().decode(RemoteSettings.self, from: data)
            var next = self.settings
            try changes.apply(to: &next, stations: self.stations)
            self.rememberAlarmStations(in: &next)
            try self.commit(next)
        }
        remote.command = { [weak self] action, minutes in
            guard let self = self else { throw RemoteSettings.Rejected.invalid }
            try self.perform(action, minutes: minutes)
        }
    }

    convenience init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.init(store: SettingsStore(file: directory.appendingPathComponent("RadioClock/settings.json")),
                  repository: StationRepository(cache: directory.appendingPathComponent("RadioClock/Catalog", isDirectory: true)))
    }

    var stations: [Station] {
        var seen = Set<UUID>()
        return (settings.manual + settings.favorites + [settings.selected].compactMap { $0 } +
                settings.alarmStations + seedResults + results).filter { seen.insert($0.id).inserted }
    }

    var listedStations: [Station] {
        var seen = Set<UUID>()
        return (settings.favorites + settings.manual + seedResults + results).filter { seen.insert($0.id).inserted }
    }

    var upcoming: AlarmOccurrence? { AlarmPlan.upcoming(settings, after: clock.now).first }

    var sleepMinutes: Int {
        max(0, Int(ceil((settings.sleepUntil?.timeIntervalSince(clock.now) ?? 0) / 60)))
    }

    func active(_ active: Bool, visible: Bool) {
        self.visible = visible
        guard foreground != active else { updateIdle(); return }
        foreground = active
        lastTick = Date().addingTimeInterval(-2)
        updateIdle()
        if active {
            reveal()
            tick(Date())
            scheduler.reconcile(settings)
        } else {
            remote.update(enabled: settings.remoteEnabled, foreground: false, now: Date())
        }
    }

    func timeChanged() {
        lastTick = Date().addingTimeInterval(-2)
        clock.refresh()
        scheduler.reconcile(settings)
    }

    func reveal() {
        controls = true
        revealUntil = Date().addingTimeInterval(8)
    }

    func navigate(_ destination: Screen) {
        screen = destination
        reveal()
        if destination == .stations {
            if results.isEmpty { search("") }
        }
    }

    func enterClockMode() {
        guard settings.onboarded, ringing == nil else { return }
        navigate(.clock)
        controls = false
    }

    private func updateIdle() {
        let app = UIApplication.shared
        let keepAwake = visible && (ringing != nil || (screen == .clock && settings.onboarded))
        if app.isIdleTimerDisabled != keepAwake { app.isIdleTimerDisabled = keepAwake }
    }

    func askNotifications() async {
        let allowed = await scheduler.requestPermission()
        notice = allowed ? nil : "Notifications are off. Enable Sounds and Alerts for RadioClock in Settings."
        scheduler.reconcile(settings)
    }

    private func commit(_ candidate: Settings) throws {
        var next = candidate
        next.revision = UUID()
        guard !saveDisabled else { throw CocoaError(.fileReadCorruptFile) }
        try store.save(next)
        let previous = settings
        settings = next
        player.setVolume(next.volume)
        if previous.selected?.id != next.selected?.id, ringing == nil, player.playing || player.loading {
            if let station = next.selected { player.play(station) } else { player.stop() }
        }
        if previous.alarms != next.alarms {
            queue.removeAll { !next.alarms.contains($0.alarm) }
        }
        if previous.alarms != next.alarms || previous.snoozes != next.snoozes {
            scheduler.reconcile(next)
        }
        if previous.remoteEnabled != next.remoteEnabled {
            remote.update(enabled: next.remoteEnabled, foreground: foreground, now: Date())
        }
        updateIdle()
    }

    func edit(_ changes: (inout Settings) -> Void) {
        var next = settings
        changes(&next)
        do { try commit(next) }
        catch { self.error = "Changes could not be saved." }
    }

    @discardableResult
    func saveAlarm(_ alarm: Alarm, replacing original: Alarm? = nil) -> Bool {
        guard alarm.valid else { return false }
        if let original = original, settings.alarms.first(where: { $0.id == original.id }) != original {
            error = "This alarm changed. Close the editor and open it again."
            return false
        }
        guard settings.alarms.contains(where: { $0.id == alarm.id }) || settings.alarms.count < 48 else {
            error = "The alarm limit is 48."
            return false
        }
        var next = settings
        do {
            if let index = next.alarms.firstIndex(where: { $0.id == alarm.id }) { next.alarms[index] = alarm }
            else if next.alarms.count < 48 { next.alarms.append(alarm) }
            next.snoozes.removeAll { $0.alarm.id == alarm.id }
            rememberAlarmStations(in: &next)
            try commit(next)
            return true
        } catch {
            self.error = "Alarm could not be saved."
            return false
        }
    }

    func removeAlarm(_ id: UUID) {
        edit { next in
            next.alarms.removeAll { $0.id == id }
            next.snoozes.removeAll { $0.alarm.id == id }
            rememberAlarmStations(in: &next)
        }
    }

    private func rememberAlarmStations(in settings: inout Settings) {
        let ids = Set(settings.alarms.compactMap(\.stationID) + settings.snoozes.compactMap(\.alarm.stationID))
        settings.alarmStations = stations.filter { ids.contains($0.id) }
    }

    func toggleFavorite(_ station: Station) {
        edit { next in
            if next.favorites.contains(where: { $0.id == station.id }) { next.favorites.removeAll { $0.id == station.id } }
            else { next.favorites.append(station) }
        }
    }

    func addManual(name: String, address: String) -> Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 80,
              let url = Station.streamURL(address.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            error = "Enter a name and a valid HTTPS stream URL."
            return false
        }
        var next = settings
        next.manual.append(Station(id: UUID(), name: title, url: url, tags: "Manual stream"))
        do { try commit(next); return true }
        catch { self.error = "Station could not be saved."; return false }
    }

    func select(_ station: Station) { edit { $0.selected = station } }

    var magicBoston: Station? {
        seedResults.first { $0.name == "MAGIC 106.7 Boston" }
    }

    func toggleMagicBoston() {
        guard ringing == nil, let station = magicBoston else { return }
        if settings.selected?.id == station.id {
            togglePlayback()
            return
        }
        let wasPlaying = player.playing || player.loading
        select(station)
        if settings.selected?.id == station.id && !wasPlaying {
            player.play(station)
        }
    }

    func togglePlayback() {
        guard ringing == nil else { return }
        if player.playing || player.loading { player.stop() }
        else if let station = settings.selected { player.play(station) }
        else { navigate(.stations) }
    }

    func sleep(_ minutes: Int) { edit { $0.sleepUntil = minutes > 0 ? Date().addingTimeInterval(Double(minutes * 60)) : nil } }

    func testAlarm() {
        guard ringing == nil else { return }
        var alarm = Alarm()
        alarm.fade = 3
        alarm.stationID = settings.selected?.id
        begin(AlarmOccurrence(alarm: alarm, date: Date(), isSnooze: false), previewGreeting: true)
    }

    @discardableResult
    func dismissAlarm(snooze: Bool) -> Bool {
        guard let occurrence = ringing else { return false }
        if snooze {
            let alarm = occurrence.alarm
            guard settings.alarms.contains(alarm) else {
                error = "Save an alarm before using snooze."
                return false
            }
            var next = settings
            next.snoozes.removeAll { $0.alarm.id == alarm.id }
            next.snoozes.append(Snooze(alarm: alarm, from: Date()))
            do { try commit(next) }
            catch { self.error = "Snooze could not be saved."; return false }
        }
        player.stop()
        ringing = nil
        if !queue.isEmpty { begin(queue.removeFirst()) }
        else { navigate(.clock) }
        return true
    }

    private func begin(_ occurrence: AlarmOccurrence, previewGreeting: Bool = false) {
        handled[occurrence.key] = Date()
        if ringing != nil {
            queue.append(occurrence)
            return
        }
        ringing = occurrence
        let backup = seedResults.first { $0.name == "WBUR 90.9 Boston" }
        let station = stations.first { $0.id == occurrence.alarm.stationID } ?? settings.selected ?? backup
        player.ring(station, backup: backup, fade: occurrence.alarm.fade,
                    greet: previewGreeting || (occurrence.isMorning && !occurrence.isSnooze))
    }

    private func tick(_ now: Date) {
        remote.update(enabled: settings.remoteEnabled, foreground: foreground, now: now)
        if let deadline = settings.sleepUntil, now >= deadline {
            if ringing == nil { player.stop() }
            edit { $0.sleepUntil = nil }
        }
        guard foreground else { return }
        updateIdle()
        if controls, now >= revealUntil, screen == .clock { controls = false }
        let from = max(now.addingTimeInterval(-60), min(lastTick, now.addingTimeInterval(-2)))
        lastTick = now
        handled = handled.filter { now.timeIntervalSince($0.value) < 3600 }
        var fired = false
        for occurrence in AlarmPlan.upcoming(settings, after: from) where occurrence.date <= now {
            if handled[occurrence.key] == nil {
                begin(occurrence)
                fired = true
            }
        }
        let expired = now.addingTimeInterval(-5)
        if settings.snoozes.contains(where: { $0.due <= expired }) {
            edit { $0.snoozes.removeAll { $0.due <= expired } }
        }
        if fired || now.timeIntervalSince(from) > 30 { scheduler.reconcile(settings) }
    }

    private func notification(_ key: String) -> Bool {
        guard foreground else { return false }
        if handled[key] != nil {
            return ringing?.key != key || player.playing || player.loading
        }
        let now = Date()
        let occurrence = AlarmPlan.upcoming(settings, after: now.addingTimeInterval(-60))
            .first { $0.key == key && $0.date <= now.addingTimeInterval(1) }
        guard let occurrence = occurrence else { return false }
        begin(occurrence)
        scheduler.reconcile(settings)
        return ringing?.key != key || player.playing || player.loading
    }

    func search(_ name: String) {
        lookup?.cancel()
        catalogLoading = true
        catalogNote = nil
        let query = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        lookup = Task {
            do {
                if !query.isEmpty { try await Task.sleep(nanoseconds: 300_000_000) }
                let matches = try await repository.search(query, limit: 100)
                guard !Task.isCancelled else { return }
                results = matches
                catalogNote = matches.isEmpty ? "No HTTPS stations found." : nil
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                catalogNote = "Directory unavailable. Favorites and manual streams are still available."
            }
            catalogLoading = false
        }
    }

    private func remoteState() -> Data? {
        let choices = stations.map { RemoteState.StationChoice(id: $0.id, name: $0.name) }
        let canSnooze = ringing.map { settings.alarms.contains($0.alarm) } ?? false
        return try? JSONEncoder().encode(RemoteState(settings: RemoteSettings(settings), stations: choices,
                                                     playing: player.playing || player.loading, sleepMinutes: sleepMinutes,
                                                     ringing: ringing != nil, canSnooze: canSnooze))
    }

    private func perform(_ action: String, minutes: Int?) throws {
        switch action {
        case "play":
            guard minutes == nil, ringing == nil, let station = settings.selected else { throw RemoteSettings.Rejected.invalid }
            player.play(station)
        case "stop":
            guard minutes == nil, ringing == nil else { throw RemoteSettings.Rejected.invalid }
            player.stop()
        case "stop-alarm", "snooze-alarm":
            guard minutes == nil, let occurrence = ringing else { throw RemoteSettings.Rejected.invalid }
            let shouldSnooze = action == "snooze-alarm"
            guard !shouldSnooze || settings.alarms.contains(occurrence.alarm) else {
                throw RemoteSettings.Rejected.invalid
            }
            guard dismissAlarm(snooze: shouldSnooze) else { throw CocoaError(.fileWriteUnknown) }
        case "sleep":
            guard let minutes = minutes, (0...180).contains(minutes) else { throw RemoteSettings.Rejected.invalid }
            var next = settings
            next.sleepUntil = minutes == 0 ? nil : Date().addingTimeInterval(Double(minutes * 60))
            try commit(next)
        default: throw RemoteSettings.Rejected.invalid
        }
    }
}
