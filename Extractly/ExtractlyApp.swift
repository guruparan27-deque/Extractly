//
//  ExtractlyApp.swift
//  Extractly
//
//  Created by Guru Paran on 06/12/26.
//

import SwiftUI
import UserNotifications

/// A small helper object that runs code when the app starts.
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Kept here so they stay alive for as long as the app runs.
    private let serviceProvider = ServiceProvider()
    private let notificationDelegate = NotificationDelegate()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Tell macOS: "this object handles my Services menu items".
        NSApp.servicesProvider = serviceProvider
        // Ask macOS to refresh its list of Services.
        NSUpdateDynamicServices()
        // Handle notification clicks (open the extracted folder).
        UNUserNotificationCenter.current().delegate = notificationDelegate
        // Turn Launch at Login on the first time an installed copy runs (once only).
        LaunchAtLogin.applyDefaultOnFirstLaunch()
        // While macOS waits for our answer to a quit request, Extractly's Quit commands
        // ignore further requests (otherwise AppKit would quit at once, skipping the clean-up).
        QuitGate.isReplyPending = { [weak serviceProvider] in
            serviceProvider?.termination.isReplyPending ?? false
        }
    }

    /// Every way of quitting comes through here: ⌘Q, Quit Extractly, and macOS logging out,
    /// restarting or shutting down. During an extraction, macOS is told to WAIT
    /// (.terminateLater) while the user decides; see TerminationCoordinator.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        serviceProvider.shouldTerminate(reason: QuitReason.current())
    }
}

/// Extractly lives in the menu bar: no Dock icon and no main window
/// (LSUIElement = YES in Info.plist). Finder's right-click
/// "Extractly: Extract To…" is handled by ServiceProvider.
@main
struct ExtractlyApp: App {
    // Connects the AppDelegate above to this SwiftUI app.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Extractly", systemImage: Brand.symbol) {
            MenuBarView()
        }
        .menuBarExtraStyle(.window)   // a small popover instead of a plain menu

        Settings {
            SettingsView()
        }
        .commands {
            // Replaces the standard Quit command (⌘Q) so it goes through QuitGate.
            CommandGroup(replacing: .appTermination) {
                Button("Quit Extractly") { QuitGate.requestQuit() }
                    .keyboardShortcut("q")
            }
        }
    }
}
