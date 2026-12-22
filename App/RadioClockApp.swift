import SceneKit
import CoreImage.CIFilterBuiltins
import LocalAuthentication
import SwiftUI
import UIKit

@main @MainActor struct RadioClockApp: App {
    @StateObject private var model = ClockModel()

    var body: some Scene {
        WindowGroup {
            RootView(model: model, clock: model.clock, player: model.player, remote: model.remote)
                .preferredColorScheme(.dark)
        }
    }
}

private struct Palette: Decodable {
    let background: String
    let surface: String
    let text: String
    let muted: String
    let themes: [String: String]

    static let current: Palette = {
        if let url = Bundle.main.url(forResource: "tokens", withExtension: "json"),
           let data = try? Data(contentsOf: url), let tokens = try? JSONDecoder().decode(Palette.self, from: data) { return tokens }
        return Palette(background: "#080d12", surface: "#14282c", text: "#e9f2f1", muted: "#829b9c",
                       themes: ["teal": "#82e9d5", "amber": "#ffbf69", "red": "#ff6868"])
    }()

    static func color(_ hex: String) -> Color {
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0xffffff
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

@MainActor private struct RootView: View {
    @ObservedObject var model: ClockModel
    @ObservedObject var clock: ClockService
    @ObservedObject var player: RadioPlayer
    @ObservedObject var remote: RemoteServer
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var region = ""
    @State private var query = ""
    @State private var manual = false
    @State private var alarm: AlarmDraft?
    @State private var weather: ClockWeather?
    @State private var weatherID: Int?
    @State private var weatherEditor = false
    @State private var guidedAccess = UIAccessibility.isGuidedAccessEnabled
    @State private var authentication: LAContext?
    @State private var clockAccessGranted = false
    private let weatherService = WeatherService()

    private struct AlarmDraft: Identifiable {
        let alarm: Alarm
        let original: Alarm?
        var id: UUID { alarm.id }

        init(_ original: Alarm? = nil) {
            self.original = original
            alarm = original ?? Alarm()
        }
    }
    @State private var manualName = ""
    @State private var manualURL = ""

    private let palette = Palette.current
    private var accent: Color { Palette.color(palette.themes[model.settings.theme.rawValue] ?? "#82e9d5") }
    private var holidaySkin: HolidaySkin { model.settings.holidaySkin ?? .evergreen }
    private var muted: Color { Palette.color(palette.muted) }
    private var surface: Color { Palette.color(palette.surface) }
    private var protectedClock: Bool { model.settings.protectedClock == true }
    private var showsClockControls: Bool {
        model.controls && !guidedAccess && (!protectedClock || clockAccessGranted)
    }
    private var isWinterSeason: Bool {
        let month = Calendar.autoupdatingCurrent.component(.month, from: clock.now)
        return (model.settings.weatherPlace?.latitude ?? 0) < 0
            ? (6...8).contains(month) : month == 12 || month < 3
    }

    var body: some View {
        ZStack {
            Palette.color(palette.background).ignoresSafeArea()
            if let ringing = model.ringing {
                ringingView(ringing)
            } else if !model.settings.onboarded {
                onboarding
            } else {
                switch model.screen {
                case .clock: clockView
                case .alarms: page("Alarms") { alarmsView }
                case .stations: page("Stations") { stationsView }
                case .settings: page("Settings") { settingsView }
                case .pairing: page("Pair your phone", back: .settings) { pairingView }
                }
            }
        }
        .foregroundColor(Palette.color(palette.text))
        .background {
            ClockModeGesture(
                shouldBegin: { fingers in
                    model.settings.onboarded && !guidedAccess && model.ringing == nil &&
                    model.error == nil && alarm == nil && !manual && !weatherEditor &&
                    (fingers == 2 || model.screen == .clock)
                },
                enter: {
                    lockClockControls()
                    model.enterClockMode()
                }
            )
        }
        .accentColor(accent)
        .statusBarHidden(model.screen == .clock && model.settings.onboarded)
        .onAppear { model.active(phase == .active, visible: phase != .background) }
        .onChange(of: phase) {
            if $0 == .background { lockClockControls() }
            model.active($0 == .active, visible: $0 != .background)
        }
        .onChange(of: model.screen) { _ in lockClockControls() }
        .onChange(of: model.controls) { if !$0 { clockAccessGranted = false } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in model.timeChanged() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in model.timeChanged() }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.guidedAccessStatusDidChangeNotification)) { _ in
            guidedAccess = UIAccessibility.isGuidedAccessEnabled
            if guidedAccess { model.navigate(.clock) } else { model.reveal() }
        }
        .alert("RadioClock", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .sheet(item: $alarm) { draft in
            AlarmEditor(draft: draft.alarm, stations: model.stations, twentyFourHour: model.settings.twentyFourHour,
                        error: $model.error) {
                if model.saveAlarm($0, replacing: draft.original) { alarm = nil }
            }
        }
        .sheet(isPresented: $manual) { manualEditor }
        .sheet(isPresented: $weatherEditor) {
            WeatherCityPicker(service: weatherService) { place in
                model.edit { $0.weatherPlace = place }
                weatherEditor = false
            }
        }
        .task(id: model.settings.weatherPlace) {
            weather = nil
            weatherID = nil
            guard let place = model.settings.weatherPlace else { return }
            while !Task.isCancelled {
                let latest = try? await weatherService.current(at: place)
                guard !Task.isCancelled else { return }
                weather = latest
                weatherID = place.id
                try? await Task.sleep(nanoseconds: (latest == nil ? 120 : 900) * 1_000_000_000)
            }
        }
    }

    private func icon(_ name: String) -> Image { Image(name).renderingMode(.template) }

    private func lockClockControls() {
        authentication?.invalidate()
        authentication = nil
        clockAccessGranted = false
    }

    private func showClockControls() {
        guard !guidedAccess else { return }
        guard protectedClock, !clockAccessGranted else {
            model.reveal()
            return
        }
        guard authentication == nil else { return }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            model.error = "Set an iPhone passcode to unlock the clock controls."
            return
        }
        authentication = context
        Task { @MainActor in
            let authorized = (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                               localizedReason: "Unlock RadioClock controls")) == true
            guard authentication === context else { return }
            authentication = nil
            if authorized, model.screen == .clock, model.ringing == nil {
                clockAccessGranted = true
                model.reveal()
            }
        }
    }

    private func iconButton(_ name: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(name).frame(width: 44, height: 44) }
            .accessibilityLabel(title)
    }

    private func page<Content: View>(_ title: String, back: ClockModel.Screen = .clock,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack {
                iconButton("back", back == .clock ? "Back to clock" : "Back to settings") { model.navigate(back) }
                Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16, content: content)
                    .frame(maxWidth: 680).padding(16).frame(maxWidth: .infinity)
            }
        }
    }

    @GestureState private var dimDelta = 0.0
    private var intensity: Double {
        min(1, max(0.05, model.settings.brightness + dimDelta))
    }

    private var dimGesture: some Gesture {
        DragGesture(minimumDistance: 16)
            .updating($dimDelta) { change, delta, _ in
                guard !protectedClock || clockAccessGranted, !guidedAccess,
                      abs(change.translation.height) > abs(change.translation.width) else { return }
                delta = -Double(change.translation.height) / 300
            }
            .onEnded { change in
                guard !protectedClock || clockAccessGranted, !guidedAccess,
                      abs(change.translation.height) > abs(change.translation.width) else { return }
                model.edit { $0.brightness = min(1, max(0.05, $0.brightness - Double(change.translation.height) / 300)) }
            }
    }

    private var clockView: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height
            let height = geometry.size.height

            let step = Int(clock.now.timeIntervalSince1970 / 60) % 4
            let winterStyle = model.settings.winterStyle ?? .automatic
            let showSnow = winterStyle.isVisible(inWinter: isWinterSeason)
            let showTree = (model.settings.treeStyle ?? winterStyle).isVisible(inWinter: isWinterSeason)
            let fir = showTree && !holidaySkin.uses3DScene
            let inset = wide && showTree ? geometry.size.width * 0.235 : 0
            let dim = faceSize(geometry.size, wide: wide, inset: inset)
            VStack(spacing: wide ? 6 : 12) {
                Spacer(minLength: 0)
                if fir && !wide {
                    winterFir.frame(height: height * (showsClockControls ? 0.32 : 0.43))
                }
                HStack(spacing: 8) {
                VStack(spacing: wide ? 2 : 10) {
                    Text(clock.now.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()).uppercased())
                        .font(.system(size: wide ? 17 : 21, weight: .semibold))
                        .tracking(wide ? 1 : 1.6).foregroundColor(accent)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    clockDigits(time(clock.now, twentyFour: model.settings.twentyFourHour), size: dim)
                    if model.settings.showSeconds == true && model.settings.clockFace?.analog != true {
                        secondsStrip
                    }
                    if !wide || !showsClockControls {
                        weatherReadout(wide: wide, showAttribution: showsClockControls)
                    }
                }
                .frame(maxWidth: .infinity)
                .opacity(intensity)
                }
                .padding(.trailing, inset)
                .offset(x: reduceMotion ? 0 : CGFloat(step % 2) * 2, y: reduceMotion ? 0 : CGFloat(step / 2) * 2)
                Spacer(minLength: 0)
                if showsClockControls {
                    VStack(spacing: 2) {
                        Button { model.reveal(); model.togglePlayback() } label: {
                            Label(model.settings.selected?.name ?? "Choose a station", image: player.playing || player.loading ? "pause" : "play")
                                .lineLimit(1).frame(minHeight: 44)
                        }
                        if let message = player.message { Text(message).font(.caption).foregroundColor(muted) }
                        else if player.loading { Text("Connecting…").font(.caption).foregroundColor(muted) }
                        alarmSummary
                    }
                    navigation.background(Color.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 14))
                } else {
                    VStack(spacing: 4) {
                        if protectedClock && !guidedAccess {
                            Label("Tap to unlock controls", systemImage: "lock")
                        }
                        alarmSummary
                        if let station = model.settings.selected {
                            Text("\(station.name) • \(player.playing ? "Live" : "Ready")").lineLimit(1)
                        }
                    }
                    .font(.caption).foregroundColor(muted)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(Color.black.opacity(0.62), in: Capsule())
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RadialGradient(colors: [accent.opacity(0.09 * intensity), .clear],
                               center: .center, startRadius: 0, endRadius: geometry.size.width * 0.62)
                if showSnow || showTree {
                    ZStack {
                        if holidaySkin == .evergreen || holidaySkin.uses3DScene {
                            Image("WinterValley").resizable().scaledToFill()
                                .frame(width: geometry.size.width, height: height).clipped()
                            if !reduceMotion && model.settings.winterVisitors != false && !showsClockControls {
                                ForestVisitors()
                            }
                        } else if holidaySkin != .classic {
                            HolidayBackdrop(skin: holidaySkin)
                        }
                        if fir && wide {
                            winterFir
                                .frame(width: geometry.size.width * 0.32, height: height * 0.92)
                                .position(x: geometry.size.width * 0.854, y: height * 0.5)
                        }
                        if showTree && holidaySkin.uses3DScene {
                            HolidaySculpture(skin: holidaySkin, wide: wide)
                                .id(holidaySkin)
                        }
                        if showSnow {
                            WinterSnow(density: model.settings.snowfall ?? .gentle, frozen: reduceMotion)
                        }
                    }
                    .opacity(intensity)
                    .clipped()
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dimGesture)
            .onTapGesture { showClockControls() }
            .accessibilityAction(named: Text("Show clock controls")) { showClockControls() }
        }
    }

    private func faceSize(_ bounds: CGSize, wide: Bool, inset: CGFloat) -> CGFloat {
        guard wide else { return min(bounds.width * 0.345, bounds.height * 0.43) }
        let analog = model.settings.clockFace?.analog == true
        let seconds: CGFloat = model.settings.showSeconds == true && !analog ? 20 : 0
        let weather: CGFloat = model.settings.weatherPlace != nil && !showsClockControls ? 52 : 0
        let available = bounds.height - (showsClockControls ? 180 : 100) - seconds - weather
        let width = bounds.width - inset - 24
        let aspect: CGFloat = analog ? 1.35 : (model.settings.twentyFourHour ? 2.7 : 3.08)
        return min(width / aspect, max(70, available) / (analog ? 1.35 : 1))
    }

    private var winterFir: some View {
        Image("WinterTree").resizable().interpolation(.high).scaledToFit()
            .opacity(min(1, intensity * 1.42)).accessibilityHidden(true)
    }

    private var secondsStrip: some View {
        let second = Calendar.current.component(.second, from: clock.now)
        return HStack(spacing: 9) {
            ProgressView(value: Double(second), total: 60).tint(accent)
                .frame(maxWidth: 128)
            Text(String(format: "%02d", second)).font(.system(.caption, design: .monospaced).bold())
                .foregroundColor(accent)
        }.accessibilityLabel("Seconds, \(second)")
    }

    @ViewBuilder private func clockDigits(_ value: String, size: CGFloat, preview: ClockFace? = nil) -> some View {
        let face = preview ?? model.settings.clockFace ?? .flip
        let display = Text(value).lineLimit(1).minimumScaleFactor(0.35)
            .foregroundColor(accent)
            .accessibilityLabel("Time, \(value)")
        switch face {
        case .deco:
            DecoClock(date: clock.now, seconds: model.settings.showSeconds ?? true)
                .frame(width: size * 1.35, height: size * 1.35)
                .accessibilityLabel("Time, \(value)")
        case .vector, .matrix, .nixie, .prism:
            DigitalArtwork(value: value, face: face, tint: accent)
                .frame(maxWidth: size * 2.7, minHeight: size, maxHeight: size)
                .accessibilityLabel("Time, \(value)")
        case .flip:
            HStack(spacing: size * 0.045) {
                ForEach(Array(value.enumerated()), id: \.offset) { _, character in
                    if character.isNumber {
                        Text(String(character))
                            .font(.system(size: size * 0.94, weight: .bold, design: .rounded))
                            .minimumScaleFactor(0.45).lineLimit(1)
                            .frame(maxWidth: size * 0.59, minHeight: size, maxHeight: size)
                            .foregroundColor(accent)
                            .background(LinearGradient(colors: [surface, accent.opacity(0.23), surface],
                                                       startPoint: .top, endPoint: .bottom))
                            .clipShape(RoundedRectangle(cornerRadius: size * 0.09))
                            .overlay(RoundedRectangle(cornerRadius: size * 0.09)
                                .stroke(accent.opacity(0.28), lineWidth: 0.8))
                            .overlay(Rectangle().fill(Color.black.opacity(0.76)).frame(height: max(1, size * 0.012)))
                    } else if character == ":" {
                        Text(":").font(.system(size: size * 0.54, weight: .bold)).foregroundColor(accent)
                    }
                }
                if !model.settings.twentyFourHour {
                    Text(String(value.suffix(2))).font(.system(size: size * 0.14, weight: .bold)).foregroundColor(accent)
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel("Time, \(value)")
        case .railway:
            RailwayDial(date: clock.now, tint: accent, seconds: model.settings.showSeconds ?? true)
                .frame(width: size * 1.35, height: size * 1.35)
                .accessibilityLabel("Time, \(value)")
        case .minimal:
            display.font(.system(size: size, weight: .thin, design: .monospaced))
        case .studio:
            display.font(.system(size: size * 0.92, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .padding(.horizontal, 8)
                .background(RoundedRectangle(cornerRadius: 18).fill(surface))
        case .classic:
            display.font(.system(size: size, weight: .medium, design: .serif))
                .monospacedDigit()
        case .neon:
            display.font(.system(size: size, weight: .semibold, design: .monospaced))
                .shadow(color: accent.opacity(0.8), radius: 9)
        }
    }

    @ViewBuilder private func weatherReadout(wide: Bool, showAttribution: Bool) -> some View {
        if let place = model.settings.weatherPlace {
            VStack(spacing: 3) {
                if weatherID == place.id, let weather {
                    let condition = weather.condition
                    HStack(spacing: 10) {
                        Label("\(Int(weather.temperature.rounded()))°C", systemImage: condition.icon)
                            .accessibilityLabel("\(condition.name), \(Int(weather.temperature.rounded())) degrees Celsius")
                        Label("\(Int(weather.wind.rounded())) km/h", systemImage: "wind")
                            .accessibilityLabel("Wind \(Int(weather.wind.rounded())) kilometers per hour")
                    }
                    .font(.system(size: wide ? 19 : 26, weight: .semibold, design: .rounded))
                    .foregroundColor(accent)
                    Text("\(place.name) · \(condition.name)").foregroundColor(Palette.color(palette.text))
                } else {
                    Text(weatherID == nil ? "Loading weather for \(place.name)…" : "Weather unavailable · \(place.name)")
                        .foregroundColor(muted)
                }
                if showAttribution {
                    Link("Open-Meteo · CC BY 4.0", destination: URL(string: "https://open-meteo.com/en/terms")!)
                        .font(.caption2)
                }
            }
            .font(.system(size: wide ? 15 : 18, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
    }

    private var alarmSummary: some View {
        Group {
            if let next = model.upcoming {
                Text("Next alarm \(time(next.date, twentyFour: model.settings.twentyFourHour))").font(.caption).foregroundColor(muted)
            } else { Text("No alarms set").font(.caption).foregroundColor(muted) }
        }
    }

    private var navigation: some View {
        HStack(spacing: 0) {
            navigationButton(.clock, "clock", "Clock")
            navigationButton(.stations, "radio", "Stations")
            navigationButton(.alarms, "alarm", "Alarms")
            navigationButton(.settings, "settings", "Settings")
        }
    }

    private func navigationButton(_ screen: ClockModel.Screen, _ image: String, _ title: String) -> some View {
        Button { model.navigate(screen) } label: {
            VStack(spacing: 0) {
                icon(image).resizable().scaledToFit().frame(width: 22, height: 22)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityLabel(title)
    }

    private var onboarding: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Welcome to RadioClock").font(.largeTitle.bold()).foregroundColor(accent)
                Text("Keep RadioClock open and the iPhone unlocked for radio alarms. Connect a charger when using it overnight.")
                Text("When the iPhone is locked or the app is suspended or closed, the alarm uses a local notification. Allow alerts and sounds. Silent mode and Focus can silence it.")
                Button("Allow notifications") { Task { await model.askNotifications() } }.frame(minHeight: 44)
                if let notice = model.notice { Text(notice).font(.footnote) }
                Button("Test alarm sound") { model.testAlarm() }.frame(minHeight: 44)
                Button("Get started") { model.edit { $0.onboarded = true }; model.navigate(.clock) }
                    .buttonStyle(.borderedProminent).frame(minHeight: 44)
            }
            .padding(24).frame(maxWidth: 600).frame(maxWidth: .infinity)
        }
    }

    private func ringingView(_ occurrence: AlarmOccurrence) -> some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            ScrollView {
                VStack(spacing: landscape ? 8 : 16) {
                    Image(systemName: occurrence.isMorning ? "sun.horizon.fill" : "bell.fill")
                        .font(.system(size: landscape ? 22 : 32, weight: .medium))
                        .foregroundColor(accent)
                        .accessibilityHidden(true)
                    Text(occurrence.isMorning ? "Good morning" : "Alarm")
                        .font(.headline)
                    Text(time(clock.now, twentyFour: model.settings.twentyFourHour))
                        .font(.system(size: landscape ? 52 : 66, weight: .light, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                    Text(player.message ?? (player.loading ? "Connecting to radio…" : model.stations.first { $0.id == occurrence.alarm.stationID }?.name ?? "Local alarm"))
                        .font(.subheadline)
                        .foregroundColor(muted)
                        .multilineTextAlignment(.center)
                    VStack(spacing: 8) {
                        if model.settings.alarms.contains(occurrence.alarm) {
                            Button { model.dismissAlarm(snooze: true) } label: {
                                Label("Snooze for \(occurrence.alarm.snooze) min", systemImage: "zzz")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(accent)
                            .foregroundColor(.black)
                        }
                        Button { model.dismissAlarm(snooze: false) } label: {
                            Label("Stop alarm", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: 300)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .background {
                RadialGradient(colors: [accent.opacity(0.22), .clear],
                               center: .top, startRadius: 8, endRadius: 360)
                    .ignoresSafeArea()
            }
        }
    }

    private var alarmsView: some View {
        Group {
            if let notice = model.notice { Text(notice).font(.footnote) }
            ForEach(model.settings.alarms) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(alarmTime(entry, twentyFour: model.settings.twentyFourHour),
                           isOn: Binding(get: { model.settings.alarms.first { $0.id == entry.id }?.enabled ?? false },
                                         set: { enabled in var copy = entry; copy.enabled = enabled; model.saveAlarm(copy, replacing: entry) }))
                        .font(.title3).frame(minHeight: 44)
                    Text(repeatLabel(entry)).foregroundColor(muted)
                    Text(model.stations.first { $0.id == entry.stationID }?.name ?? "Current station or WBUR").foregroundColor(muted)
                    HStack {
                        Button("Edit") { alarm = AlarmDraft(entry) }.frame(minHeight: 44)
                        Spacer()
                        Button("Delete", role: .destructive) { model.removeAlarm(entry.id) }.frame(minHeight: 44)
                    }
                }
                .padding(12).background(surface).cornerRadius(12)
            }
            Button { alarm = AlarmDraft() } label: { Label("Add alarm", image: "plus") }
                .frame(minHeight: 44).disabled(model.settings.alarms.count >= 48)
        }
    }

    private var stationsView: some View {
        Group {
            HStack {
                icon("search")
                TextField("Search stations", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onChange(of: query) { model.search($0) }
            }
            .padding(.horizontal, 12).frame(minHeight: 44).background(surface).cornerRadius(12)
            Picker("Country", selection: $region) {
                Text("All").tag("")
                Text("🇺🇦 Україна").tag("UA")
                Text("🇲🇩 Moldova").tag("MD")
            }.pickerStyle(.segmented)
            if region.isEmpty, query.isEmpty, let magic = model.magicBoston {
                let isPlaying = model.settings.selected?.id == magic.id && (player.playing || player.loading)
                Button { model.toggleMagicBoston() } label: {
                    Label(isPlaying ? "Stop MAGIC 106.7 Boston" : "Play MAGIC 106.7 Boston",
                          systemImage: isPlaying ? "stop.fill" : "play.circle.fill")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                if model.settings.selected?.id == magic.id, let message = player.message {
                    Text(message).font(.footnote).foregroundColor(muted)
                    if message == RadioPlayer.unavailableMessage {
                        Text("Audacy restricts this stream outside the US. If you have a US VPN, connect on this iPhone and retry.")
                            .font(.footnote).foregroundColor(muted)
                    }
                }
                Link("Open MAGIC 106.7 on Audacy", destination: URL(string: "https://www.audacy.com/magic1067")!)
                    .frame(minHeight: 44)
            }
            Button("Add HTTPS stream") { manual = true }.frame(minHeight: 44)
            if player.loading { ProgressView("Connecting to stream") }
            if model.settings.selected?.id != model.magicBoston?.id, let message = player.message {
                Text(message).font(.footnote)
            }
            if model.catalogLoading { ProgressView("Searching Radio Browser") }
            if let note = model.catalogNote { Text(note).font(.footnote).foregroundColor(muted) }
            if region.isEmpty, query.isEmpty, !model.settings.favorites.isEmpty {
                Text("Favorites").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(model.settings.favorites) { stationRow($0) }
            }
            let shown = model.listedStations.filter {
                (region.isEmpty || $0.tags.hasPrefix(region + " •")) &&
                (query.isEmpty ? (!region.isEmpty || !model.settings.favorites.contains($0)) :
                    $0.name.localizedCaseInsensitiveContains(query) || $0.tags.localizedCaseInsensitiveContains(query))
            }
            ForEach(shown) { stationRow($0) }
        }
        .onAppear { if !query.isEmpty { model.search(query) } }
    }

    private func stationRow(_ station: Station) -> some View {
        HStack(spacing: 8) {
            Text(station.name.prefix(2).uppercased())
                .font(.caption.monospaced()).foregroundColor(accent).frame(width: 32, height: 32)
                .background(surface).cornerRadius(8).accessibilityHidden(true)
            Button { model.select(station) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(station.name).lineLimit(2)
                    if !station.tags.isEmpty { Text(station.tags).font(.caption).lineLimit(1).foregroundColor(muted) }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }.accessibilityHint("Selects this station")
            if model.settings.selected?.id == station.id {
                iconButton(player.playing || player.loading ? "pause" : "play", player.playing || player.loading ? "Stop playback" : "Play station") {
                    model.togglePlayback()
                }
            }
            let favorite = model.settings.favorites.contains { $0.id == station.id }
            iconButton(favorite ? "heart" : "plus", favorite ? "Remove favorite" : "Add favorite") { model.toggleFavorite(station) }
        }
    }

    private var manualEditor: some View {
        NavigationView {
            Form {
                TextField("Station name", text: $manualName)
                TextField("HTTPS stream URL", text: $manualURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Enter the direct audio stream address.").font(.footnote)
            }
            .navigationTitle("Add stream")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { manual = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if model.addManual(name: manualName, address: manualURL) {
                            manual = false; manualName = ""; manualURL = ""
                        }
                    }
                }
            }
            .alert("RadioClock", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
                Button("OK", role: .cancel) { model.error = nil }
            } message: { Text(model.error ?? "") }
        }.navigationViewStyle(.stack)
    }

    private var faceGallery: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Clock face").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 10)], spacing: 10) {
                ForEach(ClockFace.allCases, id: \.self) { face in
                    let selected = face == (model.settings.clockFace ?? .flip)
                    Button { model.edit { $0.clockFace = face } } label: {
                        VStack(spacing: 4) {
                            clockDigits(time(clock.now, twentyFour: model.settings.twentyFourHour),
                                        size: 41, preview: face)
                                .frame(height: 58)
                            HStack(spacing: 5) {
                                if selected { Image(systemName: "checkmark.circle.fill") }
                                Text(face.rawValue.capitalized)
                            }.font(.caption.bold())
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14)
                            .stroke(selected ? accent : muted.opacity(0.28), lineWidth: selected ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(face.rawValue.capitalized)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var settingsView: some View {
        Group {
            faceGallery
            Picker("Holiday skin", selection: Binding(
                get: { holidaySkin },
                set: { skin in
                    model.edit {
                        $0.holidaySkin = skin
                        if skin.uses3DScene { $0.treeStyle = .always }
                    }
                }
            )) {
                ForEach(HolidaySkin.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .frame(minHeight: 44)
            VStack(spacing: 0) {
                winterToggle("Tree and 3D scene", icon: "tree", selection: Binding(
                    get: { model.settings.treeStyle ?? model.settings.winterStyle ?? .automatic },
                    set: { style in model.edit { $0.treeStyle = style } }
                ))
                Divider()
                winterToggle("Snow", icon: "snowflake", selection: Binding(
                    get: { model.settings.winterStyle ?? .automatic },
                    set: { style in
                        model.edit {
                            if $0.treeStyle == nil { $0.treeStyle = $0.winterStyle ?? .automatic }
                            $0.winterStyle = style
                        }
                    }
                ))
            }
            .padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 14).fill(surface))
            Toggle("Forest animals & flying sleigh", isOn: Binding(
                get: { model.settings.winterVisitors ?? true },
                set: { value in model.edit { $0.winterVisitors = value } }
            ))
            Picker("Snowfall", selection: Binding(
                get: { model.settings.snowfall ?? .gentle },
                set: { value in model.edit { $0.snowfall = value } }
            )) {
                ForEach(Snowfall.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }.pickerStyle(.segmented)
            Toggle("Show seconds", isOn: Binding(
                get: { model.settings.showSeconds ?? (model.settings.clockFace?.analog == true) },
                set: { value in model.edit { $0.showSeconds = value } }
            ))
            Picker("Clock color", selection: binding(\.theme)) {
                ForEach(Theme.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }.pickerStyle(.menu)
            Text("Swipe up or down on the unlocked clock to adjust brightness.")
                .font(.footnote).foregroundColor(muted)
            Text("Brightness • \(Int(model.settings.brightness * 100))%")
            Slider(value: binding(\.brightness), in: 0.05...1).accessibilityLabel("Clock brightness")
            Text("App player volume • \(Int(model.settings.volume * 100))%")
            Slider(value: binding(\.volume), in: 0...1).accessibilityLabel("App player volume")
            Toggle("24-hour clock", isOn: binding(\.twentyFourHour))
            Button { weatherEditor = true } label: {
                Label(model.settings.weatherPlace?.name ?? "Choose weather city", systemImage: "cloud.sun")
            }.frame(minHeight: 44)
            Menu("Sleep timer • \(model.sleepMinutes == 0 ? "Off" : "\(model.sleepMinutes) min")") {
                ForEach([0, 15, 30, 45, 60, 90, 120], id: \.self) { minutes in
                    Button(minutes == 0 ? "Off" : "\(minutes) min") { model.sleep(minutes) }
                }
            }.frame(minHeight: 44)
            Button("Wi-Fi remote") { model.navigate(.pairing) }.frame(minHeight: 44)
            Button("Check notification permission") { Task { await model.askNotifications() } }.frame(minHeight: 44)
            if let notice = model.notice { Text(notice).font(.footnote) }
            Button("Test morning alarm") { model.testAlarm() }.frame(minHeight: 44)
            Toggle("Protected clock", isOn: Binding(
                get: { protectedClock },
                set: { enabled in
                    if enabled && !LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
                        model.error = "Set an iPhone passcode before enabling Protected clock."
                        return
                    }
                    lockClockControls()
                    model.edit { $0.protectedClock = enabled }
                }
            ))
            Text("Use Touch ID, Face ID, or the iPhone passcode to show clock controls. The display stays awake while the clock is open.")
                .font(.footnote).foregroundColor(muted)
            Button("Start Guided Access") {
                model.enterClockMode()
                UIAccessibility.requestGuidedAccessSession(enabled: true) { success in
                    if !success {
                        Task { @MainActor in
                            model.error = "Enable Guided Access in iPhone Settings → Accessibility, then open RadioClock and triple-click the Home or side button."
                        }
                    }
                }
            }
            .frame(minHeight: 44)
            Text("For a protected bedside clock, turn on Guided Access in iPhone Settings → Accessibility. Open the clock and triple-click the Home or side button. Set a passcode or enable Touch ID to control who can leave RadioClock.")
                .font(.footnote).foregroundColor(muted)
            Text("To keep iOS clocks and widgets from opening while charging sideways, turn off StandBy in iPhone Settings.")
                .font(.footnote).foregroundColor(muted)
            Link("Apple Guided Access instructions", destination: URL(string: "https://support.apple.com/111795")!)
                .frame(minHeight: 44)
        }
    }

    private func winterToggle(_ title: String, icon: String, selection: Binding<WinterStyle>) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(
                get: { selection.wrappedValue.isVisible(inWinter: isWinterSeason) },
                set: { selection.wrappedValue = $0 ? .always : .off }
            )) {
                Label(title, systemImage: icon)
                    .imageScale(.small)
            }
            Button("\(selection.wrappedValue == .automatic ? "Auto ✓" : "Auto")") {
                selection.wrappedValue = .automatic
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.medium))
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel("Use winter season for \(title)")
        }
        .frame(minHeight: 54)
    }

    private var pairingView: some View {
        Group {
            Toggle("Enable Wi-Fi remote", isOn: binding(\.remoteEnabled))
            Text(remote.status)
            Text("Local HTTP is unencrypted. Use only trusted private Wi-Fi and never port forward. Connect your controller to the same Wi-Fi.")
                .font(.footnote).foregroundColor(muted)
            if let address = remote.address {
                Text(address).font(.body.monospaced()).textSelection(.enabled)
                if let image = qrCode(address) {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFit().padding(8)
                        .frame(width: 144, height: 144).background(Color.white)
                        .accessibilityLabel("QR code for \(address)")
                }
                Button("Generate pairing code") { remote.issue() }.buttonStyle(.borderedProminent).frame(minHeight: 44)
                if let code = remote.code {
                    Text(code).font(.title.monospaced()).foregroundColor(accent)
                    Text("Enter this one-time code within five minutes.").font(.footnote)
                }
                Button("Revoke all sessions", role: .destructive) { remote.revoke() }.frame(minHeight: 44)
            }
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<Settings, Value>) -> Binding<Value> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.edit { $0[keyPath: path] = value } })
    }

    private func qrCode(_ address: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(address.utf8)
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

private struct ClockModeGesture: UIViewRepresentable {
    let shouldBegin: (Int) -> Bool
    let enter: () -> Void

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        return anchor
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.shouldBegin = shouldBegin
        anchor.enter = enter
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.detach()
    }

    final class Anchor: UIView, UIGestureRecognizerDelegate {
        var shouldBegin: ((Int) -> Bool)?
        var enter: (() -> Void)?
        private lazy var gestures = [makeTap(taps: 2, fingers: 1), makeTap(taps: 1, fingers: 2)]

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            if let window {
                for gesture in gestures { window.addGestureRecognizer(gesture) }
            }
        }

        func detach() {
            for gesture in gestures { gesture.view?.removeGestureRecognizer(gesture) }
        }

        private func makeTap(taps: Int, fingers: Int) -> UITapGestureRecognizer {
            let gesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            gesture.numberOfTapsRequired = taps
            gesture.numberOfTouchesRequired = fingers
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            return gesture
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let tap = gestureRecognizer as? UITapGestureRecognizer else { return false }
            return shouldBegin?(tap.numberOfTouchesRequired) == true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func handleTap() {
            DispatchQueue.main.async { [weak self] in self?.enter?() }
        }
    }
}

private struct ClearSculpture: UIViewRepresentable {
    let scene: SCNScene
    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.antialiasingMode = .multisampling2X
        view.scene = scene
        return view
    }
    func updateUIView(_ view: SCNView, context: Context) {}
}

private struct HolidaySculpture: View {
    let skin: HolidaySkin
    let wide: Bool
    @State private var scene: SCNScene?

    var body: some View {
        GeometryReader { bounds in
            if let scene {
                let diameter = min(bounds.size.width * (wide ? 0.46 : 0.93), bounds.size.height * 0.91)
                ClearSculpture(scene: scene)
                    .frame(width: diameter, height: diameter)
                    .position(x: bounds.size.width * (wide ? 0.84 : 0.50),
                              y: bounds.size.height * (wide ? 0.49 : 0.27))
                    .opacity(1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { if scene == nil { scene = makeScene() } }
    }

    private func makeScene() -> SCNScene {
        let scene = SCNScene()
        scene.background.contents = UIColor.clear
        let root = scene.rootNode
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = skin == .fir3D ? 25 : 30
        camera.position = SCNVector3(0, 2.8, 8.8)
        camera.look(at: SCNVector3(0, 1.6, 0))
        root.addChildNode(camera)

        addLight(to: root, type: .ambient, color: UIColor(red: 0.50, green: 0.60, blue: 0.88, alpha: 1),
                 intensity: 620, position: SCNVector3Zero)
        addLight(to: root, type: .omni, color: UIColor(red: 1, green: 0.81, blue: 0.54, alpha: 1),
                 intensity: 1300, position: SCNVector3(-3, 5, 4))
        addLight(to: root, type: .omni, color: .cyan, intensity: 570, position: SCNVector3(3, 4, -3))

        let gold = UIColor(red: 0.94, green: 0.61, blue: 0.23, alpha: 1)
        if skin == .fir3D {
            let snow = SCNSphere(radius: 0.94)
            let drift = add(snow, to: root, at: SCNVector3(0, 0.12, 0), color: .white)
            drift.scale.y = 0.12
            addTree(to: root, at: SCNVector3(0, 0.28, 0), scale: 1, gold: gold)
            return scene
        }
        let globe = skin == .globe3D
        let base = SCNCylinder(radius: globe ? 1.46 : 1.61, height: 0.28)
        base.radialSegmentCount = 40
        add(base, to: root, at: SCNVector3(0, 0.12, 0), color: gold, shine: 0.65)
        add(SCNCylinder(radius: globe ? 1.28 : 1.5, height: 0.12), to: root,
            at: SCNVector3(0, 0.29, 0), color: globe ? .white : .darkGray)
        if globe {
            addTree(to: root, at: SCNVector3(0, 0.30, 0), scale: 0.77, gold: gold)
            let shell = SCNSphere(radius: 1.55)
            shell.segmentCount = 36
            let glass = add(shell, to: root, at: SCNVector3(0, 1.61, 0),
                            color: UIColor(red: 0.47, green: 0.76, blue: 1, alpha: 1), shine: 0.20)
            glass.geometry?.firstMaterial?.transparency = 0.16
            glass.geometry?.firstMaterial?.writesToDepthBuffer = false
            glass.renderingOrder = 10
            for index in 0..<32 {
                let angle = Float(index) * 2.40
                let y = Float((index * 43) % 97) / 97 * 2.45 + 0.39
                let radius = min(1.15, sqrt(max(0, 1.41 * 1.41 - pow(y - 1.61, 2))))
                let snow = SCNSphere(radius: index.isMultiple(of: 4) ? 0.041 : 0.026)
                snow.segmentCount = 8
                add(snow, to: root, at: SCNVector3(cos(angle) * radius, y, sin(angle) * radius), color: .white)
            }
        } else {
            addTree(to: root, at: SCNVector3(-0.10, 0.31, 0.11), scale: 1, gold: gold)
            addTree(to: root, at: SCNVector3(-1.02, 0.30, -0.28), scale: 0.52, gold: gold)
            addTree(to: root, at: SCNVector3(0.92, 0.30, -0.58), scale: 0.64, gold: gold)
            for index in 0..<6 {
                let angle = Float(index) * 1.02
                let color: UIColor = index.isMultiple(of: 2) ? .systemRed : gold
                let box = SCNBox(width: 0.24, height: 0.20, length: 0.23, chamferRadius: 0.018)
                let gift = add(box, to: root, at: SCNVector3(cos(angle) * 1.21, 0.43, sin(angle) * 1.21),
                               color: color, shine: 0.35)
                gift.eulerAngles.y = angle
            }
        }
        return scene
    }

    private func addTree(to root: SCNNode, at position: SCNVector3, scale: Float, gold: UIColor) {
        let tree = SCNNode()
        tree.position = position
        tree.scale = SCNVector3(scale, scale, scale)
        root.addChildNode(tree)
        let greens = [UIColor(red: 0.02, green: 0.25, blue: 0.15, alpha: 1),
                      UIColor(red: 0.04, green: 0.40, blue: 0.23, alpha: 1)]
        for tier in 0..<5 {
            let radius = 0.92 - Double(tier) * 0.132
            let y = 0.45 + Float(tier) * 0.42
            let cone = SCNCone(topRadius: 0.028, bottomRadius: radius, height: 0.92)
            cone.radialSegmentCount = 32
            add(cone, to: tree, at: SCNVector3(0, y, 0), color: greens[tier % greens.count], shine: 0.24)
            if skin == .fir3D {
                for branch in 0..<14 {
                    let a = Float(branch) * 2 * .pi / 14 + Float(tier) * 0.63
                    let reach = Float(radius) * 0.62
                    let twig = SCNCone(topRadius: 0, bottomRadius: radius * 0.235, height: radius * 0.88)
                    twig.radialSegmentCount = 7
                    let node = add(twig, to: tree, at: SCNVector3(sin(a)*reach, y-0.22, cos(a)*reach),
                                   color: greens[(branch+tier)%2])
                    node.eulerAngles = SCNVector3(2.04, a, 0)
                }
            }
            for index in 0..<10 {
                let angle = Double(index) * .pi / 5 + Double(tier) * 0.46
                let bulb = SCNSphere(radius: index.isMultiple(of: 3) ? 0.073 : 0.043)
                bulb.segmentCount = 12
                let color = index.isMultiple(of: 3) ? UIColor.systemRed : gold
                add(bulb, to: tree, at: SCNVector3(cos(angle) * radius * 0.83, Double(y) - 0.30,
                                                  sin(angle) * radius * 0.83), color: color, shine: 0.75)
            }
        }
        let path = UIBezierPath()
        for index in 0..<10 {
            let a = CGFloat(index) * .pi / 5
            let r: CGFloat = index.isMultiple(of: 2) ? 0.24 : 0.11
            let point = CGPoint(x: sin(a)*r, y: cos(a)*r)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.close()
        let star = SCNShape(path: path, extrusionDepth: 0.055)
        star.chamferRadius = 0.012
        add(star, to: tree, at: SCNVector3(0, 2.72, 0), color: gold, shine: 0.75)
        star.firstMaterial?.emission.contents = UIColor(red: 0.6, green: 0.28, blue: 0, alpha: 1)
    }

    @discardableResult
    private func add(_ geometry: SCNGeometry, to root: SCNNode, at position: SCNVector3,
                     color: UIColor, shine: CGFloat = 0) -> SCNNode {
        let material = SCNMaterial()
        material.lightingModel = .blinn
        material.diffuse.contents = color
        material.specular.contents = UIColor(white: shine, alpha: 1)
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        node.position = position
        root.addChildNode(node)
        return node
    }

    private func addLight(to root: SCNNode, type: SCNLight.LightType, color: UIColor,
                          intensity: CGFloat, position: SCNVector3) {
        let node = SCNNode()
        let light = SCNLight()
        light.type = type
        light.color = color
        light.intensity = intensity
        node.light = light
        node.position = position
        root.addChildNode(node)
    }
}

private struct HolidayBackdrop: View {
    let skin: HolidaySkin

    private var colors: [Color] {
        switch skin {
        case .evergreen, .fir3D, .forest3D: return [Color(red: 0.04, green: 0.25, blue: 0.17), .black]
        case .midnight: return [Color(red: 0.29, green: 0.15, blue: 0.06), .black]
        case .aurora, .globe3D: return [Color(red: 0.13, green: 0.15, blue: 0.38), Color(red: 0.01, green: 0.03, blue: 0.09)]
        case .classic: return [.black, .black]
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: colors, startPoint: .topTrailing, endPoint: .bottomLeading)
            Canvas { context, size in
                switch skin {
                case .evergreen, .fir3D: break
                case .midnight:
                    firework(context, size, at: CGPoint(x: 0.81, y: 0.21), scale: 0.24, color: .yellow)
                    firework(context, size, at: CGPoint(x: 0.13, y: 0.36), scale: 0.14, color: .orange)
                case .aurora:
                    for band in 0..<4 {
                        let y = size.height * (0.10 + Double(band) * 0.036)
                        var ribbon = Path()
                        ribbon.move(to: CGPoint(x: 0, y: y + size.height * 0.12))
                        ribbon.addCurve(to: CGPoint(x: size.width, y: y),
                                        control1: CGPoint(x: size.width * 0.34, y: y - size.height * 0.27),
                                        control2: CGPoint(x: size.width * 0.63, y: y + size.height * 0.28))
                        context.stroke(ribbon, with: .linearGradient(
                            Gradient(colors: [.clear, .mint.opacity(0.42), .cyan.opacity(0.23), .purple.opacity(0.36)]),
                            startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)),
                            lineWidth: 12 + Double(band) * 6)
                    }
                case .classic, .forest3D, .globe3D: break
                }
                for index in 0..<36 {
                    let x = size.width * Double((index * 37 + 3) % 101) / 101
                    let y = size.height * Double((index * 61 + 7) % 103) / 103
                    let d = index.isMultiple(of: 7) ? 2.8 : 1.3
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)),
                                 with: .color(.white.opacity(index.isMultiple(of: 7) ? 0.54 : 0.22)))
                }
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func firework(_ context: GraphicsContext, _ size: CGSize, at position: CGPoint,
                          scale: CGFloat, color: Color) {
        let center = CGPoint(x: size.width * position.x, y: size.height * position.y)
        let radius = min(size.width, size.height) * scale
        for index in 0..<28 {
            let angle = Double(index) * 2 * .pi / 28
            let distance = radius * (0.72 + Double(index % 5) * 0.065)
            let direction = CGPoint(x: cos(angle), y: sin(angle))
            let end = CGPoint(x: center.x + direction.x * distance, y: center.y + direction.y * distance)
            var ray = Path()
            ray.move(to: CGPoint(x: center.x + direction.x * radius * 0.37,
                                 y: center.y + direction.y * radius * 0.37))
            ray.addLine(to: end)
            context.stroke(ray, with: .color(color.opacity(0.38)), lineWidth: 1)
            context.fill(Path(ellipseIn: CGRect(x: end.x - 1.5, y: end.y - 1.5, width: 3, height: 3)),
                         with: .color(color.opacity(0.78)))
        }
    }
}

private struct WinterSnow: View {
    let density: Snowfall
    let frozen: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12, paused: frozen)) { timeline in
            Canvas { context, size in
                let elapsed = frozen ? 0 : timeline.date.timeIntervalSinceReferenceDate
                for index in 0..<density.count {
                    let seed = Double(index)
                    let depth = (seed * 0.618).truncatingRemainder(dividingBy: 1)
                    let speed = 9 + 22 * depth
                    let y = (elapsed * speed + seed * 113).truncatingRemainder(dividingBy: size.height + 40) - 20
                    let x = size.width * (seed * 0.373).truncatingRemainder(dividingBy: 1)
                        + sin(elapsed * 0.48 + seed) * (6 + 12 * depth)
                    var layer = context
                    layer.translateBy(x: x, y: y)
                    layer.opacity = 0.18 + depth * 0.54
                    if index.isMultiple(of: 4) {
                        layer.rotate(by: .radians(seed + elapsed * (0.15 + depth * 0.22)))
                        let symbol = Text(Image(systemName: "snowflake"))
                            .font(.system(size: 10 + 10 * depth, weight: .light))
                            .foregroundColor(.white)
                        layer.draw(symbol, at: .zero)
                    } else {
                        let r = 0.65 + depth * 1.6
                        layer.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r)),
                                   with: .color(.white))
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct WeatherCityPicker: View {
    let service: WeatherService
    let select: (WeatherPlace?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var places: [WeatherPlace] = []
    @State private var status = ""

    var body: some View {
        NavigationView {
            List {
                TextField("City name", text: $query)
                    .textInputAutocapitalization(.words)
                ForEach(places) { place in
                    Button { select(place) } label: {
                        VStack(alignment: .leading) {
                            Text(place.name)
                            Text(place.detail).font(.caption).foregroundColor(.secondary)
                        }
                    }.frame(minHeight: 44)
                }
                if !status.isEmpty { Text(status).foregroundColor(.secondary) }
                Button("Turn off weather") { select(nil) }
            }
            .navigationTitle("Weather city")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .task(id: query) {
            places = []
            status = ""
            let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...100).contains(name.count) else { return }
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
                let results = try await service.places(named: name)
                guard !Task.isCancelled else { return }
                places = results
                status = results.isEmpty ? "No matching cities" : ""
            } catch {
                if !Task.isCancelled { status = "City search unavailable" }
            }
        }
    }
}

private struct AlarmEditor: View {
    private let editingTimeZone = TimeZone(secondsFromGMT: 0)!
    @Environment(\.dismiss) private var dismiss
    @State var draft: Alarm
    let stations: [Station]
    let twentyFourHour: Bool
    @Binding var error: String?
    let save: (Alarm) -> Void

    private var selectedTime: Binding<Date> {
        Binding(get: {
            Calendar(identifier: .gregorian).date(from: DateComponents(
                timeZone: editingTimeZone, year: 2000, month: 1, day: 1, hour: draft.hour, minute: draft.minute
            )) ?? Date(timeIntervalSince1970: 0)
        }, set: { value in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = editingTimeZone
            let time = calendar.dateComponents([.hour, .minute], from: value)
            draft.hour = time.hour ?? 0
            draft.minute = time.minute ?? 0
        })
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Alarm time")) {
                    DatePicker("Alarm time", selection: selectedTime, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                        .datePickerStyle(.wheel)
                        .environment(\.timeZone, editingTimeZone)
                        .environment(\.locale, Locale(identifier: twentyFourHour ? "en_GB" : "en_US"))
                        .frame(maxWidth: .infinity)
                }
                Toggle("Enabled", isOn: $draft.enabled)
                Section(header: Text("Repeat • \(repeatLabel(draft))")) {
                    ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { day in
                        Toggle(Calendar.current.weekdaySymbols[day - 1], isOn: Binding(
                            get: { draft.weekdays.contains(day) },
                            set: { selected in
                                if selected { draft.weekdays.insert(day) } else { draft.weekdays.remove(day) }
                            }
                        ))
                    }
                }
                Picker("Station", selection: $draft.stationID) {
                    Text("Current station or WBUR").tag(nil as UUID?)
                    ForEach(stations) { Text($0.name).tag(Optional($0.id)) }
                }
                Stepper("Fade in • \(draft.fade) seconds", value: $draft.fade, in: 0...120)
                Stepper("Snooze • \(draft.snooze) minutes", value: $draft.snooze, in: 1...30)
            }
            .navigationTitle("Edit alarm")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save(draft) } }
            }
            .alert("RadioClock", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }.navigationViewStyle(.stack)
    }
}

private func repeatLabel(_ alarm: Alarm) -> String {
    if alarm.weekdays.isEmpty || alarm.weekdays.count == 7 { return "Daily" }
    if alarm.weekdays == [2, 3, 4, 5, 6] { return "Weekdays" }
    return [2, 3, 4, 5, 6, 7, 1].filter { alarm.weekdays.contains($0) }
        .map { Calendar.current.shortWeekdaySymbols[$0 - 1] }.joined(separator: " ")
}

private func time(_ date: Date, twentyFour: Bool) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .autoupdatingCurrent
    formatter.dateFormat = twentyFour ? "HH:mm" : "h:mm a"
    return formatter.string(from: date)
}

private func alarmTime(_ alarm: Alarm, twentyFour: Bool) -> String {
    let hour = twentyFour ? alarm.hour : (alarm.hour + 11) % 12 + 1
    return String(format: "%02d:%02d", hour, alarm.minute) + (twentyFour ? "" : alarm.hour < 12 ? " AM" : " PM")
}

private struct RailwayDial: View {
    let date: Date
    let tint: Color
    let seconds: Bool

    var body: some View {
        Canvas { context, size in
            let r = min(size.width, size.height) / 2
            context.translateBy(x: r, y: r)
            context.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r)), with: .color(.black.opacity(0.84)))
            let rim = Path(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r))
            context.stroke(rim, with: .linearGradient(Gradient(colors: [.white, tint.opacity(0.28), tint]),
                startPoint: CGPoint(x: -r, y: -r), endPoint: CGPoint(x: r, y: r)), lineWidth: r * 0.028)
            for index in 0..<60 {
                var mark = context
                mark.rotate(by: .degrees(Double(index) * 6))
                let major = index.isMultiple(of: 5)
                let width = r * (major ? 0.054 : 0.015)
                mark.fill(Path(CGRect(x: -width/2, y: -r * 0.97, width: width,
                                      height: r * (major ? 0.17 : 0.065))), with: .color(tint))
            }
            let parts = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute, .second], from: date)
            let minute = Double(parts.minute ?? 0)
            let hour = Double(parts.hour ?? 0) + minute / 60
            let angles = [hour * 30, minute * 6, Double(parts.second ?? 0) * 6]
            for i in 0..<(seconds ? 3 : 2) {
                var hand = context
                hand.rotate(by: .degrees(angles[i]))
                let width = r * [0.098, 0.066, 0.022][i]
                let length = r * [0.52, 0.75, 0.83][i]
                hand.fill(Path(CGRect(x: -width/2, y: -length, width: width, height: length + r * 0.14)),
                          with: .color(i == 2 ? .orange : tint))
            }
            context.fill(Path(ellipseIn: CGRect(x: -r*0.06, y: -r*0.06, width: r*0.12, height: r*0.12)), with: .color(.orange))
        }
    }
}

