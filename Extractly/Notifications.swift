//
//  Notifications.swift
//  Extractly
//
//  macOS notifications for finished extractions, using Apple's built-in
//  UserNotifications framework. macOS asks the user for permission once.
//

import AppKit
import UserNotifications

enum Notifier {
    /// Posts a notification, if the user allows them (Settings + macOS permission).
    /// - Parameter folder: clicking the notification shows this folder in Finder.
    static func post(title: String, body: String, folder: URL? = nil) {
        guard AppSettings.notifications else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let folder { content.userInfo = ["folder": folder.path] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)

        Task {
            let center = UNUserNotificationCenter.current()
            // Shows the permission prompt the first time; afterwards returns the saved answer.
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(request)
        }
    }
}

/// Lets notifications appear even while Extractly is the active app,
/// and opens the extracted folder when a notification is clicked.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard let path = response.notification.request.content.userInfo["folder"] as? String else { return }
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }
}
