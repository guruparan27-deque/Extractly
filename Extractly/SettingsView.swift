//
//  SettingsView.swift
//  Extractly
//
//  The Settings window (Extractly menu-bar icon → Settings…).
//  Values are saved automatically in the app's preferences (UserDefaults).
//

import ServiceManagement
import SwiftUI

/// Setting names and defaults, readable from anywhere in the app.
enum AppSettings {
    static let showInFinderKey = "showInFinderAfterExtraction"
    static let notificationsKey = "showNotifications"

    /// Open the extracted folder in Finder when an extraction succeeds. Default: on.
    static var showInFinder: Bool {
        UserDefaults.standard.object(forKey: showInFinderKey) as? Bool ?? true
    }

    /// Post a macOS notification when an extraction succeeds or fails. Default: on.
    static var notifications: Bool {
        UserDefaults.standard.object(forKey: notificationsKey) as? Bool ?? true
    }
}

struct SettingsView: View {
    @AppStorage(AppSettings.showInFinderKey) private var showInFinder = true
    @AppStorage(AppSettings.notificationsKey) private var notifications = true

    /// macOS's Launch at Login status, re-read when the window opens or the app
    /// becomes active again (e.g. after approving it in System Settings). No polling.
    @State private var loginStatus = LaunchAtLogin.status
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: launchAtLoginBinding)
                if loginStatus == .requiresApproval {
                    HStack {
                        Text("Allow Extractly in Login Items to finish turning this on.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items…") { LaunchAtLogin.openLoginItemsSettings() }
                    }
                }
                if let loginError {
                    Text(loginError)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            Section {
                Toggle("Show extracted folder in Finder", isOn: $showInFinder)
                Toggle("Show notifications", isOn: $notifications)
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .fixedSize()
        .onAppear { refreshLoginStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginStatus()
        }
    }

    /// On while enabled, and while waiting for the user's approval in System Settings.
    /// Off when there is no login item (.notRegistered or .notFound); turning it on registers one.
    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { loginStatus == .enabled || loginStatus == .requiresApproval },
            set: { wantOn in
                do {
                    try LaunchAtLogin.setEnabled(wantOn)
                    loginError = nil
                } catch {
                    loginError = "macOS didn’t allow this change: \(error.localizedDescription)"
                }
                refreshLoginStatus()
            }
        )
    }

    private func refreshLoginStatus() {
        loginStatus = LaunchAtLogin.status
    }
}

#Preview {
    SettingsView()
}