// Use the existing second tick to wake the animation only during a crossing.
private struct ForestVisitors: View {
    @State private var start = Date()
    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { tick in
            let second = max(0, Int(tick.date.timeIntervalSince(start))) % 180
            let slot = second / 30
            if second % 30 < 14 {
                TimelineView(.animation(minimumInterval: 1.0 / 24)) { time in
                    Canvas { ctx, size in
                        let elapsed = time.date.timeIntervalSince(start).truncatingRemainder(dividingBy: 30)
                        let progress = elapsed / 14
                        let flying = slot == 2
                        let rabbit = slot == 1 || slot == 4
                        let scale = min(size.width / 540, size.height / 305)
                        let right = slot.isMultiple(of: 2)
                        let x = (size.width + 250 * scale) * progress - 120 * scale
                        let y = size.height * (flying ? 0.101 - sin(progress * .pi) * 0.026 : 0.892)
                        ctx.translateBy(x: right ? x : size.width - x, y: y)
                        ctx.scaleBy(x: right ? scale : -scale, y: scale)
                        if flying {
                            sleigh(ctx, elapsed)
                        } else {
                            animal(ctx, elapsed, rabbit: rabbit)
                            ctx.translateBy(x: -43, y: 3)
                            ctx.scaleBy(x: 0.74, y: 0.74)
                            animal(ctx, elapsed + 0.17, rabbit: rabbit)
                        }
                    }
                }
            } else { Color.clear }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func oval(_ c: GraphicsContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
        c.fill(Path(ellipseIn: CGRect(x: x-w/2, y: y-h/2, width: w, height: h)), with: .color(color))
    }

    private func line(_ c: GraphicsContext, _ points: [CGPoint], _ color: Color, _ width: CGFloat) {
        var path = Path()
        path.addLines(points)
        c.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    private func animal(_ context: GraphicsContext, _ t: Double, rabbit: Bool, airborne: Bool = false) {
        var c = context
        let coat = airborne ? Color(red: 0.90, green: 0.67, blue: 0.39) : Color(red: 0.045, green: 0.09, blue: 0.17)
        let phase = t * (rabbit ? 13 : 9)
        let lift = max(0, sin(phase))
        c.translateBy(x: 0, y: -lift * (rabbit ? 6 : 2.4))
        if rabbit {
            oval(c, -1, 0, 13, 8, coat)
            oval(c, 5, -4, 7, 6, coat)
            oval(c, -8, -1, 4, 4, .white)
            for i in [0.0, 3.0] {
                line(c, [CGPoint(x: 5+i/2,y: -5), CGPoint(x: i-lift*2,y: -12)], coat, 1.8)
                line(c, [CGPoint(x: i*2-4,y: 2), CGPoint(x: i*3-3+lift*3,y: 5)], coat, 2)
            }
            return
        }
        oval(c, 0, 0, 21, 9, coat)
        line(c, [CGPoint(x: 7,y: 0),CGPoint(x: 12,y: -10)], coat, 5)
        oval(c, 14, -10, 9, 5, coat)
        oval(c, -10, -2, 3, 4, .white)
        for side in [-1.0, 1.0] {
            let base = side * 7
            for offset in [0.0, Double.pi] {
                let stride = sin(phase + offset + side) * 5
                line(c, [CGPoint(x: base,y: 2), CGPoint(x: base+stride*0.5-side*2,y: 7),
                         CGPoint(x: base+stride,y: 13-max(0,cos(phase+offset+side))*4)], coat, 1.6)
            }
            line(c, [CGPoint(x: 12,y: -11),CGPoint(x: 9+side*3,y: -16),
                     CGPoint(x: 8+side*5,y: -21)], coat, 1.2)
            line(c, [CGPoint(x: 9+side*3,y: -16),CGPoint(x: 10+side*3,y: -20)], coat, 1)
        }
        if airborne { oval(c, 18, -10, 3, 3, .red) }
    }

    private func sleigh(_ context: GraphicsContext, _ t: Double) {
        var c = context
        c.translateBy(x: 0, y: sin(t * 2) * 2)
        c.scaleBy(x: 0.75, y: 0.75)
        for i in 0..<12 {
            let dx = CGFloat(i) * 4
            oval(c, -30-dx, 5+sin(t*3+dx)*3, 2, 2, .yellow.opacity(1-Double(i)/12))
        }
        line(c, [CGPoint(x: 9,y: 1),CGPoint(x: 34,y: 4),CGPoint(x: 79,y: -2)], .yellow, 1)
        oval(c, -17, -6, 16, 17, .orange)
        oval(c, -3, -6, 16, 20, .red)
        oval(c, -1, -15, 11, 11, .white)
        oval(c, 0, -16, 8, 5, .orange)
        line(c, [CGPoint(x: 2,y: -20), CGPoint(x: -5,y: -22), CGPoint(x: -11,y: -18)], .red, 5)
        oval(c, -12, -18, 5, 5, .white)
        line(c, [CGPoint(x: -24,y: -4), CGPoint(x: -18,y: 4), CGPoint(x: 6,y: 4), CGPoint(x: 12,y: -2)], .red, 7)
        line(c, [CGPoint(x: -24,y: 10), CGPoint(x: 9,y: 10), CGPoint(x: 16,y: 5)], .yellow, 2)
        c.translateBy(x: 42, y: 0)
        animal(c, t, rabbit: false, airborne: true)
        c.translateBy(x: 37, y: -3)
        animal(c, t+0.2, rabbit: false, airborne: true)
    }
}

private struct DigitalArtwork: View {
    let value: String
    let face: ClockFace
    let tint: Color

    // Seven-segment masks and five-column dot glyphs, indexed by digit.
    private static let segments = [63, 6, 91, 79, 102, 109, 125, 7, 127, 111]
    private static let rows = [
        [14,17,17,17,17,17,14], [4,12,4,4,4,4,14],
        [14,17,1,2,4,8,31], [30,1,1,14,1,1,30],
        [2,6,10,18,31,2,2], [31,16,16,30,1,1,30],
        [14,16,16,30,17,17,14], [31,1,2,4,8,8,8],
        [14,17,17,14,17,17,14], [14,17,17,15,1,1,14]
    ]

    var body: some View {
        Canvas { ctx, size in
            let digits = value.compactMap { $0.wholeNumberValue }
            guard digits.count == 3 || digits.count == 4 else { return }
            let period = value.contains(" ") ? String(value.suffix(2)) : ""
            let width = CGFloat(digits.count) * 62 + 20 + (period.isEmpty ? 0 : 30)
            let scale = min(size.width / width, size.height / 100)
            ctx.translateBy(x: (size.width - width * scale)/2, y: (size.height - 100 * scale)/2)
            ctx.scaleBy(x: scale, y: scale)
            let ink: Color = face == .nixie ? .orange : (face == .matrix ? .yellow : tint)
            if face == .matrix {
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: 3, width: width, height: 94), cornerRadius: 10),
                         with: .color(.black.opacity(0.82)))
            }
            for (index, digit) in digits.enumerated() {
                if index == digits.count - 2 {
                    for y in [34, 66] {
                        ctx.fill(Path(ellipseIn: CGRect(x: 5, y: y-5, width: 10, height: 10)),
                                 with: .color(face == .prism ? .white : ink))
                    }
                    ctx.translateBy(x: 20, y: 0)
                }
                switch face {
                case .vector: segmentDigit(ctx, digit)
                case .matrix: dotDigit(ctx, digit)
                case .nixie: tubeDigit(ctx, digit)
                default: prismDigit(ctx, digit, hour: index < digits.count - 2)
                }
                ctx.translateBy(x: 62, y: 0)
            }
            if !period.isEmpty {
                ctx.draw(Text(period).font(.system(size: 16, weight: .bold)).foregroundColor(.white),
                         at: CGPoint(x: 15, y: 80))
            }
        }
    }

    private func segmentDigit(_ ctx: GraphicsContext, _ digit: Int) {
        let centers = [(31,8),(53,29),(53,71),(31,92),(9,71),(9,29),(31,50)]
        for (i, pair) in centers.enumerated() {
            var c = ctx
            c.translateBy(x: CGFloat(pair.0), y: CGFloat(pair.1))
            if ![0,3,6].contains(i) { c.rotate(by: .degrees(90)) }
            var p = Path()
            p.addLines([CGPoint(x:-20,y:0), CGPoint(x:-15,y:-5), CGPoint(x:15,y:-5),
                        CGPoint(x:20,y:0), CGPoint(x:15,y:5), CGPoint(x:-15,y:5)])
            p.closeSubpath()
            let on = Self.segments[digit] & (1 << i) != 0
            if on { c.addFilter(.shadow(color: tint.opacity(0.5), radius: 4)) }
            c.fill(p, with: .color(on ? tint : tint.opacity(0.085)))
        }
    }

    private func dotDigit(_ ctx: GraphicsContext, _ digit: Int) {
        for (row, bits) in Self.rows[digit].enumerated() {
            for col in 0..<5 {
                let x = CGFloat(9 + col*11), y = CGFloat(17 + row*11)
                let on = bits & (16 >> col) != 0
                let ink = Color(red: 1, green: 0.84 - Double(row)*0.055, blue: 0.23)
                ctx.fill(Path(ellipseIn: CGRect(x: x-4.6, y: y-4.6, width: 9.2, height: 9.2)),
                         with: .color(on ? ink : .white.opacity(0.065)))
            }
        }
    }

    private func tubeDigit(_ ctx: GraphicsContext, _ digit: Int) {
        let tube = Path(roundedRect: CGRect(x: 2,y: 2,width: 58,height: 92), cornerRadius: 24)
        ctx.fill(tube, with: .linearGradient(Gradient(colors: [.brown, .black, .black, .brown.opacity(0.6)]),
                                            startPoint: .zero, endPoint: CGPoint(x: 62,y: 0)))
        ctx.stroke(tube, with: .color(.orange.opacity(0.65)), lineWidth: 1)
        var glow = ctx
        glow.addFilter(.shadow(color: .red, radius: 5))
        let number = Text(String(digit)).font(.system(size: 78, weight: .light, design: .rounded))
            .foregroundColor(Color(red: 1, green: 0.68, blue: 0.24))
        glow.draw(number, at: CGPoint(x: 31, y: 47))
        ctx.fill(Path(roundedRect: CGRect(x: 9,y: 89,width: 44,height: 8), cornerRadius: 3),
                 with: .color(Color(white: 0.24)))
        ctx.fill(Path(ellipseIn: CGRect(x: 16,y: 8,width: 18,height: 3)), with: .color(.white.opacity(0.42)))
    }

    private func prismDigit(_ ctx: GraphicsContext, _ digit: Int, hour: Bool) {
        var c = ctx
        let number = Text(String(digit)).font(.system(size: 93, weight: .black, design: .rounded))
        c.clipToLayer { $0.draw(number, at: CGPoint(x: 31,y: 50)) }
        let colors: [Color] = hour ? [.white, tint, .cyan, .blue] : [.white, .pink, .purple, .indigo]
        c.fill(Path(CGRect(x: 0,y: 0,width: 62,height: 100)),
               with: .linearGradient(Gradient(colors: colors), startPoint: CGPoint(x: 9,y: 12),
                                     endPoint: CGPoint(x: 48,y: 95)))
        var shine = Path()
        shine.addLines([.zero, CGPoint(x: 62,y: 0), CGPoint(x: 62,y: 38), CGPoint(x: 0,y: 65)])
        c.fill(shine, with: .color(.white.opacity(0.2)))
    }
}

