//
//  LaunchAtLogin.swift
//  Extractly
//
//  "Launch at Login" using Apple's ServiceManagement API (SMAppService).
//  macOS itself starts Extractly when the user logs in. No helper app and no
//  background process of our own: the app registers ITSELF as a login item.
//
//  Note on statuses: macOS reports `.notFound` (not only `.notRegistered`) for an
//  app that simply has no login item yet, so both mean "off, can be turned on".
//

import Foundation
import ServiceManagement
import os

private let log = Logger(subsystem: "com.extractly.Extractly", category: "LaunchAtLogin")

/// The parts of SMAppService that Extractly uses. Tests substitute a fake.
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// Where the "first-launch default applied" flag is kept. The app uses UserDefaults;
/// tests use an in-memory store so they never write real preferences.
protocol LaunchAtLoginSettingsStore: AnyObject {
    func bool(forKey key: String) -> Bool
    func set(_ value: Bool, forKey key: String)
}

extension UserDefaults: LaunchAtLoginSettingsStore {}

enum LaunchAtLogin {

    /// What the first-launch default did (logged, and checked by tests).
    enum DefaultOutcome: Equatable {
        /// The default was already applied once, or the user already made a choice.
        case alreadyApplied
        /// Not an installed copy (e.g. a debug build run from Xcode): nothing done.
        case notInstalled
        /// Registered; carries macOS's status afterwards (.enabled or .requiresApproval).
        case registered(SMAppService.Status)
        /// Left alone because of the current status (e.g. already on, or awaiting approval).
        case skipped(SMAppService.Status)
        /// macOS refused; carries the error's domain and code.
        case failed(String)
    }

    static let firstLaunchDefaultAppliedKey = "launchAtLoginDefaultApplied"

    /// macOS's current answer. This is the source of truth (the user can also
    /// change it in System Settings → General → Login Items & Extensions).
    static var status: SMAppService.Status { SMAppService.mainApp.status }

    /// True for statuses that mean "no login item yet, registering is allowed".
    static func canRegister(from status: SMAppService.Status) -> Bool {
        status == .notRegistered || status == .notFound
    }

    /// Turns Launch at Login on or off (the user's choice in Settings).
    /// - Throws: if macOS refuses (the error explains why).
    static func setEnabled(_ enabled: Bool,
                           service: LoginItemService = SMAppService.mainApp,
                           defaults: LaunchAtLoginSettingsStore = UserDefaults.standard) throws {
        // The user has now made a choice; never apply the first-launch default after this.
        defaults.set(true, forKey: firstLaunchDefaultAppliedKey)
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            log.error("Launch at Login \(enabled ? "enable" : "disable") failed (\(error.logSummary, privacy: .public)): \(error, privacy: .private)")
            throw error
        }
        log.notice("Launch at Login set to \(enabled), status now \(describe(service.status), privacy: .public)")
    }

    /// Opens System Settings → General → Login Items & Extensions, where the user can approve Extractly.
    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - Default: on

    /// Turns Launch at Login on ONCE, the first time an installed copy of Extractly
    /// runs. Afterwards it never touches the setting again, so if the user turns it
    /// off (here or in System Settings) that choice is respected.
    ///
    /// Copies that aren't in an Applications folder (e.g. a debug build run from
    /// Xcode) are skipped, so a temporary build doesn't become a login item.
    @discardableResult
    static func applyDefaultOnFirstLaunch(service: LoginItemService = SMAppService.mainApp,
                                          defaults: LaunchAtLoginSettingsStore = UserDefaults.standard,
                                          isInstalled: Bool = isInApplicationsFolder) -> DefaultOutcome {
        guard !defaults.bool(forKey: firstLaunchDefaultAppliedKey) else { return .alreadyApplied }
        guard isInstalled else {
            log.notice("Launch at Login default not applied: app isn't in an Applications folder (\(Bundle.main.bundlePath, privacy: .private(mask: .hash)))")
            return .notInstalled   // not marked as applied: it will apply once the app is installed
        }
        defaults.set(true, forKey: firstLaunchDefaultAppliedKey)

        let before = service.status
        guard canRegister(from: before) else {
            // .enabled: already on. .requiresApproval: the user turned it off in System
            // Settings, or it awaits approval. Either way, never override it.
            log.notice("Launch at Login default skipped: status is \(describe(before), privacy: .public)")
            return .skipped(before)
        }
        do {
            try service.register()
        } catch {
            log.error("Launch at Login default failed (\(error.logSummary, privacy: .public)): \(error, privacy: .private)")
            return .failed(error.logSummary)
        }
        let after = service.status
        if after == .requiresApproval {
            log.notice("Launch at Login enabled by default; waiting for the user's approval in System Settings")
        } else {
            log.notice("Launch at Login enabled by default; status \(describe(after), privacy: .public)")
        }
        return .registered(after)
    }

    /// True when Extractly.app is directly inside /Applications or ~/Applications.
    static var isInApplicationsFolder: Bool {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL.path
        // The real home folder (inside the sandbox, NSHomeDirectory() points into the app's container).
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? ""
        return parent == "/Applications" || (!home.isEmpty && parent == home + "/Applications")
    }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "enabled"
        case .requiresApproval: "requires approval"
        case .notRegistered: "not registered"
        case .notFound: "not found"
        @unknown default: "unknown"
        }
    }
}
