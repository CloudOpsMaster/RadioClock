import Foundation
import UserNotifications

@MainActor final class AlarmScheduler: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private var updating = false
    private var pendingSettings: Settings?
    var onForegroundDelivery: ((String) -> Bool)?
    var onError: ((String) -> Void)?

    override init() {
        super.init()
        center.delegate = self
    }

    func requestPermission() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func reconcile(_ settings: Settings) {
        pendingSettings = settings
        guard !updating else { return }
        updating = true
        Task {
            while let latest = pendingSettings {
                pendingSettings = nil
                await schedule(latest)
            }
            updating = false
        }
    }

    private func schedule(_ settings: Settings) async {
        let requests = await center.pendingNotificationRequests()
        let now = Date()
        // Preserve a notification that is due and may still be in the system delivery queue.
        let desired = AlarmPlan.notifications(settings, after: now.addingTimeInterval(-5))
        let future = AlarmPlan.notifications(settings, after: now)
        let existing = requests.filter { $0.identifier.hasPrefix("alarm-") }
        let existingIDs = Set(existing.map(\.identifier))
        let updatedIDs = Set(existing.filter { $0.content.userInfo["alarmSoundVersion"] as? Int == 3 }.map(\.identifier))
        let delivering = desired.filter { $0.date <= now && existingIDs.contains("alarm-" + $0.key) }
        let scheduled = future.prefix(60 - delivering.count)
        let ids = Set((delivering + scheduled).map { "alarm-" + $0.key })
        center.removePendingNotificationRequests(withIdentifiers: existingIDs.subtracting(ids).sorted())
        for occurrence in scheduled {
            if pendingSettings != nil { return }
            let id = "alarm-" + occurrence.key
            guard !updatedIDs.contains(id) else { continue }
            let content = UNMutableNotificationContent()
            content.title = occurrence.isSnooze ? "RadioClock snooze" : "RadioClock alarm"
            content.body = "Open RadioClock to manage this alarm."
            content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: "NotificationAlarm.wav"))
            content.userInfo = ["occurrence": occurrence.key, "alarmSoundVersion": 3]
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let trigger: UNNotificationTrigger
            if occurrence.isSnooze {
                trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, occurrence.date.timeIntervalSinceNow), repeats: false)
            } else {
                var parts = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: occurrence.date)
                parts.timeZone = utc.timeZone
                trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
            }
            do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger)) }
            catch {
                onError?("Alarm notification could not be scheduled. Check notification settings.")
                return
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let key = notification.request.content.userInfo["occurrence"] as? String
        Task { @MainActor in
            if let key = key, onForegroundDelivery?(key) == true { completionHandler([]) }
            else { completionHandler([.banner, .sound]) }
        }
    }
}