private struct DecoClock: View {
    let date: Date
    let seconds: Bool
    var body: some View {
        Canvas { ctx, size in
            let scale = min(size.width, size.height) / 204
            ctx.translateBy(x: size.width/2, y: size.height/2)
            ctx.scaleBy(x: scale, y: scale)
            let gold = Color(red: 1, green: 0.82, blue: 0.5)
            let disk = Path(ellipseIn: CGRect(x: -99,y: -99,width: 198,height: 198))
            ctx.fill(disk, with: .radialGradient(Gradient(colors: [Color(red: 0.04,green: 0.26,blue: 0.25),.black]),
                                                center: .zero, startRadius: 0, endRadius: 102))
            ctx.stroke(disk, with: .color(gold), lineWidth: 3)
            for radius: CGFloat in [92, 55, 51] {
                ctx.stroke(Path(ellipseIn: CGRect(x: -radius,y: -radius,width: 2*radius,height: 2*radius)),
                           with: .color(gold.opacity(0.66)), lineWidth: 0.8)
            }
            for i in 0..<60 {
                var mark = ctx
                mark.rotate(by: .degrees(Double(i)*6))
                let major = i.isMultiple(of: 5)
                mark.fill(Path(CGRect(x: major ? -1.5 : -0.5,y: -91,width: major ? 3 : 1,height: major ? 7 : 3)),
                          with: .color(gold))
                if major {
                    let roman = ["XII","I","II","III","IV","V","VI","VII","VIII","IX","X","XI"][i/5]
                    mark.draw(Text(roman).font(.system(size: 17, weight: .medium, design: .serif)).foregroundColor(gold),
                              at: CGPoint(x: 0,y: -70))
                }
            }
            let parts = Calendar.current.dateComponents([.hour,.minute,.second], from: date)
            let minute = Double(parts.minute ?? 0)
            let angles = [Double(parts.hour ?? 0)*30 + minute/2, minute*6, Double(parts.second ?? 0)*6]
            for i in 0..<(seconds ? 3 : 2) {
                var hand = ctx
                hand.rotate(by: .degrees(angles[i]))
                let w: CGFloat = [5,3,1][i]
                let length: CGFloat = [48,82,88][i]
                var shape = Path()
                shape.addLines([CGPoint(x: 0,y: -length),CGPoint(x: w,y: -length*0.6),
                                CGPoint(x: 0,y: 15),CGPoint(x: -w,y: -length*0.6)])
                hand.fill(shape, with: .color(i == 2 ? .orange : .white))
            }
            ctx.fill(Path(ellipseIn: CGRect(x: -5,y: -5,width: 10,height: 10)), with: .color(gold))
        }
    }
}
