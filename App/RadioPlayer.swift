import AVFoundation
import Combine
import Foundation

@MainActor protocol RadioPlayback: AnyObject {
    var playing: Bool { get }
    func play(_ station: Station)
    func stop()
    func ring(_ station: Station?, backup: Station?, fade: Int, greet: Bool)
    func setVolume(_ volume: Double)
}

@MainActor final class RadioPlayer: NSObject, ObservableObject, RadioPlayback, AVAudioPlayerDelegate {
    static let unavailableMessage = "Stream unavailable. It may be offline or restricted in your region."

    @Published private(set) var playing = false
    @Published private(set) var loading = false
    @Published private(set) var message: String?
    private let player = AVPlayer()
    private let session = AVAudioSession.sharedInstance()
    private var fallback: AVAudioPlayer?
    private var greeting: AVAudioPlayer?
    private var stream: Station?
    private var backupStation: Station?
    private var watcher: Task<Void, Never>?
    private var ramp: Task<Void, Never>?
    private var targetVolume: Float = 0.75
    private var alarmGain: Float = 1
    private var alarmFade: Int?
    private var interrupted = false
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in self?.interruption(type, options: options) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                guard let self = self, reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                if self.alarmFade == nil { self.stop() }
            }
        })
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    func setVolume(_ volume: Double) {
        targetVolume = Float(volume)
        applyVolume()
    }

    func play(_ station: Station) { start(station, fade: nil) }
    func ring(_ station: Station?, backup: Station?, fade: Int, greet: Bool) {
        start(station, backup: backup, fade: fade, greet: greet)
    }

    private func applyVolume() {
        let volume = targetVolume * alarmGain
        player.volume = volume
        greeting?.volume = volume
        fallback?.volume = volume
    }

    private func activate() throws {
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
    }

    private func start(_ station: Station?, backup: Station? = nil, fade: Int?, greet: Bool = false) {
        stop()
        stream = station
        backupStation = backup?.id == station?.id ? nil : backup
        alarmFade = fade
        message = nil
        do { try activate() } catch {
            message = "Audio session unavailable"
            return
        }
        if let fade = fade { fadeIn(seconds: fade) }
        if greet, let url = Bundle.main.url(forResource: "GoodMorning", withExtension: "wav"),
           let intro = try? AVAudioPlayer(contentsOf: url) {
            intro.volume = targetVolume * alarmGain
            intro.delegate = self
            greeting = intro
            if intro.play() {
                playing = true
                if let station { player.replaceCurrentItem(with: AVPlayerItem(url: station.url)) }
                return
            }
            clearGreeting()
        }
        startSource(station)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully _: Bool) {
        greetingEnded(ObjectIdentifier(player))
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error _: Error?) {
        greetingEnded(ObjectIdentifier(player))
    }

    private nonisolated func greetingEnded(_ identifier: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let self, let greeting = self.greeting, ObjectIdentifier(greeting) == identifier else { return }
            self.clearGreeting()
            self.startSource(self.stream)
        }
    }

    private func clearGreeting() {
        greeting?.delegate = nil
        greeting?.stop()
        greeting = nil
    }

    private func startSource(_ station: Station?) {
        if let station = station { watch(station) }
        else if alarmFade != nil { playFallback() }
    }

    private func watch(_ station: Station) {
        loading = true
        watcher = Task { [weak self] in
            guard let self = self else { return }
            var recovery = PlaybackRecovery()
            while !Task.isCancelled {
                self.applyVolume()
                if self.player.currentItem == nil {
                    self.player.replaceCurrentItem(with: AVPlayerItem(url: station.url))
                }
                self.player.play()
                var lastPlayback = ProcessInfo.processInfo.systemUptime
                var stableSince: TimeInterval?
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    let uptime = ProcessInfo.processInfo.systemUptime
                    let audible = self.player.timeControlStatus == .playing
                    self.playing = audible
                    self.loading = !audible
                    if audible {
                        lastPlayback = uptime
                        if stableSince == nil { stableSince = uptime }
                        if let stableSince = stableSince, uptime - stableSince >= 30 { recovery = PlaybackRecovery() }
                    } else {
                        stableSince = nil
                    }
                    if self.player.currentItem?.status == .failed ||
                        AlarmAudio.useFallback(hasStream: true, playing: audible, elapsed: uptime - lastPlayback) { break }
                }
                guard !Task.isCancelled else { return }
                self.player.replaceCurrentItem(with: nil)
                self.playing = false
                if self.alarmFade != nil {
                    if let backup = self.backupStation {
                        self.backupStation = nil
                        self.stream = backup
                        self.message = "Trying \(backup.name)"
                        self.watch(backup)
                    } else {
                        self.playFallback()
                    }
                    return
                }
                guard let delay = recovery.nextDelay() else {
                    self.stop()
                    self.message = Self.unavailableMessage
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func playFallback() {
        loading = false
        guard let url = Bundle.main.url(forResource: "NotificationAlarm", withExtension: "wav"),
              let audio = try? AVAudioPlayer(contentsOf: url) else {
            message = "Alarm sound unavailable"
            return
        }
        fallback = audio
        audio.numberOfLoops = -1
        audio.volume = targetVolume * alarmGain
        playing = audio.play()
        message = playing ? "Spoken alarm" : "Alarm sound unavailable"
    }

    private func fadeIn(seconds: Int) {
        ramp?.cancel()
        alarmGain = seconds > 0 ? 0.25 : 1
        applyVolume()
        guard seconds > 0 else { return }
        ramp = Task { [weak self] in
            guard let self = self else { return }
            let totalSteps = seconds * 4
            var step = 0
            while step < totalSteps {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                guard self.greeting?.isPlaying == true || self.fallback?.isPlaying == true ||
                        self.player.timeControlStatus == .playing else { continue }
                step += 1
                let progress = Float(step) / Float(totalSteps)
                self.alarmGain = 0.25 + 0.75 * progress * progress
                self.applyVolume()
            }
            self.ramp = nil
        }
    }

    func stop() {
        let hadAudio = stream != nil || fallback != nil || alarmFade != nil
        watcher?.cancel()
        watcher = nil
        clearGreeting()
        ramp?.cancel()
        ramp = nil
        player.replaceCurrentItem(with: nil)
        fallback?.stop()
        fallback = nil
        stream = nil
        backupStation = nil
        alarmFade = nil
        alarmGain = 1
        interrupted = false
        playing = false
        loading = false
        message = nil
        if hadAudio { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func interruption(_ type: UInt?, options: UInt) {
        if type == AVAudioSession.InterruptionType.began.rawValue {
            interrupted = stream != nil || alarmFade != nil
            clearGreeting()
            watcher?.cancel()
            ramp?.cancel()
            ramp = nil
            player.pause()
            fallback?.pause()
            playing = false
            loading = false
        } else if type == AVAudioSession.InterruptionType.ended.rawValue, interrupted {
            interrupted = false
            if alarmFade != nil || options & AVAudioSession.InterruptionOptions.shouldResume.rawValue != 0 {
                start(fallback == nil ? stream : nil, backup: backupStation, fade: alarmFade)
            } else {
                stop()
            }
        }
    }
}
