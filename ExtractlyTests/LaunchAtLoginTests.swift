//
//  LaunchAtLoginTests.swift
//  ExtractlyTests
//
//  Tests the Launch at Login rules with a FAKE login-item service, so running the
//  tests never adds or removes a real login item, and with an in-memory settings
//  store, so the real `launchAtLoginDefaultApplied` setting is never touched.
//

import Foundation
import ServiceManagement
import Testing
@testable import Extractly

/// Pretends to be SMAppService.mainApp and records what was asked of it.
private final class FakeLoginItemService: LoginItemService {
    var status: SMAppService.Status
    /// What macOS would report after a successful register().
    var statusAfterRegister: SMAppService.Status = .enabled
    /// If set, register() fails with this error.
    var registerError: Error?
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0

    init(status: SMAppService.Status) { self.status = status }

    func register() throws {
        registerCalls += 1
        if let registerError { throw registerError }
        status = statusAfterRegister
    }

    func unregister() throws {
        unregisterCalls += 1
        status = .notRegistered
    }
}

/// Keeps settings in memory only: nothing is written to disk.
private final class InMemorySettings: LaunchAtLoginSettingsStore {
    private var values: [String: Bool] = [:]
    func bool(forKey key: String) -> Bool { values[key] ?? false }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

@MainActor
struct LaunchAtLoginTests {

    /// A fresh, empty settings store for each test (never the app's real preferences).
    private func makeDefaults() -> InMemorySettings { InMemorySettings() }

    private var key: String { LaunchAtLogin.firstLaunchDefaultAppliedKey }

    // MARK: - Eligible states

    @Test("No login item reported as .notFound: the default registers it")
    func notFoundIsEligible() {
        let service = FakeLoginItemService(status: .notFound)
        let defaults = makeDefaults()

        let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: defaults, isInstalled: true)

        #expect(outcome == .registered(.enabled))
        #expect(service.registerCalls == 1)
        #expect(defaults.bool(forKey: key))
    }

    @Test("No login item reported as .notRegistered: the default registers it")
    func notRegisteredIsEligible() {
        let service = FakeLoginItemService(status: .notRegistered)
        let defaults = makeDefaults()

        let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: defaults, isInstalled: true)

        #expect(outcome == .registered(.enabled))
        #expect(service.registerCalls == 1)
    }

    @Test("Only .notRegistered and .notFound allow registration")
    func eligibleStatuses() {
        #expect(LaunchAtLogin.canRegister(from: .notRegistered))
        #expect(LaunchAtLogin.canRegister(from: .notFound))
        #expect(!LaunchAtLogin.canRegister(from: .enabled))
        #expect(!LaunchAtLogin.canRegister(from: .requiresApproval))
    }

    // MARK: - Approval and failure

    @Test("Registration that needs the user's approval is reported as such")
    func approvalRequired() {
        let service = FakeLoginItemService(status: .notFound)
        service.statusAfterRegister = .requiresApproval

        let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: makeDefaults(), isInstalled: true)

        #expect(outcome == .registered(.requiresApproval))
    }

    @Test("A refused registration is reported as a failure and doesn't crash or retry")
    func registrationFailure() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.registerError = CocoaError(.fileWriteNoPermission)
        let defaults = makeDefaults()

        let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: defaults, isInstalled: true)

        #expect(outcome == .failed("NSCocoaErrorDomain 513"))
        #expect(service.status == .notRegistered)
        // One-time default: a second launch does not try again.
        #expect(LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: defaults, isInstalled: true) == .alreadyApplied)
        #expect(service.registerCalls == 1)
    }

    @Test("Turning it on in Settings passes a refusal on to Settings (shown as the red error)")
    func settingsRegistrationFailure() {
        let service = FakeLoginItemService(status: .notFound)
        service.registerError = CocoaError(.fileWriteNoPermission)

        #expect(throws: CocoaError.self) {
            try LaunchAtLogin.setEnabled(true, service: service, defaults: makeDefaults())
        }
    }

    // MARK: - Never override the user's preference

    @Test("Once the default was applied (or the user chose), it is never applied again")
    func alreadyAppliedIsRespected() {
        let service = FakeLoginItemService(status: .notFound)
        let defaults = makeDefaults()
        defaults.set(true, forKey: key)

        let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: defaults, isInstalled: true)

        #expect(outcome == .alreadyApplied)
        #expect(service.registerCalls == 0)
    }

    @Test("A user who turned it off in Settings is never turned back on by the default")
    func userTurnedOffIsRespected() throws {
        let service = FakeLoginItemService(status: .enabled)
        let defaults = makeDefaults()

        try LaunchAtLogin.setEnabled(false, service: service, defaults: defaults)
        let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: defaults, isInstalled: true)

        #expect(service.unregisterCalls == 1)
        #expect(outcome == .alreadyApplied)
        #expect(service.registerCalls == 0)
        #expect(service.status == .notRegistered)
    }

    @Test("Already on, or awaiting approval (e.g. turned off in System Settings): skipped, untouched")
    func otherStatusesAreSkipped() {
        for status in [SMAppService.Status.enabled, .requiresApproval] {
            let service = FakeLoginItemService(status: status)
            let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: makeDefaults(), isInstalled: true)
            #expect(outcome == .skipped(status))
            #expect(service.registerCalls == 0)
            #expect(service.unregisterCalls == 0)
        }
    }

    // MARK: - Debug builds

    @Test("Copies outside Applications (e.g. Xcode builds) are skipped and the default stays pending")
    func notInstalledIsSkipped() {
        let service = FakeLoginItemService(status: .notFound)
        let defaults = makeDefaults()

        let outcome = LaunchAtLogin.applyDefaultOnFirstLaunch(service: service, defaults: defaults, isInstalled: false)

        #expect(outcome == .notInstalled)
        #expect(service.registerCalls == 0)
        #expect(!defaults.bool(forKey: key), "the default must still apply once the app is installed")
    }
}
