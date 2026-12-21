import Foundation
import UserNotifications

final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()
    private let center = UNUserNotificationCenter.current()

    private override init() {
        super.init()
        center.delegate = self
    }

    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            Task { @MainActor in
                if let error {
                    DebugLog.shared.add("通知授權錯誤：\(error.localizedDescription)")
                } else {
                    DebugLog.shared.add("通知權限狀態：\(granted ? "已允許" : "未允許")")
                }
            }
        }
    }

    func sendNow(title: String, body: String) {
        let content = makeContent(title: title, body: body)
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { error in
            if let error {
                Task { @MainActor in
                    DebugLog.shared.add("送出通知失敗：\(error.localizedDescription)")
                }
            }
        }
    }

    func schedule(title: String, body: String, after seconds: TimeInterval, label: String) {
        let content = makeContent(title: title, body: body)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        let request = UNNotificationRequest(identifier: "\(label)-\(UUID().uuidString)", content: content, trigger: trigger)
        center.add(request) { error in
            if let error {
                Task { @MainActor in
                    DebugLog.shared.add("排程通知失敗（\(label)）：\(error.localizedDescription)")
                }
            }
        }
    }

    private func makeContent(title: String, body: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = "bandnav.navigation"
        return content
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }
}
